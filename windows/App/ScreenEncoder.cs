using PersonalAgent.Core;
using Windows.Media.Core;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using Windows.Storage;

namespace PersonalAgent;

// Keep segment boundaries on the meeting clock even when closing an MP4 takes time.
sealed class ScreenClock(double start)
{
    const int Length = 30;
    const int Frames = Length * ScreenEncoder.Fps;
    int next;
    public double Start { get; private set; } = start;
    public double Due => Start + (double)next / ScreenEncoder.Fps;

    public TimeSpan? Take(double now)
    {
        if (next == Frames)
        {
            Start += Length;
            next = 0;
            return null;
        }
        // Skip overdue slots, retaining the first and last frame of each segment.
        int slot = next == 0 ? 0 : Math.Clamp((int)((now - Start) * ScreenEncoder.Fps), next, Frames - 1);
        next = slot + 1;
        return TimeSpan.FromSeconds((double)slot / ScreenEncoder.Fps);
    }
}

static class ScreenEncoder
{
    public const int Fps = 15;
    // Rounding up the last fraction of a tick keeps frame 449 ending at exactly 30 seconds.
    public static readonly TimeSpan FrameDuration = TimeSpan.FromTicks((TimeSpan.TicksPerSecond + Fps - 1) / Fps);

    public static (uint Width, uint Height) Dimensions(int width, int height)
    {
        double scale = Math.Min(1, Math.Min(1920d / width, 1080d / height));
        return ((uint)Math.Max(2, (int)(width * scale / 2) * 2), (uint)Math.Max(2, (int)(height * scale / 2) * 2));
    }

    public static MediaEncodingProfile Profile(int width, int height)
    {
        var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD1080p);
        profile.Audio = null;
        var video = profile.Video;
        (video.Width, video.Height) = Dimensions(width, height);
        video.FrameRate.Numerator = Fps;
        video.FrameRate.Denominator = 1;
        video.Bitrate = 4_000_000;
        return profile;
    }

    public static async Task Write(string folder, int width, int height, double start, Func<Task<MediaStreamSample?>> next)
    {
        var format = VideoEncodingProperties.CreateUncompressed(MediaEncodingSubtypes.Bgra8, (uint)width, (uint)height);
        format.FrameRate.Numerator = Fps;
        format.FrameRate.Denominator = 1;
        var source = new MediaStreamSource(new VideoStreamDescriptor(format))
        {
            BufferTime = TimeSpan.Zero, CanSeek = false
        };
        source.Starting += (_, args) => args.Request.SetActualStartPosition(TimeSpan.Zero);
        source.SampleRequested += async (sender, args) =>
        {
            var request = args.Request;
            var deferral = request.GetDeferral();
            try { request.Sample = await next(); }
            catch (Exception) { sender.NotifyError(MediaStreamSourceErrorStatus.Other); }
            finally { deferral.Complete(); }
        };

        long ms = (long)Math.Round(start * 1000);
        var directory = await StorageFolder.GetFolderFromPathAsync(folder);
        var file = await directory.CreateFileAsync($"pending-{ms}.mp4");
        var transcoder = new MediaTranscoder { HardwareAccelerationEnabled = true };
        using (var output = await file.OpenAsync(FileAccessMode.ReadWrite))
        {
            var prepared = await transcoder.PrepareMediaStreamSourceTranscodeAsync(source, output, Profile(width, height));
            if (!prepared.CanTranscode) throw new InvalidOperationException(Ui.T($"视频编码不可用 · {prepared.FailureReason}", $"Video encoding unavailable · {prepared.FailureReason}"));
            await prepared.TranscodeAsync();
        }
        await file.RenameAsync($"screen-{ms}.mp4");
    }
}
