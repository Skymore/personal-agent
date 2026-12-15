using System.Drawing;
using PersonalAgent;
using PersonalAgent.Core;
using Windows.Media.Core;
using Windows.Storage;
using Windows.Storage.Streams;

var area = new Rectangle(0, 0, 1440, 900);
var saved = new Rectangle(-1700, 750, 760, 156);
if (Desktop.Fit(saved, area, 760, 240) != new Rectangle(340, 660, 760, 240) ||
    Desktop.Fit(new Rectangle(120, 620, 760, 156), area, 760, 400) != new Rectangle(120, 376, 760, 400) ||
    Desktop.Fit(saved, area, 2000, 1100) != area)
    throw new Exception("caption panel bounds");
Console.WriteLine("PASS multi-display caption bounds and lower-edge anchoring");

// Exercise native icon creation without publishing anything to the notification area.
using (var tray = new Tray(0, _ => throw new Exception("unexpected tray activation")))
{
    if (!tray.IconsReady) throw new Exception("icon creation");
    var state = new TrayState(true, true, true, false, false, true);
    if (state.Status != "已暂停 · 麦克风已关闭") throw new Exception("tray state");
    Console.WriteLine("PASS native tray icons and paused microphone status");
}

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
    var session = new AudioSession(root, _ => { });
    session.Append("mic", Enumerable.Repeat((short)2048, 7 * 16000).ToArray(), 0);
    session.Append("system", Enumerable.Repeat((short)4096, 7 * 16000).ToArray(), 0);
    session.Finish();
    File.Copy(result.Path, Path.Combine(root, "screen-6000.mp4"));
    var (timeline, width, height) = await ScreenMovie.Timeline(root, TimeSpan.FromSeconds(9));
    if (width != 320 || height != 180 || timeline.Clips.Count != 5 ||
        Math.Abs(timeline.Clips[1].StartTimeInComposition.TotalSeconds - 2.5) > .01 ||
        Math.Abs(timeline.Clips[3].StartTimeInComposition.TotalSeconds - 6) > .01)
        throw new Exception("timeline placement");
    var destination = Path.Combine(root, "result.mp4");
    await ScreenMovie.Export(root, destination, 9);
    var movie = await StorageFile.GetFileFromPathAsync(destination);
    var properties = await movie.Properties.GetVideoPropertiesAsync();
    var clip = await Windows.Media.Editing.MediaClip.CreateFromFileAsync(movie);
    if (clip.EmbeddedAudioTracks.Count != 1 || Math.Abs(properties.Duration.TotalSeconds - 9) > 0.15)
        throw new Exception($"exported audio tracks {clip.EmbeddedAudioTracks.Count} duration {properties.Duration}");
    Console.WriteLine("PASS mixed MP4 with delayed recording start, internal gap and silent tail");
}
finally { Directory.Delete(root, true); }
