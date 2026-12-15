using NAudio.Wave;
using System.Buffers.Binary;
using System.Runtime.InteropServices;

namespace PersonalAgent.Core;

public sealed record AudioPart(string File, string Track, long Frame, long End)
{
    public static List<AudioPart> Missing(string folder, IEnumerable<Cue> existing)
    {
        var covered = existing.Where(c => c.Track != null).GroupBy(c => c.Track!)
            .ToDictionary(g => g.Key, g => new Queue<Cue>(g.OrderBy(c => c.Time)));
        var missing = new List<AudioPart>();
        foreach (var part in Scan(folder).OrderBy(c => c.Frame))
        {
            if (covered.TryGetValue(part.Track, out var cues))
            {
                while (cues.Count > 0 && cues.Peek().End <= part.Frame / 16000d) cues.Dequeue();
                if (cues.Count > 0 && cues.Peek().Time < part.End / 16000d) continue;
            }
            missing.Add(part);
        }
        return missing;
    }

    public static IEnumerable<AudioPart> Scan(string folder)
    {
        if (!Directory.Exists(folder)) yield break;
        foreach (var file in Directory.EnumerateFiles(folder, "*.wav"))
        {
            var parts = Path.GetFileNameWithoutExtension(file).Split('-');
            if (parts.Length != 2 || parts[0] is not ("mic" or "system") || !long.TryParse(parts[1], out var start))
                continue;
            yield return new(file, parts[0], start, start + (new FileInfo(file).Length - 44) / 2);
        }
    }
}

public sealed record SpeechChunk(string Id, string Track, long Frame, short[] Samples, string? File = null)
{
    public bool Final => File != null;

    public short[] Read()
    {
        if (File == null) return Samples;
        using var input = new WaveFileReader(File);
        var bytes = new byte[input.Length];
        input.ReadExactly(bytes);
        return MemoryMarshal.Cast<byte, short>(bytes).ToArray();
    }
}

public sealed class AudioSession(string directory, Action<SpeechChunk> caption)
{
    public const int Rate = 16000;
    const int IdleFrames = Rate * 3 / 2;
    internal const short VoiceThreshold = 250;
    readonly Dictionary<string, Segment> segments = new()
    {
        ["mic"] = new Segment(), ["system"] = new Segment()
    };
    long offset;
    long? pausedAt;
    public bool Paused => pausedAt.HasValue;
    public bool Muted { get; private set; }
    public long Position(long frame) => (pausedAt ?? frame) - offset;

    sealed class Segment
    {
        internal readonly List<short> Samples = new(Rate * 6);
        internal long Start;
        internal int Preview;
        internal int VoiceEnd;
        internal long ActiveSince;
        internal Resampler? Converter;
        internal long? LastInput;
        internal double Peak;

        internal double Decayed(long frame) =>
            Math.Max(0, Peak - Math.Max(0, frame - LastInput.GetValueOrDefault()) * 12d / Rate);

        internal void ResetInput()
        {
            Converter = null;
            Peak = 0;
            LastInput = null;
        }
    }

    public int? Level(string track, long frame)
    {
        var segment = segments[track];
        if (segment.LastInput is not long last || frame - last >= IdleFrames) return null;
        return (int)Math.Ceiling(segment.Decayed(frame));
    }

    // WASAPI loopback may not deliver another buffer after the last spoken word.
    public bool FlushIdle(string track, long frame)
    {
        var segment = segments[track];
        if (segment.LastInput is not long last || frame - last < IdleFrames) return false;
        segment.ResetInput();
        Flush(track);
        return true;
    }

    // A WASAPI callback can still contain samples from before resume or unmute.
    public void Capture(string track, WaveFormat format, byte[] data, int count, long end, Action<short[], long>? send)
    {
        if (Paused || (track == "mic" && Muted)) return;
        var segment = segments[track];
        long frames = (long)Math.Ceiling(count / format.BlockAlign * (double)Rate / format.SampleRate);
        if (end - frames < segment.ActiveSince) return;
        segment.Converter ??= new Resampler(format);
        var samples = segment.Converter.Convert(data, count);
        if (samples.Length == 0) return;
        long start = end - samples.Length;
        if (segment.LastInput.HasValue)
        {
            // WASAPI callback times are estimates. Preserve all samples through scheduling jitter.
            long expected = segment.Start + segment.Samples.Count + offset;
            long gap = start - expected;
            if (gap <= Rate / 4)
            {
                if (gap >= Rate / 20)
                {
                    var padded = new short[gap + samples.Length];
                    samples.CopyTo(padded, gap);
                    samples = padded;
                }
                start = expected;
            }
        }
        Append(track, samples, start);
        int peak = 1;
        foreach (short sample in samples) peak = Math.Max(peak, Math.Abs((int)sample));
        segment.Peak = Math.Max(segment.Decayed(end), 6 + 2 * Math.Log10(peak / 32768d));
        segment.LastInput = end;
        send?.Invoke(samples, Position(start));
    }

