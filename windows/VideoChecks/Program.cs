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
    // Drive the real encoder with a synthetic clock. Opening each encoder takes 230 ms.
    var continuous = Directory.CreateDirectory(Path.Combine(root, "continuous")).FullName;
    var cadence = new ScreenClock(0);
    var pixels = new byte[96 * 64 * 4];
    for (int segment = 0; segment < 2; segment++)
    {
        double origin = cadence.Start;
        double now = origin + .230;
        int calls = 0;
        TimeSpan lastStamp = TimeSpan.MinValue;
        Task<MediaStreamSample?> TimedFrame()
        {
            now = Math.Max(now, cadence.Due) + (++calls % 100 == 0 ? .110 : .003);
            if (cadence.Take(now) is not { } at) return Task.FromResult<MediaStreamSample?>(null);
            if (at <= lastStamp || (calls == 1 && at != TimeSpan.Zero)) throw new Exception("invalid time stamp");
            lastStamp = at;
            using var data = new DataWriter();
            data.WriteBytes(pixels);
            var sample = MediaStreamSample.CreateFromBuffer(data.DetachBuffer(), at);
            sample.Duration = ScreenEncoder.FrameDuration;
            return Task.FromResult<MediaStreamSample?>(sample);
        }
        await ScreenEncoder.Write(continuous, 96, 64, origin, TimedFrame);
        if (calls >= 451 || calls < 400 || cadence.Start != origin + 30 ||
            Math.Abs(lastStamp.TotalSeconds - 449d / 15) > .0001) throw new Exception("segment clock slip");
    }
    var (joined, _, _) = await ScreenMovie.Timeline(continuous, TimeSpan.FromSeconds(60));
    if (joined.Clips.Count != 2 || Math.Abs(joined.Duration.TotalSeconds - 60) > .001 ||
        Math.Abs(joined.Clips[1].StartTimeInComposition.TotalSeconds - 30) > .001)
        throw new Exception("rollover durations: " + string.Join(", ", joined.Clips.Select(c => c.TrimmedDuration.Ticks)));
    Console.WriteLine("PASS contiguous 30s H.264 rollover with late frames and delayed encoder startup");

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
    var recovered = await MeetingMedia.Inspect(root, Meeting.New(DateTimeOffset.UtcNow));
    if (recovered.Audio || !recovered.Video || Math.Abs(recovered.Duration - 4.5) > .15)
        throw new Exception($"screen-only recovery {recovered}");
    var silent = new MeetingMix(root, 3.5, 6, hasVideo: true);
    var samples = Enumerable.Repeat(1f, 40001).ToArray();
    if (silent.Read(samples, 0, samples.Length) != 40000 || samples.Take(40000).Any(x => x != 0))
        throw new Exception("screen-only playback clock");
    var slides = Path.Combine(root, "slides.mp4");
    await ScreenMovie.Export(root, slides, 6);
    var file = await StorageFile.GetFileFromPathAsync(slides);
    var slideInfo = await file.Properties.GetVideoPropertiesAsync();
    if (Math.Abs(slideInfo.Duration.TotalSeconds - 6) > .15 || AudioPart.Scan(root).Any())
        throw new Exception($"screen-only MP4 duration {slideInfo.Duration}");
    Console.WriteLine("PASS screen-only recovery, silent playback and MP4 without source WAVs");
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
    var scratch = Directory.CreateDirectory(Path.Combine(root, "cancel-movie")).FullName;
    var prior = Path.Combine(scratch, "prior.mp4");
    File.WriteAllText(prior, "original");
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(15));
    var rendering = ScreenMovie.Export(root, prior, 90, stop.Token);
    while (!rendering.IsCompleted && Directory.GetFiles(scratch).Length == 1) await Task.Delay(5);
    stop.Cancel();
    try { await rendering; throw new Exception("movie export not cancelled"); }
    catch (OperationCanceledException) { }
    if (File.ReadAllText(prior) != "original" || Directory.GetFiles(scratch).Length != 1)
        throw new Exception("cancelled movie export left a partial file");
    Console.WriteLine("PASS cancelled MP4 render preserves the existing file");
    var destination = Path.Combine(root, "result.mp4");
    await ScreenMovie.Export(root, destination, 9);
    var movie = await StorageFile.GetFileFromPathAsync(destination);
    var properties = await movie.Properties.GetVideoPropertiesAsync();
    var clip = await Windows.Media.Editing.MediaClip.CreateFromFileAsync(movie);
    if (clip.EmbeddedAudioTracks.Count != 1 || Math.Abs(properties.Duration.TotalSeconds - 9) > 0.15)
        throw new Exception($"exported audio tracks {clip.EmbeddedAudioTracks.Count} duration {properties.Duration}");
    Console.WriteLine("PASS mixed MP4 with delayed recording start, internal gap and silent tail");

    File.WriteAllText(Path.Combine(root, "screen-5000.mp4"), "damaged");
    File.WriteAllText(Path.Combine(root, "screen-9000.mp4"), "damaged");
    var interrupted = await MeetingMedia.Inspect(root, Meeting.New(DateTimeOffset.UtcNow));
    if (!interrupted.Video || interrupted.AudioTracks != 2 || Math.Abs(interrupted.Duration - 8) > .15)
        throw new Exception($"readable tail {interrupted}");
    int skipped = 0;
    var (partial, _, _) = await ScreenMovie.Timeline(root, TimeSpan.FromSeconds(9), () => skipped++);
    if (skipped != 2 || partial.Clips.Count != 5 ||
        Math.Abs(partial.Clips[3].StartTimeInComposition.TotalSeconds - 6) > .01)
        throw new Exception("damaged screen segment changed the timeline");
    var existingMovie = Path.Combine(root, "existingMovie.mp4");
    File.WriteAllText(existingMovie, "original");
    try
    {
        await ScreenMovie.Export(root, existingMovie, 9);
        throw new Exception("incomplete export was accepted");
    }
    catch (InvalidDataException) { }
    if (File.ReadAllText(existingMovie) != "original") throw new Exception("earlier export lost");
    Console.WriteLine("PASS damaged MP4 isolation, recovered duration and original export preserved");
}
finally { Directory.Delete(root, true); }
