using PersonalAgent.Core;

static void Check(bool pass, string name)
{
    if (!pass) throw new InvalidOperationException(name);
}

if (args.Length == 2 && args[0] == "--exchange")
{
    using var exchange = new Library(args[1]);
    if (exchange.Meetings().Count == 0)
    {
        var record = Meeting.New(DateTimeOffset.FromUnixTimeSeconds(1800000000)) with { Title = "跨平台", Duration = 1, Finished = true };
        exchange.Save(record);
        exchange.Save(record.Id, new Cue("mic-0.wav", 0, 1, "mic", "Test note"));
        var capture = new AudioSession(exchange.Folder(record.Id), _ => {});
        capture.Append("mic", Enumerable.Repeat((short)8192, 16000).ToArray(), 0);
        capture.Finish();
    }
    else
    {
        var record = exchange.Meetings("Swift").Single();
        Check(record.Summary == "来自 Swift", "metadata from Swift");
        var transcript = exchange.Transcript(record.Id);
        Check(transcript.Last().Text == "确认", "note from Swift");
        var samples = new float[16000];
        var mix = new MeetingMix(exchange.Folder(record.Id));
        Check(mix.Read(samples, 0, samples.Length) == 16000 && samples[0] == 0.1875f, "Swift and C# audio");
        Console.WriteLine("PASS C# → Swift → C# calendar epoch, SQLite, metadata, notes and audio timeline");
    }
    return;
}

var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
try
{
    using var library = new Library(root);
    var meeting = Meeting.New(DateTimeOffset.Now);
    library.Save(meeting);
    var folder = library.Folder(meeting.Id);
    var updates = new List<SpeechChunk>();
    var session = new AudioSession(folder, updates.Add);
    var system = Enumerable.Repeat((short)8192, 16000).ToArray();
    var mic = Enumerable.Repeat((short)4096, 16000).ToArray();
    for (int sec = 0; sec < 12; sec++)
    {
        if (sec is 2 or 6) session.ToggleMic();
        if (sec is 7 or 9) session.TogglePause(sec * 16000);
        session.Append("system", system, sec * 16000);
        session.Append("mic", mic, sec * 16000);
    }
    Check(library.Meetings().Single().Duration == 7, "recover completed segments");
    session.Finish();
    Check(session.Position(12 * 16000) == 10 * 16000, "paused clock");
    var parts = AudioPart.Scan(folder).OrderBy(c => c.Frame).ToList();
    Check(parts.Count == 6 && parts.Count(c => c.Track == "mic") == 3, "track segmentation");
    Check(updates.Any(c => !c.Final) && updates.Count(c => c.Final) == 6, "caption stream");
    Check(library.Meetings().Single().Duration == 10, "recover tail");
    var mix = new MeetingMix(folder);
    var data = new float[mix.Frames];
    Check(mix.Read(data, 0, data.Length) == 160000, "mixed length");
    Check(data[0] == 0.1875f && data[35000] == 0.125f && data[^1] == 0.1875f, "mic gap");
    var seek = new MeetingMix(folder, 5.5);
    Check(seek.Read(data, 0, 24000) == 24000 && data[7999] == 0.125f && data[8000] == 0.1875f, "seek");
    library.Save(meeting with { Finished = true, Duration = 10 });
    library.Save(meeting.Id, new Cue("a", 0, 2, "mic", "draft"));
    library.Save(meeting.Id, new Cue("a", 0, 2, "mic", "讨论 SQLite"));
    library.Save(meeting.Id, new Cue("b", 5, 5, null, "重点"));
    Check(library.Transcript(meeting.Id).Count == 2, "upsert");
    Check(library.Meetings("draft").Count == 0 && library.Meetings("sqlite").Count == 1 &&
          library.Meetings("讨论").Count == 1, "search");
    Console.WriteLine("PASS dual tracks, pause, mute, recovery, mixed seek and SQLite transcript");
}
finally { Directory.Delete(root, true); }

foreach (int rate in new[] { 44100, 48000 })
{
    var format = NAudio.Wave.WaveFormat.CreateIeeeFloatWaveFormat(rate, 2);
    var resampler = new Resampler(format);
    int frames = 0;
    float[] stereo = Enumerable.Range(0, 512).SelectMany(i => new[] { 0.5f, 0.25f }).ToArray();
    var bytes = System.Runtime.InteropServices.MemoryMarshal.AsBytes(stereo.AsSpan()).ToArray();
    for (int n = 0; n < 500; n++)
    {
        var samples = resampler.Convert(bytes, bytes.Length);
        frames += samples.Length;
        Check(samples.Max() > 11000 && samples.Max() < 15000, "mono resampling");
    }
    Console.WriteLine($"rate {rate}, frames {frames} vs expected {512 * 500 * 16000d / rate}");
    Check(Math.Abs(frames - 512 * 500 * 16000d / rate) < 20, "duration conversion");
}
if (args.Length == 3)
{
    using var reader = new NAudio.Wave.WaveFileReader(args[2]);
    var bytes = new byte[reader.Length];
    reader.ReadExactly(bytes);
    var pcm = System.Runtime.InteropServices.MemoryMarshal.Cast<byte, short>(bytes).ToArray();
    List<Cue> transcript = [];
    string error = "";
    var worker = new LocalSpeech(args[0], args[1], (cue, final) => { if (final) transcript.Add(cue); }, e => error = e);
    worker.Submit(new("mic-0.wav", "mic", 0, pcm, true));
    await worker.Finish();
    Check(error == "" && transcript.Count == 1 && transcript[0].Text.Contains("meeting", StringComparison.OrdinalIgnoreCase),
        "Whisper " + error);
    Console.WriteLine("PASS C# client and native speech worker");
}
