using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;

namespace PersonalAgent.Core;

public sealed class LocalSpeech
{
    readonly Channel<SpeechChunk> channel =
        Channel.CreateUnbounded<SpeechChunk>(new UnboundedChannelOptions { SingleReader = true });
    readonly Task worker;
    readonly Dictionary<string, Cue> partials = [];
    readonly Dictionary<string, (SpeechChunk Chunk, long Queued)> previews = [];

    public LocalSpeech(string executable, string model, Action<Cue, bool> deliver, Action<string> error, string language = "auto",
        CancellationToken cancellation = default)
    {
        worker = Task.Run(async () =>
        {
            try { await ProcessAudio(executable, model, deliver, error, language, cancellation); }
            catch (Exception) when (cancellation.IsCancellationRequested) { }
            catch (Exception ex)
            {
                foreach (var pending in partials.Values) deliver(pending with { Text = "" }, true);
                error(Ui.T("本地识别中断。已保存的录音可以在会后补全字幕。 ", "Local transcription stopped. Fill missing captions after the meeting. ") + ex.Message);
            }
            finally { channel.Writer.TryComplete(); }
        });
    }

    public void Submit(SpeechChunk chunk)
    {
        if (chunk.Final)
        {
            // A complete WAV supersedes any draft still waiting for inference.
            lock (previews)
            {
                if (previews.TryGetValue(chunk.Track, out var pending) && pending.Chunk.Id == chunk.Id)
                    previews.Remove(chunk.Track);
            }
            channel.Writer.TryWrite(chunk);
            return;
        }
        // Keep the newest pending preview per track. The queue only retains its ID.
        lock (previews)
        {
            bool replaced = previews.TryGetValue(chunk.Track, out var previous) && previous.Chunk.Id == chunk.Id;
            previews[chunk.Track] = (chunk, Stopwatch.GetTimestamp());
            if (!replaced && !channel.Writer.TryWrite(chunk with { Samples = [] })) previews.Remove(chunk.Track);
        }
    }

    public Task Finish()
    {
        channel.Writer.TryComplete();
        return worker;
    }

    async Task ProcessAudio(string executable, string model, Action<Cue, bool> deliver, Action<string> error,
        string language, CancellationToken cancellation)
    {
        using var process = new Process
        {
            StartInfo = new ProcessStartInfo(Path.GetFullPath(executable))
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true,
                // Keep the Unicode installation path out of the native worker's narrow argv.
                WorkingDirectory = Path.GetDirectoryName(Path.GetFullPath(model)),
                ArgumentList = { Path.GetFileName(model), language }
            }
        };
        cancellation.ThrowIfCancellationRequested();
        process.Start();
        // Only offline repair supplies a token. Closing the worker interrupts blocked pipe I/O.
        using var stop = cancellation.Register(() =>
        {
            try { process.Kill(); }
            catch (InvalidOperationException) { } // Already exited.
        });
        using var input = process.StandardInput.BaseStream;
        var output = process.StandardOutput.BaseStream;
        var header = new byte[4];
        await foreach (var item in channel.Reader.ReadAllAsync(cancellation))
        {
            if (cancellation.IsCancellationRequested) break;
            var chunk = item;
            if (!item.Final)
            {
                lock (previews)
                {
                    if (!previews.TryGetValue(item.Track, out var latest) || latest.Chunk.Id != item.Id) continue;
                    previews.Remove(item.Track);
                    if (Stopwatch.GetElapsedTime(latest.Queued).TotalSeconds > 1.5) continue;
                    chunk = latest.Chunk;
                }
            }
            short[] samples;
            try { samples = chunk.Read(); }
            catch (Exception ex) when (ex is IOException or InvalidDataException or FormatException or UnauthorizedAccessException)
            {
                if (partials.Remove(chunk.Track, out var pending)) deliver(pending with { Text = "" }, true);
                error(Ui.T("无法读取一个音频分段，已跳过该段字幕。", "Skipped captions for an unreadable audio segment."));
                continue;
            }
            string text = "";
            long start = chunk.Frame, end = chunk.Frame + samples.Length;
            const short threshold = AudioSession.VoiceThreshold;
            int first = samples.AsSpan().IndexOfAnyExceptInRange((short)-threshold, threshold);
            if (first >= 0)
            {
                // Keep the full signal for inference and at most 100 ms of quiet on each side of the cue.
                int last = samples.AsSpan().LastIndexOfAnyExceptInRange((short)-threshold, threshold);
                start += Math.Max(0, first - 1600);
                end = chunk.Frame + Math.Min(samples.Length, last + 1 + 1600);
                var pcm = MemoryMarshal.AsBytes(samples.AsSpan()).ToArray();
                BinaryPrimitives.WriteInt32LittleEndian(header, pcm.Length);
                await input.WriteAsync(header);
                await input.WriteAsync(pcm);
                await input.FlushAsync();
                await output.ReadExactlyAsync(header);
                var bytes = new byte[BinaryPrimitives.ReadInt32LittleEndian(header)];
                await output.ReadExactlyAsync(bytes);
                text = Encoding.UTF8.GetString(bytes).Trim();
            }
            cancellation.ThrowIfCancellationRequested();
            var cue = new Cue(chunk.Id, start / 16000d, end / 16000d, chunk.Track, text);
            if (chunk.Final || text.Length == 0) partials.Remove(chunk.Track);
            else partials[chunk.Track] = cue;
            deliver(cue, chunk.Final);
        }
        input.Close();
        await process.WaitForExitAsync();
    }
}

