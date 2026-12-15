using NAudio.CoreAudioApi;
using System.Diagnostics;
using NAudio.Wave;
using PersonalAgent.Core;

namespace PersonalAgent;

sealed class Capture : IDisposable
{
    readonly WasapiCapture mic;
    readonly MMDevice? device;
    readonly WasapiLoopbackCapture system;

    public static List<(string Id, string Name)> Microphones()
    {
        var result = new List<(string, string)> { ("", Ui.T("系统默认麦克风", "Default microphone")) };
        using var devices = new MMDeviceEnumerator();
        foreach (var input in devices.EnumerateAudioEndPoints(DataFlow.Capture, DeviceState.Active))
            using (input) result.Add((input.ID, input.FriendlyName));
        return result;
    }

    readonly AudioSession session;
    readonly StreamingTrack? microphoneStream;
    readonly StreamingTrack? systemStream;
    readonly Stopwatch clock = new();
    readonly System.Threading.Timer idleTimer;
    readonly object gate = new();
    bool closed;
    long Frame => (long)(clock.Elapsed.TotalSeconds * AudioSession.Rate);
    public double Seconds { get { lock (gate) return session.Position(Frame) / 16000d; } }
    public bool Muted => session.Muted;
    public bool Paused => session.Paused;

    public Capture(string directory, Action<SpeechChunk> caption, Action<string> failure,
        StreamingTrack? microphoneStream, StreamingTrack? systemStream, string microphone)
    {
        if (microphone.Length > 0)
        {
            using var devices = new MMDeviceEnumerator();
            try { device = devices.GetDevice(microphone); }
            catch (System.Runtime.InteropServices.COMException)
            {
                throw new InvalidOperationException(Ui.T("所选麦克风不可用，请在设置中重新选择。", "Selected microphone unavailable. Choose another in Settings."));
            }
            if (device.State != DeviceState.Active)
            {
                device.Dispose();
                throw new InvalidOperationException(Ui.T("所选麦克风不可用，请在设置中重新选择。", "Selected microphone unavailable. Choose another in Settings."));
            }
        }
        mic = device == null ? new WasapiCapture() : new WasapiCapture(device);
        system = new WasapiLoopbackCapture();
        this.microphoneStream = microphoneStream;
        this.systemStream = systemStream;
        session = new AudioSession(directory, caption);
        Connect(mic, "mic", failure);
        Connect(system, "system", failure);
        idleTimer = new System.Threading.Timer(_ =>
        {
            try
            {
                lock (gate)
                {
                    if (closed) return;
                    long now = Frame;
                    if (session.FlushIdle("mic", now)) microphoneStream?.Close();
                    if (session.FlushIdle("system", now)) systemStream?.Close();
                }
            }
            catch (Exception ex) { failure(ex.Message); }
        });
    }

    void Connect(WasapiCapture source, string track, Action<string> failure)
    {
        var format = source.WaveFormat;
        var stream = track == "mic" ? microphoneStream : systemStream;
        Action<short[], long>? send = stream == null ? null : stream.Append;
        source.DataAvailable += (_, data) =>
        {
            var end = Frame;
            try
            {
                lock (gate)
                {
                    if (!closed) session.Capture(track, format, data.Buffer, data.BytesRecorded, end, send);
                }
            }
            catch (Exception ex) { failure(ex.Message); }
        };
        source.RecordingStopped += (_, e) =>
        {
            if (!closed && e.Exception != null) failure(e.Exception.Message);
        };
    }

    public bool TryLevels(out int? microphone, out int? system)
    {
        microphone = system = null;
        if (!Monitor.TryEnter(gate)) return false;
        try
        {
            long now = Frame;
            microphone = session.Level("mic", now);
            system = session.Level("system", now);
            return true;
        }
        finally { Monitor.Exit(gate); }
    }

    public void Start()
    {
        clock.Start();
        system.StartRecording();
        mic.StartRecording();
        idleTimer.Change(1500, 250);
    }

    public void ReconnectCaptions(string[] tracks)
    {
        lock (gate)
        {
            if (tracks.Contains("mic")) microphoneStream?.Close();
            if (tracks.Contains("system")) systemStream?.Close();
        }
    }

    public void Pause()
    {
        lock (gate)
        {
            session.TogglePause(Frame);
            microphoneStream?.Close();
            systemStream?.Close();
        }
    }

    public void ToggleMic()
    {
        lock (gate)
        {
            session.ToggleMic(Frame);
            microphoneStream?.Close();
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (closed) return;
            closed = true;
            idleTimer.Dispose();
            clock.Stop();
        }
        try { mic.Dispose(); device?.Dispose(); system.Dispose(); }
        finally { session.Finish(); }
    }
}
