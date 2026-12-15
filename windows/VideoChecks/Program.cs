using PersonalAgent;
using Windows.Media.Core;
using Windows.Storage;
using Windows.Storage.Streams;

if (ScreenEncoder.Dimensions(3840, 2160) != (1920, 1080) || ScreenEncoder.Dimensions(901, 601) != (900, 600))
    throw new Exception("screen dimensions");
var root = Directory.CreateTempSubdirectory().FullName;
try
{
    int frame = 0;
    Task<MediaStreamSample?> Next()
    {
        if (frame >= 30) return Task.FromResult<MediaStreamSample?>(null);
        using var writer = new DataWriter();
        writer.WriteBytes(Enumerable.Repeat((byte)(32 + frame * 5), 320 * 180 * 4).ToArray());
        var sample = MediaStreamSample.CreateFromBuffer(writer.DetachBuffer(), TimeSpan.FromSeconds(frame++ / 15d));
        sample.Duration = TimeSpan.FromSeconds(1d / 15);
        return Task.FromResult<MediaStreamSample?>(sample);
    }
    await ScreenEncoder.Write(root, 320, 180, 2.5, Next);
    var result = await StorageFile.GetFileFromPathAsync(Path.Combine(root, "screen-2500.mp4"));
    var video = await result.Properties.GetVideoPropertiesAsync();
    if (video.Width != 320 || video.Height != 180 || Math.Abs(video.Duration.TotalSeconds - 2) > .15 ||
        Directory.EnumerateFiles(root).Count() != 1)
        throw new Exception($"video {video.Width}x{video.Height} duration {video.Duration}");
    Console.WriteLine("PASS synthetic BGRA to H.264, timestamps, frame size and finalized file");
}
finally { Directory.Delete(root, true); }