// Keep recognition errors separate from caption text. Only the library shows error details.
public sealed class LiveCaptions
{
    readonly Dictionary<string, Cue> previews = [];
    Cue[] finals = [];
    readonly Dictionary<string, string> failures = [];
    readonly Dictionary<string, long> starts = [];
    readonly HashSet<string> reconnecting = [];

    IEnumerable<string> FailedTracks => failures.Keys.Where(t => (t is "mic" or "system") && !reconnecting.Contains(t));
    public bool CanReconnect => FailedTracks.Any();

    public string[] BeginReconnect()
    {
        var tracks = FailedTracks.ToArray();
        reconnecting.UnionWith(tracks);
        return tracks;
    }

    public string Warning => failures.Count switch
    {
        0 => "",
        _ when reconnecting.Count == failures.Count => Ui.T("字幕重连中", "Reconnecting captions"),
        1 when failures.ContainsKey("mic") => Ui.T("麦克风字幕异常", "Microphone captions unavailable"),
        1 when failures.ContainsKey("system") => Ui.T("系统字幕异常", "System captions unavailable"),
        _ => Ui.T("字幕异常", "Captions unavailable")
    };
    public string Details => string.Join("\n", failures.Where(f => !reconnecting.Contains(f.Key))
        .Select(f => f.Value).Distinct());

    // Earlier pipes can still drain their final results after a pause or an input gap.
    bool Current(string source, long start)
    {
        long previous = starts.GetValueOrDefault(source);
        if (start < previous || (start == previous && reconnecting.Contains(source))) return false;
        reconnecting.Remove(source);
        starts[source] = start;
        return true;
    }

    public void Fail(string source, string reason, long start = 0)
    {
        if (Current(source, start)) failures[source] = reason;
    }

    // Keep the previous sentence available for translation while the next one is spoken.
    static IEnumerable<Cue> Latest(IEnumerable<Cue> cues) => cues.OrderBy(c => c.End)
        .ThenBy(c => c.Time).ThenBy(c => c.Id, StringComparer.Ordinal).TakeLast(2);

    public IReadOnlyCollection<Cue> Previews => previews.Values;
    IEnumerable<Cue> Visible => Latest(finals.Concat(Previews));

    public void Update(Cue cue, bool final, long start = 0)
    {
        if (cue.Track is not string track) return;
        if ((final || cue.Text.Length == 0) && previews.GetValueOrDefault(track)?.Id == cue.Id)
            previews.Remove(track);
        if (cue.Text.Length == 0 || !Current(track, start)) return;
        failures.Remove(track);
        failures.Remove("local");
        if (final) finals = Latest(finals.Where(c => c.Id != cue.Id).Append(cue)).ToArray();
        else previews[track] = cue;
    }

    public bool Translate(Cue cue)
    {
        int index = Array.FindIndex(finals, c => c.Id == cue.Id && c.Track == cue.Track);
        if (index < 0) return false;
        finals[index] = cue;
        return Visible.Contains(cue);
    }

    public string Text(string mode) => string.Join("\n", Visible.Select(c =>
        c.Label + "　" + (mode switch
        {
            "原文" => c.Text,
            "译文" => c.Translation ?? c.Text,
            _ => c.Body
        })));
}
