using System.Buffers.Binary;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;

namespace PersonalAgent.Core;

public sealed class LocalSpeech
{
    readonly Channel<(SpeechChunk Chunk, long Queued)> channel =
        Channel.CreateUnbounded<(SpeechChunk, long)>(new UnboundedChannelOptions { SingleReader = true });
    readonly Task worker;
    int queuedPreviews;

    public LocalSpeech(string executable, string model, Action<Cue, bool> deliver, Action<string> error, string language = "auto",
        CancellationToken cancellation = default)
    {
        worker = Task.Run(async () =>
        {
            try { await ProcessAudio(executable, model, deliver, language, cancellation); }
            catch (Exception ex) { error(ex.Message); }
            finally { channel.Writer.TryComplete(); }
        });
    }

    public void Submit(SpeechChunk chunk)
    {
        // Final chunks only reference files. Drop stale previews instead of retaining audio buffers.
        if (!chunk.Final && Interlocked.Increment(ref queuedPreviews) > 2)
        {
            Interlocked.Decrement(ref queuedPreviews);
            return;
        }
        if (!channel.Writer.TryWrite((chunk, Stopwatch.GetTimestamp())) && !chunk.Final)
            Interlocked.Decrement(ref queuedPreviews);
    }

    public Task Finish()
    {
        channel.Writer.TryComplete();
        return worker;
    }

    async Task ProcessAudio(string executable, string model, Action<Cue, bool> deliver, string language, CancellationToken cancellation)
    {
        using var process = new Process
        {
            StartInfo = new ProcessStartInfo(executable)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true,
                ArgumentList = { model, language }
            }
        };
        process.Start();
        using var input = process.StandardInput.BaseStream;
        var output = process.StandardOutput.BaseStream;
        var header = new byte[4];
        await foreach (var (chunk, queued) in channel.Reader.ReadAllAsync())
        {
            if (cancellation.IsCancellationRequested) break;
            if (!chunk.Final)
            {
                Interlocked.Decrement(ref queuedPreviews);
                if (Stopwatch.GetElapsedTime(queued).TotalSeconds > 1.5) continue;
            }
            var samples = chunk.Read();
            string text = "";
            if (samples.Any(x => Math.Abs((int)x) > 250))
            {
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
            deliver(new Cue(chunk.Id, chunk.Frame / 16000d, (chunk.Frame + samples.Length) / 16000d,
                chunk.Track, text), chunk.Final);
        }
        input.Close();
        await process.WaitForExitAsync();
    }
}
