using NAudio.Wave;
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

    internal bool Complete(WaveFileReader input)
    {
        var format = input.WaveFormat;
        return format.Encoding == WaveFormatEncoding.Pcm && format.SampleRate == AudioSession.Rate &&
            format.Channels == 1 && format.BitsPerSample == 16 && input.Length > 0 && input.Length == (End - Frame) * 2;
    }

    public static double RecoveredDuration(string folder)
    {
        foreach (var part in Scan(folder).OrderByDescending(p => p.End))
        {
            try
            {
                using var reader = new WaveFileReader(part.File);
                if (part.Complete(reader)) return (double)part.End / AudioSession.Rate;
            }
            catch (Exception ex) when (ex is IOException or InvalidDataException or FormatException or UnauthorizedAccessException)
            {
                // A broken tail must not hide an earlier completed recording.
            }
        }
        return 0;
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
        using var file = System.IO.File.OpenRead(File);
        using var input = new WaveFileReader(file);
        // A truncated last sample can otherwise terminate the whole speech worker.
        if (input.Length <= 0 || input.Length % 2 != 0 || input.Length > file.Length - file.Position)
            throw new InvalidDataException(Ui.T("音频分段不完整。", "Incomplete audio segment."));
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
        internal int? NextPreview;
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
            if (last >= 0)
            {
                // Wait 400 ms for the first words, then refresh every 300 ms of speech.
                segment.NextPreview ??= segment.Samples.Count + Rate * (segment.VoiceEnd == 0 ? 4 : 3) / 10;
                segment.VoiceEnd = segment.Samples.Count + last + 1;
            }
            segment.Samples.AddRange(samples[..take]);
            samples = samples[take..];
            at += take;
            // Prefer a 600 ms pause to cutting the next sentence in half.
            bool pause = segment.Samples.Count >= 2 * Rate && segment.VoiceEnd > 0 &&
                segment.Samples.Count - segment.VoiceEnd >= Rate * 6 / 10;
            if (segment.Samples.Count == Rate * 6 || pause) Flush(track);
            else if (segment.NextPreview is int due && segment.Samples.Count >= due)
            {
                segment.NextPreview = null;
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
        part.NextPreview = null;
        part.VoiceEnd = 0;
    }
}

// Read only intersecting segments, preserving silence when one track is muted.
public sealed class MeetingMix : ISampleProvider
{
    // WASAPI asks for small buffers. Decode each short WAV only once per playback.
    sealed class TrackBuffer
    {
        AudioPart? current;
        short[] samples = [];
        int count;

        public ReadOnlySpan<short> Load(AudioPart part, Action? skipped)
        {
            if (part == current) return samples.AsSpan(0, count);
            current = part;
            count = 0;
            try
            {
                using var input = new WaveFileReader(part.File);
                if (!part.Complete(input)) throw new InvalidDataException(Ui.T("音频分段格式不正确。", "Invalid audio format."));
                int frames = checked((int)(input.Length / 2));
                if (samples.Length < frames) samples = new short[frames];
                input.ReadExactly(MemoryMarshal.AsBytes(samples.AsSpan(0, frames)));
                count = frames;
            }
            catch (Exception ex) when (ex is IOException or InvalidDataException or FormatException or UnauthorizedAccessException)
            {
                if (skipped == null) throw new InvalidDataException(Ui.T("音频分段无法读取，已停止导出。", "Export stopped due to an unreadable audio segment."), ex);
                skipped();
            }
            return samples.AsSpan(0, count);
        }
    }

    readonly AudioPart[] parts;
    readonly TrackBuffer mic = new(), system = new();
    readonly Action? skipped;
    readonly bool dualAudio;
    // The UI changes the selection while WASAPI reads the next block.
    public volatile string? Solo;
    public CancellationToken Cancellation { get; init; }
    long position;
    int firstPart;
    public long Frames { get; }
    public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(AudioSession.Rate, 1);

    public MeetingMix(string folder, double start = 0, double duration = 0, bool hasVideo = false, Action? skipped = null)
        : this(AudioPart.Scan(folder), start, duration, hasVideo, skipped) { }

    public MeetingMix(IEnumerable<AudioPart> clips, double start = 0, double duration = 0, bool hasVideo = false,
        Action? skipped = null)
    {
        this.skipped = skipped;
        parts = clips.Where(part =>
        {
            if (part.End > part.Frame) return true;
            if (skipped == null) throw new InvalidDataException(Ui.T("音频分段为空，已停止导出。", "Export stopped due to an empty audio segment."));
            skipped();
            return false;
        }).OrderBy(c => c.Frame).ToArray();
        dualAudio = parts.Any(part => part.Track != parts[0].Track);
        // WASAPI loopback can stop emitting packets while the microphone is muted.
        long audioEnd = parts.Length == 0 ? 0 : parts.Max(c => c.End);
        Frames = parts.Length == 0 && !hasVideo ? 0 :
            Math.Max(audioEnd, (long)Math.Round(duration * AudioSession.Rate));
        position = Math.Clamp((long)Math.Round(start * AudioSession.Rate), 0, Frames);
    }

    public int Read(float[] buffer, int offset, int count)
    {
        // An empty Media Foundation sink cannot finalize (MF_E_SINK_NO_SAMPLES_PROCESSED).
        if (position > 0 && Cancellation.IsCancellationRequested) return 0;
        count = (int)Math.Min(count, Frames - position);
        if (count == 0) return 0;
        Array.Clear(buffer, offset, count);
        var source = dualAudio ? Solo : null;
        float scale = dualAudio && source == null ? 1f / 65536 : 1f / 32768;
        while (firstPart < parts.Length && parts[firstPart].End <= position) firstPart++;
        for (int i = firstPart; i < parts.Length; i++)
        {
            var part = parts[i];
            if (part.Frame >= position + count) break;
            if (part.End <= position || (source != null && source != part.Track)) continue;
            long start = Math.Max(part.Frame, position);
            int length = (int)(Math.Min(part.End, position + count) - start);
            var samples = (part.Track == "mic" ? mic : system).Load(part, skipped);
            if (samples.IsEmpty) continue;
            var slice = samples.Slice((int)(start - part.Frame), length);
            for (int frame = 0; frame < length; frame++)
                buffer[offset + start - position + frame] += slice[frame] * scale;
        }
        position += count;
        return count;
    }
}
