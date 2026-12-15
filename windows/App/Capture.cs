using NAudio.CoreAudioApi;
using System.Diagnostics;
using NAudio.Wave;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed class Capture : IDisposable
{
    readonly WasapiCapture mic = new();
    readonly WasapiLoopbackCapture system = new();
    readonly AudioSession session;
    readonly Stopwatch clock = new();
    readonly object gate = new();
    bool closed;
    long Frame => (long)(clock.Elapsed.TotalSeconds * AudioSession.Rate);
    public double Seconds { get { lock (gate) return session.Position(Frame) / 16000d; } }
    public bool Muted => session.Muted;
    public bool Paused => session.Paused;

    public Capture(string directory, Action<SpeechChunk> caption, Action<string> failure)
    {
        session = new AudioSession(directory, caption);
        Connect(mic, "mic", failure);
        Connect(system, "system", failure);
    }

    void Connect(WasapiCapture source, string track, Action<string> failure)
    {
        var converter = new Resampler(source.WaveFormat);
        source.DataAvailable += (_, data) =>
        {
            var end = Frame;
            try
            {
                lock (gate)
                {
                    if (closed || session.Paused || (track == "mic" && session.Muted)) return;
                    var samples = converter.Convert(data.Buffer, data.BytesRecorded);
                    session.Append(track, samples, end - samples.Length);
                }
            }
            catch (Exception ex) { failure(ex.Message); }
        };
        source.RecordingStopped += (_, e) =>
        {
            if (!closed && e.Exception != null) failure(e.Exception.Message);
        };
    }

    public void Start()
    {
        clock.Start();
        system.StartRecording();
        mic.StartRecording();
    }

    public void Pause() { lock (gate) session.TogglePause(Frame); }
    public void ToggleMic() { lock (gate) session.ToggleMic(); }

    public void Dispose()
    {
        lock (gate)
        {
            if (closed) return;
            closed = true;
            clock.Stop();
        }
        try { mic.Dispose(); system.Dispose(); }
        finally { session.Finish(); }
    }
}
