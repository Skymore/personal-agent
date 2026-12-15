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

readonly record struct MeetingMedia(bool Audio, bool Video, double Duration)
{
    public static async Task<MeetingMedia> Inspect(string folder, Meeting meeting)
    {
        var audio = AudioPart.Scan(folder).Any();
        var last = ScreenPart.Scan(folder).MaxBy(part => part.Start);
        double duration = meeting.Duration;
        if (!meeting.Finished && last != null)
        {
            var file = await StorageFile.GetFileFromPathAsync(last.File);
            var video = await file.Properties.GetVideoPropertiesAsync();
            duration = Math.Max(duration, (last.Start + video.Duration).TotalSeconds);
        }
        return new(audio, last != null, duration);
    }
}

static class ScreenMovie
{
    public static async Task<(MediaComposition Composition, uint Width, uint Height)> Timeline(
        string folder, TimeSpan duration)
    {
        var parts = ScreenPart.Scan(folder).OrderBy(p => p.Start).ToArray();
        var composition = new MediaComposition();
        void FillTo(TimeSpan start)
        {
            var gap = start - composition.Duration;
            if (gap > TimeSpan.Zero)
                composition.Clips.Add(MediaClip.CreateFromColor(Color.FromArgb(255, 0, 0, 0), gap));
        }
        uint width = 0, height = 0;
        foreach (var part in parts)
        {
            var file = await StorageFile.GetFileFromPathAsync(part.File);
            var clip = await MediaClip.CreateFromFileAsync(file);
            var format = clip.GetVideoEncodingProperties();
            width = Math.Max(width, format.Width);
            height = Math.Max(height, format.Height);
            FillTo(part.Start);
            var overlap = composition.Duration - part.Start;
            if (overlap >= clip.OriginalDuration) continue;
            if (overlap > TimeSpan.Zero) clip.TrimTimeFromStart = overlap;
            composition.Clips.Add(clip);
        }
        if (parts.Length > 0) FillTo(duration);
        return (composition, width, height);
    }

    public static async Task Export(string folder, string destination, double seconds)
    {
        var mix = new MeetingMix(folder, duration: seconds, hasVideo: true);
        var duration = TimeSpan.FromSeconds(mix.Frames / (double)AudioSession.Rate);
        var (composition, width, height) = await Timeline(folder, duration);
        if (composition.Clips.Count == 0) throw new InvalidOperationException("这条记录没有录屏。");
        var temp = Guid.NewGuid().ToString();
        var audio = Path.Combine(Path.GetTempPath(), temp + ".wav");
        var movie = Path.Combine(Path.GetDirectoryName(destination)!, temp + ".mp4");
        try
        {
            WaveFileWriter.CreateWaveFile16(audio, mix);
            var wav = await StorageFile.GetFileFromPathAsync(audio);
            composition.BackgroundAudioTracks.Add(await BackgroundAudioTrack.CreateFromFileAsync(wav));
            var directory = await StorageFolder.GetFolderFromPathAsync(Path.GetDirectoryName(movie)!);
            var output = await directory.CreateFileAsync(Path.GetFileName(movie));
            var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD1080p);
            profile.Video.Width = width;
            profile.Video.Height = height;
            profile.Video.FrameRate.Numerator = ScreenEncoder.Fps;
            profile.Video.FrameRate.Denominator = 1;
            var result = await composition.RenderToFileAsync(output, MediaTrimmingPreference.Precise, profile);
            if (result != TranscodeFailureReason.None) throw new InvalidOperationException($"视频导出失败 · {result}");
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