    // All frame offsets are monotonic from the session start, including paused time.
    public void Append(string track, ReadOnlySpan<short> samples, long start)
    {
        if (Paused || (track == "mic" && Muted) || samples.IsEmpty) return;
        var segment = segments[track];
        long at = Math.Max(0, Position(start));
        if (at - segment.Start - segment.Samples.Count > Rate / 4) Flush(track);
        while (!samples.IsEmpty)
        {
            if (segment.Samples.Count == 0) segment.Start = Math.Max(at, segment.Start);
            int take = Math.Min(samples.Length, Rate * 6 - segment.Samples.Count);
            int last = samples[..take].LastIndexOfAnyExceptInRange((short)-VoiceThreshold, VoiceThreshold);
            if (last >= 0 && segment.VoiceEnd == 0 && segment.Samples.Count >= 2 * Rate)
            {
                Flush(track);
                continue;
            }
            if (last >= 0) segment.VoiceEnd = segment.Samples.Count + last + 1;
            segment.Samples.AddRange(samples[..take]);
            samples = samples[take..];
            at += take;
            // Prefer a 600 ms pause to cutting the next sentence in half.
            bool pause = segment.Samples.Count >= 2 * Rate && segment.VoiceEnd > 0 &&
                segment.Samples.Count - segment.VoiceEnd >= Rate * 6 / 10;
            if (segment.Samples.Count == Rate * 6 || pause) Flush(track);
            else if (segment.Samples.Count - segment.Preview >= Rate)
            {
                segment.Preview = segment.Samples.Count;
                caption(new($"{track}-{segment.Start}.wav", track, segment.Start, segment.Samples.ToArray()));
            }
        }
    }

    public void TogglePause(long frame)
    {
        if (pausedAt.HasValue)
        {
            offset += frame - pausedAt.Value;
            pausedAt = null;
            foreach (var segment in segments.Values) segment.ActiveSince = frame;
        }
        else
        {
            pausedAt = frame;
            foreach (var segment in segments.Values) segment.ResetInput();
            Finish();
        }
    }

    public void ToggleMic(long frame)
    {
        Muted = !Muted;
        if (!Muted) segments["mic"].ActiveSince = frame;
        segments["mic"].ResetInput();
        Flush("mic");
    }

    public void Finish()
    {
        Flush("mic");
        Flush("system");
    }

    void Flush(string track)
    {
        var part = segments[track];
        if (part.Samples.Count == 0) return;
        var id = $"{track}-{part.Start}.wav";
        var path = Path.Combine(directory, id);
        var samples = part.Samples.ToArray();
        using (var file = File.Create(path + ".pending"))
        using (var writer = new BinaryWriter(file))
        {
            int bytes = samples.Length * 2;
            writer.Write("RIFF"u8); writer.Write(bytes + 36);
            writer.Write("WAVEfmt "u8); writer.Write(16);
            writer.Write((short)1); writer.Write((short)1);
            writer.Write(Rate); writer.Write(Rate * 2);
            writer.Write((short)2); writer.Write((short)16);
            writer.Write("data"u8); writer.Write(bytes);
            writer.Write(MemoryMarshal.AsBytes(samples.AsSpan()));
        }
        File.Move(path + ".pending", path, true);
        caption(new(id, track, part.Start, [], path));
        part.Start += samples.Length;
        part.Samples.Clear();
        part.Preview = 0;
        part.VoiceEnd = 0;
    }
}

// Read only intersecting segments, preserving silence when one track is muted.
public sealed class MeetingMix : ISampleProvider
{
    readonly AudioPart[] parts;
    long position;
    int firstPart;
    public long Frames { get; }
    public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(AudioSession.Rate, 1);

    public MeetingMix(string folder, double start = 0, double duration = 0, bool hasVideo = false)
    {
        parts = AudioPart.Scan(folder).OrderBy(c => c.Frame).ToArray();
        // WASAPI loopback can stop emitting packets while the microphone is muted.
        long audioEnd = parts.Length == 0 ? 0 : parts.Max(c => c.End);
        Frames = parts.Length == 0 && !hasVideo ? 0 :
            Math.Max(audioEnd, (long)Math.Round(duration * AudioSession.Rate));
        position = Math.Clamp((long)(start * AudioSession.Rate), 0, Frames);
    }

    public int Read(float[] buffer, int offset, int count)
    {
        count = (int)Math.Min(count, Frames - position);
        if (count == 0) return 0;
        Array.Clear(buffer, offset, count);
        while (firstPart < parts.Length && parts[firstPart].End <= position) firstPart++;
        for (int i = firstPart; i < parts.Length; i++)
        {
            var part = parts[i];
            if (part.Frame >= position + count) break;
            if (part.End <= position) continue;
            long start = Math.Max(part.Frame, position);
            int length = (int)(Math.Min(part.End, position + count) - start);
            using var file = File.OpenRead(part.File);
            file.Position = 44 + 2 * (start - part.Frame);
            var bytes = new byte[length * 2];
            file.ReadExactly(bytes);
            for (int frame = 0; frame < length; frame++)
                buffer[offset + start - position + frame] += BinaryPrimitives.ReadInt16LittleEndian(bytes.AsSpan(frame * 2)) / 65536f;
        }
        position += count;
        return count;
    }
}
