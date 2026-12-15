using NAudio.Wave;
using PersonalAgent.Core;
using Windows.Media.Editing;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using Windows.Storage;
using Windows.UI;

namespace PersonalAgent;

sealed record ScreenPart(string File, TimeSpan Start)
{
    public async Task<MediaClip?> Open()
    {
        try
        {
            var file = await StorageFile.GetFileFromPathAsync(File);
            var clip = await MediaClip.CreateFromFileAsync(file);
            var format = clip.GetVideoEncodingProperties();
            if (clip.OriginalDuration > TimeSpan.Zero && format.Width > 0 && format.Height > 0) return clip;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or
            System.Runtime.InteropServices.COMException or InvalidOperationException or NotSupportedException) { }
        return null;
    }

    public static IEnumerable<ScreenPart> Scan(string folder)
    {
        if (!Directory.Exists(folder)) yield break;
        foreach (var file in Directory.EnumerateFiles(folder, "screen-*.mp4"))
        {
            if (long.TryParse(Path.GetFileNameWithoutExtension(file)[7..], out var ms))
                yield return new(file, TimeSpan.FromMilliseconds(ms));
        }
    }
}

readonly record struct MeetingMedia(AudioPart[] Clips, bool Video, double Duration)
{
    public int AudioTracks { get; } = Clips.Where(p => p.End > p.Frame).Select(p => p.Track).Distinct().Count();
    public bool Audio => AudioTracks != 0;

    public static async Task<MeetingMedia> Inspect(string folder, Meeting meeting)
    {
        var audio = AudioPart.Scan(folder).ToArray();
        var videos = ScreenPart.Scan(folder);
        if (meeting.Finished) return new(audio, videos.Any(), meeting.Duration);
        foreach (var part in videos.OrderByDescending(p => p.Start))
        {
            if (await part.Open() is not { } clip) continue;
            double end = (part.Start + clip.OriginalDuration).TotalSeconds;
            return new(audio, true, Math.Max(meeting.Duration, end));
        }
        return new(audio, false, meeting.Duration);
    }
}

static class ScreenMovie
{
    public static async Task<(MediaComposition Composition, uint Width, uint Height)> Timeline(
        string folder, TimeSpan duration, Action? skipped = null, CancellationToken cancellation = default)
    {
        var parts = ScreenPart.Scan(folder).OrderBy(p => p.Start).ToArray();
        var composition = new MediaComposition();
        void FillTo(TimeSpan start)
        {
            var gap = start - composition.Duration;
            // Segment filenames have millisecond precision. Do not insert black flashes for sub-ms rounding.
            if (gap >= TimeSpan.FromMilliseconds(1))
                composition.Clips.Add(MediaClip.CreateFromColor(Color.FromArgb(255, 0, 0, 0), gap));
        }
        uint width = 0, height = 0;
        foreach (var part in parts)
        {
            cancellation.ThrowIfCancellationRequested();
            if (await part.Open() is not { } clip)
            {
                if (skipped == null) throw new InvalidDataException(Ui.T("录屏分段无法读取，已停止导出。", "Export stopped due to an unreadable video segment."));
                skipped();
                continue;
            }
            var format = clip.GetVideoEncodingProperties();
            width = Math.Max(width, format.Width);
            height = Math.Max(height, format.Height);
            FillTo(part.Start);
            var overlap = composition.Duration - part.Start;
            if (overlap >= clip.OriginalDuration) continue;
            if (overlap > TimeSpan.Zero) clip.TrimTimeFromStart = overlap;
            composition.Clips.Add(clip);
        }
        if (width > 0) FillTo(duration);
        return (composition, width, height);
    }

    public static async Task Export(string folder, string destination, double seconds,
        CancellationToken cancellation = default)
    {
        cancellation.ThrowIfCancellationRequested();
        var mix = new MeetingMix(folder, duration: seconds, hasVideo: true) { Cancellation = cancellation };
        var duration = TimeSpan.FromSeconds(mix.Frames / (double)AudioSession.Rate);
        var (composition, width, height) = await Timeline(folder, duration, cancellation: cancellation);
        if (composition.Clips.Count == 0) throw new InvalidOperationException(Ui.T("这条记录没有录屏。", "This meeting has no screen recording."));
        var temp = Guid.NewGuid().ToString();
        var audio = Path.Combine(Path.GetTempPath(), temp + ".wav");
        var movie = Path.Combine(Path.GetDirectoryName(destination)!, temp + ".mp4");
        try
        {
            WaveFileWriter.CreateWaveFile16(audio, mix);
            cancellation.ThrowIfCancellationRequested();
            var wav = await StorageFile.GetFileFromPathAsync(audio);
            composition.BackgroundAudioTracks.Add(await BackgroundAudioTrack.CreateFromFileAsync(wav));
            var directory = await StorageFolder.GetFolderFromPathAsync(Path.GetDirectoryName(movie)!);
            var output = await directory.CreateFileAsync(Path.GetFileName(movie));
            var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD1080p);
            profile.Video.Width = width;
            profile.Video.Height = height;
            profile.Video.FrameRate.Numerator = ScreenEncoder.Fps;
            profile.Video.FrameRate.Denominator = 1;
            var result = await composition.RenderToFileAsync(output, MediaTrimmingPreference.Precise, profile)
                .AsTask(cancellation);
            cancellation.ThrowIfCancellationRequested();
            if (result != TranscodeFailureReason.None) throw new InvalidOperationException(Ui.T($"视频导出失败 · {result}", $"Video export failed · {result}"));
            File.Move(movie, destination, true);
        }
        finally
        {
            composition.BackgroundAudioTracks.Clear();
            File.Delete(audio);
            File.Delete(movie);
        }
    }
}
