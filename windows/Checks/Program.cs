using System.Collections.Specialized;
using PersonalAgent.Core;

static void Check(bool pass, string name)
{
    if (!pass) throw new InvalidOperationException(name);
}

if (args.Contains("-session"))
{
    Console.InputEncoding = Console.OutputEncoding = new System.Text.UTF8Encoding(false);
    int count = 0;
    while (await Console.In.ReadLineAsync() is string line)
    {
        using var doc = System.Text.Json.JsonDocument.Parse(line);
        var value = doc.RootElement;
        if (args.Last() == "openai") Check(value.GetProperty("key").GetString() == "synthetic-token", "session key");
        var prompt = (args.Last() == "openai" ? value.GetProperty("prompt") : value).GetString()!;
        count++;
        if (prompt.EndsWith("stall")) { await Task.Delay(8000); return; }
        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new
        {
            status = prompt.EndsWith("quota") ? 6 : 0, text = count + prompt[prompt.IndexOf('\n')..]
        }));
    }
    return;
}

if (args is ["--native-speech", var binary, var testModel])
{
    var dir = Directory.CreateTempSubdirectory("会议 音频 é ");
    try
    {
        var model = Path.Combine(dir.FullName, "ggml-tiny.bin");
        File.Copy(testModel, model);
        var installed = Path.Combine(dir.FullName, Path.GetFileName(binary));
        File.Copy(binary, installed);
        var messages = new List<Cue>();
        var errors = new List<string>();
        var engine = new LocalSpeech(installed, model, (cue, final) =>
        {
            if (final) messages.Add(cue);
        }, errors.Add, "en");
        // Include CR, LF and Ctrl-Z in actual PCM. A text-mode Windows pipe mangles these bytes.
        short[] signal = Enumerable.Range(0, 16000).Select(i => (short)(i % 2 == 0 ? 0x1a0a : 0x0a0d)).ToArray();
        var recording = new AudioSession(dir.FullName, engine.Submit);
        recording.Append("mic", signal, 0);
        recording.Append("system", signal, 16000);
        recording.Finish();
        await engine.Finish().WaitAsync(TimeSpan.FromSeconds(60));
        Check(errors.Count == 0, string.Join(", ", errors));
        Check(messages.Count == 2 && messages[0] is { Track: "mic", Time: 0, End: 1 } &&
            messages[1] is { Track: "system", Time: 1, End: 2 }, "native WAV messages");
        Console.WriteLine("PASS native Whisper worker, Unicode installation path and binary PCM from both tracks");
    }
    finally { dir.Delete(true); }
    return;
}

static async Task CheckBulkEdits(Library library, string meeting)
{
    var session = Guid.NewGuid();
    for (int i = 0; i < 5000; i++)
        library.Save(meeting, new Cue($"{session}-{i}", i, i + 1, "system", "这是一条合成会议记录。", Speaker: i % 4 == 0 ? "B" : "A"));
    var rows = new TranscriptRows(library.Transcript(meeting));
    var original = rows[1];
    library.Save(meeting, original with { Translation = "A synthetic meeting." });
    int refreshes = 0;
    rows.CollectionChanged += (_, _) => refreshes++;
    var elapsed = System.Diagnostics.Stopwatch.StartNew();
    var pending = library.CorrectAsync(meeting, original, original with { SpeakerName = "Taylor" }, true);
    int ticks = 0;
    while (!pending.IsCompleted) { await Task.Delay(5); ticks++; }
    var changes = await pending;
    long saved = elapsed.ElapsedMilliseconds;
    rows.ApplyCorrections(changes);
    long published = elapsed.ElapsedMilliseconds - saved;
    Check(ticks > 0 && refreshes == 1 && rows[0].SpeakerName == null && rows[1].Translation == "A synthetic meeting." &&
        rows.Matches("Taylor").Count == 3750 && rows.SequenceEqual(library.Transcript(meeting)) &&
        library.Meetings("Taylor").Single().Id == meeting, "bulk correction, translation, search and list refresh");
    Console.WriteLine($"PASS 3750 speaker edits across 5k rows, {saved} ms to save, {published} ms to publish, one refresh, {ticks} ticks");
}

// Run this executable as a synthetic agent-cloud to exercise the actual pipes and arguments.
if (args.Length > 0 && args[0] == "-language")
{
    Check(args is ["-language", "zh-CN", "-speakers", "assemblyai"] or ["-language", "zh-CN", "assemblyai"],
        "AssemblyAI arguments exclude key and AWS settings");
    Console.OutputEncoding = new System.Text.UTF8Encoding(false);
    using var data = new MemoryStream();
    await Console.OpenStandardInput().CopyToAsync(data);
    byte[] prefix = System.Text.Encoding.UTF8.GetBytes("synthetic-assembly" + Environment.NewLine);
    byte[] payload = data.ToArray();
    Check(payload.Length == prefix.Length + 1600 && payload.AsSpan().StartsWith(prefix)
        && payload[prefix.Length] == 0 && payload[prefix.Length + 1] == 16, "AssemblyAI key and PCM");
    if (!args.Contains("-speakers")) Environment.Exit(5);
    Console.WriteLine("""{"start":0,"end":0.04,"text":"临时","final":false}""");
    Console.WriteLine("""{"start":0,"end":0.05,"text":"定稿","speaker":"A","final":true}""");
    return;
}

if (args.Length > 0 && args[0] == "-model")
{
    Check(args is ["-model", "mock-openai", "openai"], "OpenAI arguments must only contain model and command");
    Console.InputEncoding = Console.OutputEncoding = new System.Text.UTF8Encoding(false);
    var input = System.Text.Json.JsonSerializer.Deserialize<Dictionary<string, string>>(await Console.In.ReadToEndAsync())!;
    Check(input.Count == 2 && input["key"] == "synthetic-token", "pipe-only API token");
    switch (input["prompt"])
    {
        case "auth": Environment.Exit(5); break;
        case "quota": Environment.Exit(6); break;
        case "timeout": Environment.Exit(7); break;
        case "项目 A\n会议原文": Console.WriteLine("模拟回复"); break;
        default: throw new Exception("unexpected prompt");
    }
    return;
}

if (args.Length > 0 && args[0] == "-region")
{
    Console.InputEncoding = Console.OutputEncoding = new System.Text.UTF8Encoding(false);
    if (args[3] == "recover")
    {
        var input = Console.OpenStandardInput();
        var first = new byte[2];
        await input.ReadExactlyAsync(first);
        if (first[1] == 4) Environment.Exit(7);
        using var tail = new MemoryStream();
        await input.CopyToAsync(tail);
        Check(first[1] == 16 && tail.Length == 1598, "replayed PCM during reconnect");
        Console.WriteLine("""{"start":0,"end":0.05,"text":"已恢复","final":true}""");
        return;
    }
    if (int.TryParse(args[3], out var code))
    {
        if (code != 8 && args.Last() == "converse") await Console.In.ReadToEndAsync();
        Environment.Exit(code);
    }
    Check(args[1] == "us-west-2" && args[2] == "-profile" && args[3] == "test profile", "cloud options");
    if (args.Last() == "transcribe")
    {
        using var input = Console.OpenStandardInput();
        byte[] pcm = new byte[3200];
        await input.ReadExactlyAsync(pcm);
        Check(pcm[1] == 16 && args.Contains("-speakers"), "raw PCM");
        Console.WriteLine("""{"start":0,"end":0.1,"text":"draft","speaker":"0","final":false}""");
        Check(input.ReadByte() == -1, "unexpected additional PCM");
        Console.WriteLine("""{"start":0,"end":0.05,"text":"远端","speaker":"0","final":true}""");
        Console.WriteLine("""{"start":0.05,"end":0.1,"text":"回复","speaker":"1","final":true}""");
        Console.WriteLine("""{"start":0.1,"end":0.1,"text":"abandoned","final":false}""");
    }
    else
    {
        Check(args.Last() == "converse" && args.Contains("test-model"), "model arguments");
        var prompt = await Console.In.ReadToEndAsync();
        if (prompt.StartsWith("slow:"))
        {
            File.WriteAllText(prompt[5..], "");
            await Task.Delay(10000);
            Console.WriteLine("迟到的回复");
            return;
        }
        if (prompt is "limit" or "filtered")
        {
            Console.WriteLine("不完整内容");
            Environment.Exit(prompt == "limit" ? 3 : 4);
        }
        Check(prompt.Contains("远端"), "transcript");
        if (prompt.Contains("Write English meeting minutes"))
        {
            Check(prompt.Contains("[00:00:01] Speaker 0 远端"), "English summary preserves the original text");
            Console.WriteLine("Review\nUnassigned\nDecision [00:00:04]");
        }
        else if (prompt.Contains("标题"))
        {
            Check(prompt.Contains("[00:00:01] 发言人 0 远端") && prompt.Contains("[00:00:04] 发言人 0 远端"),
                "timestamped transcript");
            Console.WriteLine("会议标题\n测试项目\n纪要 [00:00:04]");
        }
        else Console.WriteLine("译文");
    }
    return;
}

if (args.Length == 2 && args[0] == "--fake-model")
{
    using var input = Console.OpenStandardInput();
    using var output = Console.OpenStandardOutput();
    var header = new byte[4];
    int request = 0;
    while (input.ReadByte() is int first && first >= 0)
    {
        header[0] = (byte)first;
        input.ReadExactly(header, 1, 3);
        int length = System.Buffers.Binary.BinaryPrimitives.ReadInt32LittleEndian(header);
        var samples = new byte[length];
        input.ReadExactly(samples);
        if (args[1].StartsWith("stall:"))
        {
            File.WriteAllText(args[1][6..], "");
            await Task.Delay(4000);
        }
        if (args[1] == "timing")
            Check(length == 13120 && samples[6401] == 16, "full input for recognition");
        else Check(length > 0 && samples[1] is 16 or 32, "PCM from WAV");
        if (++request == 3 && args[1] == "interrupt") return;
        System.Buffers.Binary.BinaryPrimitives.WriteInt32LittleEndian(header, 2);
        output.Write(header);
        output.Write("ok"u8);
        output.Flush();
    }
    return;
}

if (args.Length == 2 && args[0] == "--exchange")
{
    using var exchange = new Library(args[1]);
    if (exchange.Meetings().Count == 0)
    {
        var record = Meeting.New(DateTimeOffset.FromUnixTimeSeconds(1800000000)) with { Title = "跨平台", Duration = 1, Finished = true };
        exchange.Save(record with { CalendarLink = new("test", "合成日程", record.Created, record.Created + 60, ["周明"]) });
        exchange.Save(record.Id, new Cue("mic-0.wav", 0, 1, "mic", "Test note"));
        exchange.Save(SavedAnswer.New("测试问题", "来自 C# [1]", exchange.FindEvidence(["note"], [record])));
        exchange.Save(new DailyReport(DailyReport.Key(record.LocalDate), record.Created,
            [new ProjectDay("Alpha", [record.Id], "来自 Windows")]));
        var capture = new AudioSession(exchange.Folder(record.Id), _ => {});
        capture.Append("mic", Enumerable.Repeat((short)8192, 16000).ToArray(), 0);
        capture.Finish();
    }
    else
    {
        var record = exchange.Meetings("Swift").Single();
        Check(record.Summary == "来自 Swift", "metadata from Swift");
        Check(exchange.Report(record.LocalDate)?.Projects.Single().Text == "日报 Swift", "report from Swift");
        Check(record.CalendarLink?.Attendees.Single() == "周明", "calendar round trip");
        var transcript = exchange.Transcript(record.Id);
        Check(transcript.Last().Text == "确认", "note from Swift");
        Check(transcript[1].Label == "Taylor" && exchange.Meetings("Taylor").Count == 1, "speaker name from Swift");
        var saved = exchange.Answers().First();
        Check(saved.Text == "来自 Swift [1]" && exchange.Resolve(saved).Single().Cue.Label == "Taylor", "Swift answer");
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
    if (args is ["--hour"])
    {
        var source = new AudioSession(folder, _ => { });
        var voice = new short[6 * AudioSession.Rate];
        var remote = new short[voice.Length];
        for (int block = 0; block < 600; block++)
        {
            voice[0] = (short)(4000 + block);
            remote[0] = 8000;
            remote[^1] = (short)(-4000 - block);
            source.Append("mic", voice, block * voice.Length);
            source.Append("system", remote, block * voice.Length);
        }
        source.Finish();
        Check(AudioPart.Scan(folder).Count() == 1200 && library.Meetings().Single().Duration == 3600, "hour recovery");
        var mixed = new MeetingMix(folder);
        var buffer = new float[4096];
        long cursor = 0;
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        long allocated = GC.GetAllocatedBytesForCurrentThread();
        while (mixed.Read(buffer, 0, buffer.Length) is int count && count > 0)
        {
            for (int j = 0; j < count; j++, cursor++)
            {
                long block = cursor / voice.Length, at = cursor % voice.Length;
                long expected = at == 0 ? 12000 + block : at == voice.Length - 1 ? -4000 - block : 0;
                if (buffer[j] != expected / 65536f) throw new InvalidOperationException($"mix drift at {cursor}");
            }
        }
        Console.WriteLine($"1h mix {stopwatch.ElapsedMilliseconds} ms, {(GC.GetAllocatedBytesForCurrentThread() - allocated) / 1024 / 1024} MiB allocated");
        Check(cursor == 3600 * 16000, "full mixed timeline");
        var clips = AudioPart.Scan(folder).ToArray();
        int[] boundaries = [1, 300, 599];
        stopwatch.Restart();
        allocated = GC.GetAllocatedBytesForCurrentThread();
        for (int attempt = 0; attempt < 30; attempt++)
        {
            int block = boundaries[attempt % boundaries.Length];
            var window = new MeetingMix(clips, block * 6d - .01);
            Check(window.Read(buffer, 0, 320) == 320 && buffer[159] == (-3999 - block) / 65536f &&
                buffer[160] == (12000 + block) / 65536f, "seek across segment boundary");
        }
        Console.WriteLine($"30 seeks {stopwatch.ElapsedMilliseconds} ms, {(GC.GetAllocatedBytesForCurrentThread() - allocated) / 1024 / 1024} MiB allocated");
        var exact = new MeetingMix(clips, 1001d / 16000);
        var section = new float[voice.Length];
        Check(exact.Read(section, 0, section.Length) == section.Length &&
            section[voice.Length - 1001] == 12001 / 65536f, "seek from sample 1001");
        Console.WriteLine("PASS 1h C# dual-track mix, 1200 segments, full PCM markers and random seeks");
        await CheckBulkEdits(library, meeting.Id);
        return;
    }
    var damagedFolder = Directory.CreateDirectory(Path.Combine(root, "damaged")).FullName;
    var damagedSession = new AudioSession(damagedFolder, _ => { });
    for (int second = 0; second < 3; ++second)
    {
        damagedSession.Append("mic", Enumerable.Repeat((short)4096, 16000).ToArray(), second * 16000);
        damagedSession.Append("system", Enumerable.Repeat((short)8192, 16000).ToArray(), second * 16000);
        damagedSession.Finish();
    }
    var middle = Path.Combine(damagedFolder, "system-16000.wav");
    File.WriteAllBytes(middle, Enumerable.Repeat((byte)127, 32044).ToArray());
    int unreadable = 0;
    var partial = new MeetingMix(damagedFolder, skipped: () => unreadable++);
    var sample = new float[160];
    for (int packet = 0; packet < 300; packet++)
    {
        float level = packet is >= 100 and < 200 ? .0625f : .1875f;
        Check(partial.Read(sample, 0, 160) == 160 && sample.All(value => value == level),
            $"unreadable audio leaked into packet {packet} with level {sample[0]}");
    }
    Check(unreadable == 1, "report only once for the damaged WAV");
    try
    {
        new MeetingMix(damagedFolder).Read(new float[48000], 0, 48000);
        throw new Exception("export accepted an unreadable WAV");
    }
    catch (InvalidDataException) { }
    File.WriteAllBytes(middle, "truncated"u8.ToArray());
    var afterDamage = new MeetingMix(damagedFolder, start: 2, skipped: () => unreadable++);
    Check(unreadable == 2 && afterDamage.Read(sample, 0, 160) == 160 && sample.All(v => v == .1875f), "short WAV");
    Console.WriteLine("PASS damaged WAV isolation, 10 ms render blocks, strict export and resumed dual-track playback");
    var soloFolder = Directory.CreateDirectory(Path.Combine(root, "solo")).FullName;
    var duet = new AudioSession(soloFolder, _ => { });
    duet.Append("mic", Enumerable.Repeat((short)26000, 16000).ToArray(), 0);
    duet.Finish();
    var mono = new MeetingMix(soloFolder);
    Check(mono.Read(sample, 0, 160) == 160 && sample.All(v => v == 26000f / 32768), "single track level");
    duet.Append("system", Enumerable.Repeat((short)22000, 8000).ToArray(), 0);
    duet.Finish();
    var monitor = new MeetingMix(soloFolder, start: .47, duration: 1);
    foreach (var (solo, level) in new (string?, int)[] {
        (null, 24000), ("mic", 26000), ("system", 22000), ("system", 0), ("mic", 26000), (null, 13000)
    })
    {
        monitor.Solo = solo;
        Check(monitor.Read(sample, 0, 160) == 160 && sample.All(v => v == level / 32768f),
            "switch playback source across gap");
    }
    var exportMix = new MeetingMix(soloFolder);
    Check(exportMix.Read(sample, 0, 160) == 160 && sample.All(v => v == 24000f / 32768), "independent export mix");
    Console.WriteLine("PASS mixed and solo levels across a gap, unchanged timeline and single-track volume");

    var boundaryFolder = Directory.CreateDirectory(Path.Combine(root, "boundary")).FullName;
    var accepted = new List<(long At, short[] Pcm)>();
    var segments = new List<SpeechChunk>();
    var boundary = new AudioSession(boundaryFolder, segments.Add);
    var deviceFormat = NAudio.Wave.WaveFormat.CreateIeeeFloatWaveFormat(48000, 2);
    void Packet(string track, long end, float value)
    {
        var stereo = Enumerable.Repeat(value, 9600).ToArray();
        var bytes = System.Runtime.InteropServices.MemoryMarshal.AsBytes(stereo.AsSpan()).ToArray();
        boundary.Capture(track, deviceFormat, bytes, bytes.Length, end, (pcm, at) => accepted.Add((at, pcm)));
    }
    Packet("mic", 1600, .25f);
    Check(boundary.Level("mic", 1600) == 5 && boundary.Level("system", 1600) == null, "independent levels");
    boundary.ToggleMic(1600);
    Check(boundary.Level("mic", 1600) == null, "mute clears level");
    Packet("mic", 3200, -.5f);
    Packet("system", 3200, .25f);
    boundary.ToggleMic(4800);
    Packet("mic", 5600, -.5f);
    Packet("mic", 6400, .25f);
    boundary.TogglePause(6400);
    Check(boundary.Level("mic", 6400) == null && boundary.Level("system", 6400) == null, "pause clears both levels");
    Packet("system", 8000, -.5f);
    boundary.TogglePause(9600);
    Packet("system", 10400, -.5f);
    Packet("mic", 10400, -.5f);
    Packet("system", 11200, .25f);
    Check(boundary.Level("system", 11200) == 5 && boundary.Level("system", 15200) == 2 &&
        boundary.Level("system", 19200) == 0 && boundary.Level("system", 35200) == null, "meter decay and timeout");
    Console.WriteLine("PASS dual-track peak levels, silence, expiry and reset");
    boundary.Finish();
    Check(accepted.Count == 4 && segments.Count == 4, "exclude buffered mute and pause packets");
    foreach (var chunk in segments)
    {
        var pcm = chunk.Read();
        Check(pcm.Max() > 7000 && pcm.Min() > -1000 &&
            accepted.Any(a => a.At == chunk.Frame && a.Pcm.AsSpan().SequenceEqual(pcm)),
            "same accepted audio on disk and cloud pipe");
    }
    Check(accepted[2].At >= 4800 && accepted[3].At >= 6400 && accepted[3].At + accepted[3].Pcm.Length == 8000,
        "active windows and paused offsets");
    Console.WriteLine("PASS 48 kHz buffered packets excluded after resume and unmute on disk and cloud");
    var packetFolder = Directory.CreateDirectory(Path.Combine(root, "loopback")).FullName;
    var captured = new List<SpeechChunk>();
    var loopback = new AudioSession(packetFolder, captured.Add);
    var sent = new List<short>();
    var speech = Enumerable.Repeat(.25f, 9600).ToArray();
    var speechBytes = System.Runtime.InteropServices.MemoryMarshal.AsBytes(speech.AsSpan()).ToArray();
    var idleFolder = Directory.CreateDirectory(Path.Combine(root, "idle")).FullName;
    var idleChunks = new List<SpeechChunk>();
    var idle = new AudioSession(idleFolder, chunk => { if (chunk.Final) idleChunks.Add(chunk); });
    void IdlePacket(string track, long end) => idle.Capture(track, deviceFormat, speechBytes, speechBytes.Length, end, null);
    IdlePacket("system", 1600);
    for (int i = 1; i <= 60; i++)
    {
        long now = i * 1600;
        IdlePacket("mic", now);
        if (i == 31) IdlePacket("system", now);
        Check(!idle.FlushIdle("mic", now), "continuous track must stay open");
        Check(idle.FlushIdle("system", now) == (i is 16 or 46), "idle track closes exactly once per gap");
        if (i == 16)
        {
            var saved = idleChunks.Single();
            Check(saved.Track == "system" && saved.Frame + saved.Read().Length == 1600, "short clip saved without new input");
        }
    }
    Check(idle.FlushIdle("mic", 120000) && !idle.FlushIdle("mic", 140000), "final mic stream closes once");
    idle.Finish();
    var quietSystem = AudioPart.Scan(idleFolder).Where(p => p.Track == "system").OrderBy(p => p.Frame).ToArray();
    var continuous = idleChunks.Single(c => c.Track == "mic");
    // WDL holds 16 frames for filtering at the start of each independent capture.
    Check(quietSystem.Length == 2 && quietSystem[0].End == 1600 && quietSystem[1].Frame == 48016 &&
        quietSystem[1].End == 49600 && continuous.Frame == 16 && continuous.Frame + continuous.Read().Length == 96000,
        "idle stream leaves a gap and preserves the other track");
    Console.WriteLine("PASS idle input saves short audio without waiting for another WASAPI callback");
    long firstFrame = -1;
    for (int i = 0; i < 75; i++)
    {
        if (i is 10 or 25 or 49 or 60 or 70) continue;
        long end = (i + 1) * 1600 + (i == 32 ? 64 : 0);
        loopback.Capture("system", deviceFormat, speechBytes, speechBytes.Length, end, (pcm, at) =>
        {
            if (firstFrame < 0) firstFrame = at;
            Check(at == firstFrame + sent.Count, "Transcribe packet clock");
            sent.AddRange(pcm);
        });
    }
    loopback.Finish();
    var disk = captured.Where(c => c.Final).SelectMany(c => c.Read()).ToArray();
    Check(disk.SequenceEqual(sent) && disk.Length + firstFrame == 75 * 1600, "loopback WAV and cloud stay aligned");
    for (int i = 0; i < 75; i++)
    {
        bool missing = i is 10 or 25 or 49 or 60 or 70;
        Check(disk[i * 1600 + 800 - firstFrame] == (missing ? 0 : 8192), "loopback gap at " + i);
    }
    Console.WriteLine("PASS short loopback gaps, delayed callback and matching Transcribe PCM across WAV segments");
    var phraseFolder = Directory.CreateDirectory(Path.Combine(root, "phrases")).FullName;
    var phrases = new List<SpeechChunk>();
    var previews = new List<(string Track, long End)>();
    var phraseWriter = new AudioSession(phraseFolder, chunk =>
    {
        if (chunk.Final) phrases.Add(chunk);
        else previews.Add((chunk.Track, chunk.Frame + chunk.Samples.Length));
    });
    var utterance = new List<short>();
    for (int i = 0; i < 130; i++)
    {
        bool voiced = i is >= 50 and < 60 or >= 65 and < 75;
        var packet = Enumerable.Repeat((short)(voiced ? -251 : 250), 1600).ToArray();
        utterance.AddRange(packet);
        phraseWriter.Append("system", packet, i * 1600);
        phraseWriter.Append("mic", Enumerable.Repeat((short)1024, 1600).ToArray(), i * 1600);
    }
    phraseWriter.Finish();
    var draftMic = previews.Where(p => p.Track == "mic").Select(p => p.End);
    Check(draftMic.Take(4).SequenceEqual(new long[] { 6400, 11200, 16000, 20800 }) &&
        draftMic.First(frame => frame > 96000) == 102400 &&
        previews.Where(p => p.Track == "system").Select(p => p.End)
            .SequenceEqual(new long[] { 54, 57, 60, 68, 71, 74, 77 }.Select(t => t * 1600)),
        "partial cadence and silence");
    Console.WriteLine("PASS 400 ms first partial, 300 ms updates, bounded by speech on each track");
    var turns = phrases.Where(c => c.Track == "system").ToArray();
    Check(turns.Select(c => c.Frame).SequenceEqual(new long[] { 0, 80000, 129600 }) &&
        turns.SelectMany(c => c.Read()).SequenceEqual(utterance) &&
        phrases.Where(c => c.Track == "mic").Select(c => c.Frame).SequenceEqual(new long[] { 0, 96000, 192000 }),
        "pause-aware segment boundaries and exact PCM");
    Console.WriteLine("PASS quiet lead-in, 500 ms hesitation, 600 ms phrase boundary and independent tracks");
    var updates = new List<SpeechChunk>();
    var session = new AudioSession(folder, updates.Add);
    var system = Enumerable.Repeat((short)8192, 16000).ToArray();
    var mic = Enumerable.Repeat((short)4096, 16000).ToArray();
    for (int sec = 0; sec < 12; sec++)
    {
        if (sec is 2 or 6) session.ToggleMic(sec * 16000);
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
    var shortTail = Path.Combine(folder, "system-160000.wav");
    var fullTail = File.ReadAllBytes(Path.Combine(folder, "system-0.wav"));
    foreach (int removed in new[] { 1, 16000 })
    {
        File.WriteAllBytes(shortTail, fullTail[..^removed]);
        Check(library.Meetings().Single().Duration == 10, "ignore truncated tail in recovery");
        try
        {
            new MeetingMix(folder, start: 10).Read(sample, 0, sample.Length);
            throw new Exception("export accepted a truncated WAV");
        }
        catch (InvalidDataException) { }
    }
    File.Delete(shortTail);
    Console.WriteLine("PASS ignore incomplete PCM with an intact header in recovery and stop strict exports");
    Check(updates.Where(u => u.Final).All(u => u.Samples.Length == 0 && File.Exists(u.File)), "disk-only queued finals");
    var captions = new List<Cue>();
    string localError = "";
    var local = new LocalSpeech(Environment.ProcessPath!, "--fake-model",
        (c, final) => { if (final) captions.Add(c); }, e => localError = e);
    foreach (var chunk in updates) local.Submit(chunk);
    await local.Finish();
    Check(localError == "" && captions.Count == 6 && captions.All(c => c.Text == "ok") && captions.Max(c => c.End) == 10,
        "queued finals and offsets " + localError);
    Console.WriteLine("PASS disk-backed final captions across pause and mute boundaries");
    foreach (bool finishSystem in new[] { false, true })
    using (var started = new ManualResetEventSlim())
    using (var resume = new ManualResetEventSlim())
    {
        var displayed = new List<(Cue Cue, bool Final)>();
        var slow = new LocalSpeech(Environment.ProcessPath!, "--fake-model", (cue, final) =>
        {
            displayed.Add((cue, final));
            if (displayed.Count != 1) return;
            started.Set();
            Check(resume.Wait(TimeSpan.FromSeconds(3)), "resume preview");
        }, e => throw new Exception(e));
        slow.Submit(new("mic", "mic", 0, mic[..160]));
        Check(started.Wait(TimeSpan.FromSeconds(5)), "first preview");
        for (int tick = 2; tick <= 12; tick++)
            foreach (string track in new[] { "mic", "system" })
                slow.Submit(new(track, track, 0, mic[..(tick * 160)]));
        if (finishSystem) slow.Submit(new("system", "system", 0, [], Path.Combine(folder, "system-0.wav")));
        resume.Set();
        await slow.Finish();
        Check(displayed.Select(c => c.Cue.Track).SequenceEqual(new[] { "mic", "mic", "system" }) &&
            displayed[0].Cue.End == 0.01 && displayed[1].Cue.End == 0.12 && displayed[2].Final == finishSystem &&
            (finishSystem || displayed[2].Cue.End == 0.12), "newest pending previews and superseding final");
    }
    Console.WriteLine("PASS slow local worker skips superseded previews and keeps the other track current");
    var timed = new List<Cue>();
    var timerSpeech = new LocalSpeech(Environment.ProcessPath!, "--fake-model", (cue, _) => timed.Add(cue),
        e => throw new Exception(e), "timing");
    var quietMargin = Enumerable.Repeat((short)250, 3200).ToArray();
    timerSpeech.Submit(new("timed", "mic", 80000, [..quietMargin, ..Enumerable.Repeat((short)4096, 160), ..quietMargin]));
    await timerSpeech.Finish();
    Check(timed.Single() is { Id: "timed", Time: 5.1, End: 5.31, Text: "ok" }, "caption margins");
    Console.WriteLine("PASS local caption timing preserves 100 ms around the signal without changing the file ID");
    var truncated = Path.Combine(root, "short-pcm.wav");
    var intact = File.ReadAllBytes(Path.Combine(folder, "mic-0.wav"));
    File.WriteAllBytes(truncated, intact[..^1]);
    foreach (string mode in new[] { "missing", "truncated", "interrupt" })
    {
        var eventsForWorker = new List<(Cue Cue, bool Final)>();
        var errors = new List<string>();
        using var bothReady = new CountdownEvent(2);
        var worker = new LocalSpeech(Environment.ProcessPath!, "--fake-model", (cue, final) =>
        {
            eventsForWorker.Add((cue, final));
            if (!final) bothReady.Signal();
        }, errors.Add, mode);
        worker.Submit(new("mic-0.wav", "mic", 0, mic));
        worker.Submit(new("system-0.wav", "system", 0, system));
        Check(bothReady.Wait(TimeSpan.FromSeconds(5)), "show both drafts before interruption");
        if (mode != "interrupt")
            worker.Submit(new("mic-0.wav", "mic", 0, [], mode == "truncated" ? truncated : Path.Combine(root, "missing.wav")));
        worker.Submit(new("system-0.wav", "system", 0, [], Path.Combine(folder, "system-0.wav")));
        await worker.Finish();
        Check(eventsForWorker.Count == 4 && errors.Count == 1, "two previews and two completions");
        foreach (var pair in eventsForWorker.GroupBy(e => e.Cue.Id))
        {
            var final = pair.Single(e => e.Final);
            Check(pair.Single(e => !e.Final).Cue.Text == "ok" &&
                final.Cue.Text == (mode != "interrupt" && final.Cue.Track == "system" ? "ok" : ""),
                "retire interrupted previews and continue past missing WAV");
        }
    }
    Console.WriteLine("PASS isolated missing or truncated WAV and dual preview cleanup on worker exit");
    var gap = AudioPart.Missing(folder, [
        new("local", 0, 2, "mic", "校正", "corrected"),
        new("remote", 6.1, 6.8, "system", "部分"),
        new("note", 8, 8, null, "笔记")
    ]);
    Check(gap.Count == 4 && gap[0].Track == "system" && gap[0].Frame == 0 &&
          gap[1].Track == "mic" && gap[1].Frame == 96000 && gap[2].Frame == 112000, "track-specific gaps");
    Check(AudioPart.Missing(folder, captions).Count == 0, "complete captions");
    using var cancel = new CancellationTokenSource();
    var repaired = new List<Cue>();
    var repair = new LocalSpeech(Environment.ProcessPath!, "--fake-model",
        (cue, _) => { repaired.Add(cue); cancel.Cancel(); }, e => localError = e, cancellation: cancel.Token);
    foreach (var part in gap) repair.Submit(new(Path.GetFileName(part.File), part.Track, part.Frame, [], part.File));
    await repair.Finish();
    Check(localError == "" && repaired.Single().Id == "system-0.wav", "stop after first missing part");
    Console.WriteLine("PASS local repair preserves partial captions, ignores notes and stops between files");
    using (var abort = new CancellationTokenSource())
    {
        var started = Path.Combine(root, "repair-waiting");
        var blocked = new LocalSpeech(Environment.ProcessPath!, "--fake-model",
            (cue, _) => repaired.Add(cue), e => localError = e, "stall:" + started, abort.Token);
        var part = gap.First();
        blocked.Submit(new(Path.GetFileName(part.File), part.Track, part.Frame, [], part.File));
        var finished = blocked.Finish();
        for (int i = 0; i < 500 && !File.Exists(started); i++) await Task.Delay(10);
        Check(File.Exists(started), "repair worker did not receive PCM");
        var elapsed = System.Diagnostics.Stopwatch.StartNew();
        abort.Cancel();
        await finished;
        Console.WriteLine($"In-flight repair cancelled in {elapsed.ElapsedMilliseconds} ms");
        Check(elapsed.ElapsedMilliseconds < 2000 && localError == "" && repaired.Count == 1, "late repair reply after cancellation");
        Console.WriteLine("PASS local repair interruption during recognition without publishing the late reply");
    }
    var mix = new MeetingMix(folder);
    var data = new float[mix.Frames];
    Check(mix.Read(data, 0, data.Length) == 160000, "mixed length");
    Check(data[0] == 0.1875f && data[35000] == 0.125f && data[^1] == 0.1875f, "mic gap");
    var seek = new MeetingMix(folder, 5.5);
    Check(seek.Read(data, 0, 24000) == 24000 && data[7999] == 0.125f && data[8000] == 0.1875f, "seek");
    var quiet = new MeetingMix(folder, 9.5, 12);
    var tail = Enumerable.Repeat(1f, 50000).ToArray();
    Check(quiet.Frames == 12 * 16000 && quiet.Read(tail, 0, tail.Length) == 40000 &&
        tail[7999] == 0.1875f && tail.AsSpan(8000, 32000).IndexOfAnyExcept(0f) == -1 &&
        tail[40000] == 1 && quiet.Read(tail, 0, tail.Length) == 0, "silence until stop time");
    Check(new MeetingMix(folder, duration: 1).Frames == mix.Frames, "recording length cannot truncate samples");
    Console.WriteLine("PASS silent tail, exact end position and seek across the last audio packet");
    library.Save(meeting with { Finished = true, Duration = 10 });
    library.Save(meeting.Id, new Cue("a", 0, 2, "mic", "draft"));
    library.Save(meeting.Id, new Cue("a", 0, 2, "mic", "讨论 SQLite"));
    library.Save(meeting.Id, new Cue("b", 5, 5, null, "重点"));
    Check(library.Transcript(meeting.Id).Count == 2, "upsert");
    Check(library.Meetings("draft").Count == 0 && library.Meetings("sqlite").Count == 1 &&
          library.Meetings("讨论").Count == 1, "search");
    Console.WriteLine("PASS dual tracks, pause, mute, recovery, mixed seek and SQLite transcript");
    var other = Meeting.New(DateTimeOffset.Now) with { Finished = true, Project = "Alpha" };
    library.Save(other);
    library.Save(other.Id, new Cue("a", 2, 3, "system", "使用 SQLite 数据库 100% \"Swift\""));
    using var read = new Library(root, readOnly: true);
    Check(read.Meetings("100%").Count == 1 && read.Meetings("\"Swift\"").Count == 1, "FTS literal");
    var sections = read.Sections();
    var results = read.Meetings("SQLite");
    Check(sections.Count == 4 && results.All(sections[0].Includes), "all meetings");
    Check(results.Single(sections.Single(s => s.Notes).Includes).Id == meeting.Id &&
        results.Single(s => s.HasNotes).ListDetails.Contains("笔记"), "note index");
    Check(results.Single(sections.Single(s => s.Project == "Alpha").Includes).Id == other.Id &&
        results.Single(sections.Single(s => s.Project == "").Includes).Id == meeting.Id, "project scopes");
    Check(read.Meetings("Alpha").All(s => !s.HasNotes), "title and project hits without notes");
    var lookup = new TranscriptRows(read.Transcript(meeting.Id));
    Check(lookup.Matches("  SQLitE ").Single().Id == "a" && lookup.Matches("重点").Single().Id == "b" &&
        lookup.Matches("   ").Count == 0, "caption and note matches");
    lookup.Upsert(new("remote", 6, 8, "system", "讨论", "NEXT", "3", "Taylor"));
    Check(lookup.Matches("讨论").Select(c => c.Id).SequenceEqual(["a", "remote"]) &&
        lookup.Matches("next").Single().Id == "remote" && lookup.Matches("Taylor").Count == 1 &&
        lookup.Matches("3").Single().Id == "remote", "ordered bilingual and speaker matches");
    Console.WriteLine("PASS library project and notes sections, ordered transcript matches and speaker fields");
    var found = read.FindEvidence(["SQLite", "Alpha"], read.Meetings());
    Check(found.Count == 2 && found[0].Record.Id == other.Id, "recall ranking with duplicate cue IDs");
    using (var recallDb = new Library(Path.Combine(root, "recall")))
    {
        var early = Meeting.New(DateTimeOffset.UtcNow.AddDays(-1)) with
        {
            CalendarLink = new CalendarLink("calendar", "讨论", 1, 2, ["Taylor"])
        };
        var late = Meeting.New(DateTimeOffset.UtcNow);
        recallDb.Save(early);
        recallDb.Save(late);
        recallDb.Save(early.Id, new Cue("one", 0, 1, "mic", "SQLite"));
        for (int i = 0; i < 30; i++)
            recallDb.Save(late.Id, new Cue($"many-{i}", i, i + 1, "mic", "SQLite"));
        var spread = recallDb.FindEvidence(["SQLite"], [early, late]);
        Check(spread.Count == 20 && spread[0].Record.Id == late.Id && spread[1].Record.Id == early.Id &&
            spread[2].Cue.Id == "many-1", "equal score distribution");
        Check(recallDb.FindEvidence(["SQLite", "Taylor"], [early, late])[0].Record.Id == early.Id,
            "calendar weight");
        recallDb.Save(late.Id, new Cue("many-29", 29, 30, "mic", "SQLite", "预算"));
        var combinedHits = recallDb.FindEvidence(["SQLite", "预算"], [early, late]);
        Check(combinedHits.Count == 20 && combinedHits[0].Cue is { Id: "many-29", Translation: "预算" },
            "rank before limiting late evidence");
        Console.WriteLine("PASS balanced cross-meeting recall under 30 repeated matches and attendee relevance");
    }
    var entry = SavedAnswer.New("查询", "来源 [1][2]", found);
    library.Save(entry);
    var restored = read.Resolve(read.Answers().Single());
    Check(restored[0].Record.Id == other.Id && restored[1].Cue.Text == "讨论 SQLite", "ordered references");
    library.RemoveAnswer(entry.Id);
    Check(read.Answers().Count == 0 && read.Meetings("SQLite").Count == 2, "forget answer without deleting meeting");
    Console.WriteLine("PASS trigram search, cross-meeting ranking and saved references");
    var ended = meeting with { Finished = true, Duration = 10, EndedAt = meeting.Created + 60 };
    var item = new CalendarLink("one", "合成日程", ended.Created + 30, ended.Created + 70, ["周明"]);
    var before = item with { Id = "before", Start = ended.Created - 30, End = ended.Created };
    var after = item with { Id = "after", Start = ended.Created + 60 };
    var matches = CalendarLink.Overlaps(ended, [before, item, after]);
    var linked = ended.LinkUnique(matches);
    Check(linked.Title == item.Title && linked.Link(null).Title == ended.DefaultTitle, "calendar overlap including pause");
    Check(ended.LinkUnique([item, before]).CalendarLink == null, "ambiguous events");
    var edited = (linked with { Title = "自定", Project = "自定项目" }).WithMinutes(other with { Summary = "回答" });
    Check(edited.Title == "自定" && edited.Project == "自定项目" && edited.Summary == "回答", "preserve edits");
    library.Save(edited);
    Check(read.Meetings("周明").Single().Id == meeting.Id && read.Get(meeting.Id)?.CalendarLink?.Title == "合成日程",
        "attendee lookup");
    Console.WriteLine("PASS calendar overlap, pause, ambiguity, custom titles and attendees");
    var empty = Meeting.New(DateTimeOffset.Now);
    library.Save(empty);
    Directory.Delete(library.Folder(empty.Id));
    Check(read.Meetings().Count == 3 && read.Get(empty.Id) != null &&
          new MeetingMix(library.Folder(empty.Id), duration: 60).Frames == 0, "missing media folder leaves catalog readable");
    var date = meeting.LocalDate.Date;
    var all = read.DailySources(date);
    Check(all.Count == 2 && read.DailySources(date, meeting.Id).Count == 1, "exclude active and empty meetings");
    List<string> requests = [];
    var report = await read.MakeReport(date, all, prompt =>
    {
        requests.Add(prompt);
        return Task.FromResult("工作总结");
    });
    Check(requests.Count == 2 && requests.Any(s => s.Contains("回答") && !s.Contains("讨论 SQLite")) &&
        requests.Any(s => s.Contains("使用 SQLite")), "group by project, prefer summary");
    library.Save(report);
    Check(read.Report(date)?.Markdown == report.Markdown && report.Projects.Length == 2, "report readback");
    Console.WriteLine("PASS daily sources, grouping, local day, Markdown and saved report");
    var speakerStream = Guid.NewGuid();
    var first = new Cue($"{speakerStream}-0", 0, 1, "system", "草稿", Speaker: "1");
    library.Save(other.Id, first with { Translation = "Draft" });
    library.Save(other.Id, first with { Id = $"{speakerStream}-1", Time = 1, End = 2 });
    library.Save(other.Id, first with { Id = $"{speakerStream}-2", Speaker = "2" });
    library.Save(other.Id, first with { Id = $"{Guid.NewGuid()}-0" });
    var corrected = await library.CorrectAsync(other.Id, first, first with { SpeakerName = "Morgan" }, true);
    Check(corrected.Count == 2 && read.Transcript(other.Id).Count(c => c.SpeakerName == "Morgan") == 2 &&
          read.GetCue(other.Id, first.Id)?.Translation == "Draft", "speaker session and pending translation");
    await library.CorrectAsync(other.Id, corrected[0], corrected[0] with { Text = "已校对", Translation = "Reviewed" }, false);
    Check(read.Meetings("Morgan").Single().Id == other.Id && read.Meetings("Reviewed").Single().Id == other.Id &&
          read.Meetings("Draft").Count == 0, "corrected search index");
    Console.WriteLine("PASS scoped speaker edits, asynchronous translation and reindexing");
    var preservedReport = new DailyReport(DailyReport.Key(date.AddDays(-1)), report.Created,
        [new ProjectDay("other", [meeting.Id], "另一场")]);
    library.Save(preservedReport);
    library.Save(entry);
    var separate = SavedAnswer.New("保留", "回答", found.Where(e => e.Record.Id == meeting.Id));
    library.Save(separate);
    try
    {
        library.Discard(other.Id, _ => throw new IOException("mock recycle failure"));
        throw new Exception("expected recycle failure");
    }
    catch (IOException) { }
    Check(read.Report(date) != null && read.Answers().Count == 2 && read.Meetings("Reviewed").Count == 1,
        "failed recycle rolls back deletion");
    var trash = Path.Combine(root, "mock-trash");
    library.Discard(other.Id, source => Directory.Move(source, trash));
    Check(Directory.Exists(trash) && read.Get(other.Id) == null && read.Transcript(other.Id).Count == 0 &&
          read.Meetings("Reviewed").Count == 0 && read.Meetings("SQLite").Single().Id == meeting.Id,
        "discard removes transcript and FTS");
    Check(read.Answers().Single().Id == separate.Id && read.Report(date) == null &&
          read.Report(date.AddDays(-1))?.Markdown == preservedReport.Markdown, "only dependent reports and answers removed");
    Console.WriteLine("PASS recycle rollback and scoped removal of transcripts, search hits, reports and answers");

    var oldest = meeting with { Id = Guid.NewGuid().ToString(), Created = meeting.Created - 3600, Finished = true };
    library.Save(oldest);
    library.Save(oldest.Id, new Cue("note", 0, 0, null, "保留笔记"));
    var oldFolder = library.Folder(oldest.Id);
    File.WriteAllBytes(Path.Combine(oldFolder, "mic-0.wav"), new byte[100]);
    File.WriteAllBytes(Path.Combine(oldFolder, "screen-2000.mp4"), new byte[200]);
    File.WriteAllBytes(Path.Combine(oldFolder, "pending-5000.mp4"), new byte[300]);
    File.WriteAllText(Path.Combine(oldFolder, "mic-note.wav"), "untouched");
    library.Save(empty);
    File.WriteAllBytes(Path.Combine(library.Folder(empty.Id), "system-0.wav"), new byte[400]);
    var batches = MediaBatch.Scan(root);
    Check(batches.Count == 2 && batches[0].Id == oldest.Id && batches[0].Bytes == 300, "oldest completed media first");
    long total = batches.Sum(m => m.Bytes);
    Check(!MediaBatch.Excess(batches, 0).Any() && !MediaBatch.Excess(batches, total).Any(), "keep by default");
    var remove = MediaBatch.Excess(batches, total - 1).Single();
    remove.RemoveFiles();
    library.Save(oldest with { MediaRemovedAt = CalendarLink.Timestamp(DateTimeOffset.UtcNow) });
    Check(Directory.GetFiles(oldFolder).Length == 2 && read.Get(oldest.Id)?.MediaRemovedAt != null &&
          read.Meetings("保留笔记").Single().Id == oldest.Id && MediaBatch.Scan(root).Single().Id == meeting.Id,
          "keep notes and unrelated files");
    Console.WriteLine("PASS optional media limit, oldest first, skip interrupted sessions and retain notes");
    var archive = Meeting.New(DateTimeOffset.Now) with { Finished = true };
    library.Save(archive);
    for (int i = 0; i < 2000; i++)
        library.Save(archive.Id, new Cue("cue-" + i, i, i + 0.5, "mic", "原文"));
    using (var readStop = new CancellationTokenSource())
    {
        var stale = library.TranscriptAsync(archive.Id, readStop.Token);
        readStop.Cancel();
        try { await stale; }
        catch (OperationCanceledException) { }
        Check((await library.TranscriptAsync(oldest.Id)).Single().Text == "保留笔记", "switch to shorter transcript");
        try
        {
            await library.TranscriptAsync(archive.Id, readStop.Token);
            throw new Exception("expected cancelled read");
        }
        catch (OperationCanceledException) { }
    }
    var pendingRows = library.TranscriptAsync(archive.Id);
    var translation = new Cue("cue-1000", 1000, 1000.5, "mic", "原文", "translated");
    var last = new Cue("late", 2001, 2002, "system", "定稿");
    library.Save(archive.Id, translation);
    library.Save(archive.Id, last);
    var combined = new TranscriptRows(await pendingRows);
    combined.Upsert(translation);
    combined.Upsert(last);
    Check(combined.Count == 2001 && combined[1000] == translation && combined[^1] == last,
        "ordered snapshot with arrivals");
    Console.WriteLine("PASS cancellable SQLite transcript, concurrent final and translation");
    Cue[] rows = [
        new("b", 5, 5, null, "重点"),
        new("c", 3601.456, 3601.9996, "system", "讨论 Swift", Translation: "Discuss Swift", SpeakerName: "Taylor")
    ];
    var markdown = Path.Combine(root, "meeting.md");
    Export.Save(meeting, rows, folder, markdown);
    Check(File.ReadAllText(markdown).Contains("[00:00:05] **笔记** 重点"), "Markdown note");
    Check(Export.Subtitles(rows, false) == "1\n01:00:01,456 --> 01:00:02,000\nTaylor · 讨论 Swift\nDiscuss Swift\n", "SRT");
    Check(Export.Subtitles(rows, true).StartsWith("WEBVTT\n\n1\n01:00:01.456"), "VTT");
    var mp3 = Path.Combine(root, "mix.mp3");
    File.WriteAllText(mp3, "previous");
    try { Export.Save(meeting, rows, root, mp3); throw new Exception("expected empty audio"); }
    catch (InvalidOperationException) { Check(File.ReadAllText(mp3) == "previous", "failed export preserves original"); }
    Console.WriteLine("PASS Markdown, bilingual SRT/VTT and export replacement");
    using var stopMix = new CancellationTokenSource();
    var cancellingMix = new MeetingMix(folder) { Cancellation = stopMix.Token };
    stopMix.Cancel();
    Check(cancellingMix.Read(sample, 0, 160) == 160, "first block for encoder finalization");
    Check(cancellingMix.Read(sample, 0, 160) == 0, "stop encoder at next block");
    try { Export.Save(meeting, rows, folder, mp3, stopMix.Token); throw new Exception("cancel ignored"); }
    catch (OperationCanceledException) { Check(File.ReadAllText(mp3) == "previous", "cancel before encoding"); }
    Console.WriteLine("PASS cancellation stops the audio stream and preserves the prior export");
    if (OperatingSystem.IsWindows())
    {
        foreach (var file in new[] { mp3, Path.Combine(root, "mix.m4a") })
        {
            var scratch = Directory.CreateDirectory(Path.Combine(root, "cancel-audio")).FullName;
            var prior = Path.Combine(scratch, Path.GetFileName(file));
            File.WriteAllText(prior, "previous");
            using var stopAudio = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            var encoding = Task.Run(() => Export.Save(meeting with { Duration = 600 }, rows, folder, prior, stopAudio.Token));
            while (!encoding.IsCompleted && Directory.GetFiles(scratch).Length == 1) await Task.Delay(5);
            stopAudio.Cancel();
            try { await encoding; throw new Exception("audio export not cancelled"); }
            catch (OperationCanceledException) { }
            Check(File.ReadAllText(prior) == "previous" && Directory.GetFiles(scratch).Length == 1,
                "cancelled audio export left a partial file");
            File.Delete(prior);
            Export.Save(meeting with { Duration = 12 }, rows, folder, file);
            using var reader = new NAudio.Wave.MediaFoundationReader(file);
            Check(Math.Abs(reader.TotalTime.TotalSeconds - 12) < 0.2, $"audio export {reader.TotalTime}");
        }
        Console.WriteLine("PASS Windows Media Foundation MP3 and M4A cancellation and re-export");
    }
}
finally { Directory.Delete(root, true); }

var timeline = new TranscriptRows(Enumerable.Range(0, 10000).Select(i => new Cue($"mic-{i}", i, i + .5, "mic", "原文")));
var overlap = new Cue("remote", 5000, 5000.9, "system", "发言");
Check(timeline.Upsert(overlap) && timeline.Upsert(new("note", 5000, 5000, null, "重点")), "simultaneous insert");
Check(!timeline.Upsert(overlap with { Translation = "speech" }) && timeline.Count == 10002 &&
      timeline[5001].Translation == "speech" && timeline[5002].Track == null, "stable translation order");
Check(timeline.Playing(5000.6)?.Id == "remote" && timeline.Playing(5000.9) == null &&
      timeline.Playing(-1) == null && timeline.Playing(9999)?.Id == "mic-9999", "overlap, silence and boundaries");
Check(timeline.Upsert(new("delayed", 4999.9, 5001, "system", "补全")) &&
      timeline.Playing(5000.95)?.Id == "delayed", "earlier overlapping caption");
Console.WriteLine("PASS 10,000 ordered cues, overlapping tracks, notes and delayed translations");

var liveRows = new TranscriptRows(timeline);
var rowPreview = new LiveCaptions();
var micPreview = new Cue("draft-mic", 10001, 10002, "mic", "待定");
var remotePreview = new Cue("draft-system", 10000, 10003, "system", "远端");
rowPreview.Update(micPreview, false);
rowPreview.Update(remotePreview, false);
Check(liveRows.ShowPreviews(rowPreview.Previews) && liveRows[^2] == remotePreview && liveRows[^1] == micPreview &&
    !liveRows.ShowPreviews(rowPreview.Previews), "show both live tracks in time order without duplicate updates");
var rowEvents = new List<NotifyCollectionChangedAction>();
liveRows.CollectionChanged += (_, change) => rowEvents.Add(change.Action);
for (int tick = 0; tick < 100; tick++)
{
    rowPreview.Update(micPreview with { Text = $"待定 {tick}" }, false);
    liveRows.ShowPreviews(rowPreview.Previews);
}
Check(rowEvents.Count == 100 && rowEvents.All(e => e == NotifyCollectionChangedAction.Replace)
    && liveRows[^1].Text == "待定 99" && liveRows.Matches("待定").Count == 0 && liveRows.Playing(10001) == null,
    "replace only the changing preview and exclude it from search and playback");
var shifted = remotePreview with { Time = 10001.5 };
rowPreview.Update(shifted, false);
liveRows.ShowPreviews(rowPreview.Previews);
Check(liveRows.Count == timeline.Count + 2 && liveRows[^1] == shifted, "revised preview start reorders the row");
var settled = micPreview with { Text = "定稿" };
rowEvents.Clear();
liveRows.Upsert(settled);
rowPreview.Update(settled, true);
liveRows.ShowPreviews(rowPreview.Previews);
Check(rowEvents.Single() == NotifyCollectionChangedAction.Replace &&
    liveRows.Matches("定稿").Single() == settled && liveRows.Playing(10001) == settled,
    "final replaces live row in place and becomes searchable");
rowPreview.Update(shifted with { Text = "" }, true);
liveRows.ShowPreviews(rowPreview.Previews);
Check(liveRows.Count == timeline.Count + 1 && liveRows[^1] == settled, "clear only the interrupted track");
liveRows.ShowPreviews([shifted]);
liveRows.Upsert(remotePreview);
liveRows.ShowPreviews([]);
Check(liveRows.Count == timeline.Count + 2 && liveRows[^2] == remotePreview && liveRows[^1] == settled,
    "final with adjusted start replaces a draft without leaving stale text");
Console.WriteLine("PASS in-place live transcript, corrected timestamps and interrupted speech across 10,000 rows");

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
foreach (int channels in new[] { 2, 6, 8 })
{
    var format = new NAudio.Wave.WaveFormatExtensible(48000, 32, channels);
    for (int solo = 0; solo < channels; solo++)
    {
        var input = new float[4800 * channels];
        for (int i = 0; i < 4800; i++) input[i * channels + solo] = 0.5f;
        var bytes = System.Runtime.InteropServices.MemoryMarshal.AsBytes(input.AsSpan()).ToArray();
        var pcm = new Resampler(format).Convert(bytes, bytes.Length);
        Check(pcm.Length == 1584 && Math.Abs(pcm[800] - 16384 / channels) < 8,
            $"downmix of channel {solo + 1}/{channels} produced {pcm[800]}");
    }
}
Console.WriteLine("PASS every stereo, 5.1 and 7.1 input channel contributes to the mono recording");
if (args.Length == 3)
{
    List<Cue> transcript = [];
    string error = "";
    var worker = new LocalSpeech(args[0], args[1], (cue, final) => { if (final) transcript.Add(cue); }, e => error = e);
    worker.Submit(new("mic-0.wav", "mic", 0, [], args[2]));
    await worker.Finish();
    Check(error == "" && transcript.Count == 1 && transcript[0].Text.Contains("meeting", StringComparison.OrdinalIgnoreCase),
        "Whisper " + error);
    Console.WriteLine("PASS C# client and native speech worker");
}

var localized = new LiveCaptions();
var sampleCue = new Cue("translation", 0, 1, "system", "原文", "Original", "2");
localized.Update(sampleCue, true);
localized.Fail("mic", "detail");
Ui.SetLanguage("en");
Check(sampleCue.Label == "Speaker 2" && LibrarySection.All.Title == "All Meetings" &&
    localized.Warning == "Microphone captions unavailable" &&
    localized.Text("双语") == "Speaker 2　原文\nOriginal" && localized.Text("译文") == "Speaker 2　Original",
    "English labels preserve the caption mode and both languages");
Ui.SetLanguage("zh-Hans");
Check(sampleCue.Label == "发言人 2" && LibrarySection.All.Title == "全部会议" && localized.Warning == "麦克风字幕异常" &&
    localized.Text("原文") == "发言人 2　原文" && (sampleCue with { SpeakerName = "Taylor" }).Label == "Taylor",
    "Chinese labels preserve the transcript and custom speaker names");
Console.WriteLine("PASS Windows interface language and bilingual captions");

var sentences = new LiveCaptions();
var sentence = new Cue("first", 1, 3, "system", "第一句");
var nextSentence = new Cue("next", 3, 4, "system", "下");
sentences.Update(sentence, true);
sentences.Update(nextSentence, false);
sentences.Update(nextSentence with { End = 5, Text = "下一句" }, false);
Check(sentences.Translate(sentence with { Translation = "First" }) &&
    sentences.Text("双语") == "系统　第一句\nFirst\n系统　下一句", "translation during same-track speech");
sentences.Update(nextSentence with { End = 6, Text = "第二句" }, true);
sentences.Update(new("note", 7, 7, null, "笔记"), true);
Check(sentences.Text("译文") == "系统　First\n系统　第二句", "final replaces preview and ignores notes");
var longSentence = new Cue("overlap", 0, 8, "mic", "长句");
sentences.Update(longSentence, false);
sentences.Update(nextSentence with { Text = "" }, true);
Check(sentences.Text("原文") == "系统　第二句\n我　长句", "overlap ordered by speech end");
sentences.Update(longSentence with { Text = "" }, true);
Check(sentences.Text("译文") == "系统　First\n系统　第二句", "interrupted preview restores previous sentences");
sentences.Update(longSentence, true);
Check(!sentences.Translate(sentence with { Translation = "Late" }) &&
    sentences.Text("译文") == "系统　第二句\n我　长句", "stale translation cannot replace newer speech");
Console.WriteLine("PASS continuous speech, late translations and interrupted overlapping previews");

var liveCaptions = new LiveCaptions();
var oldCaption = new Cue("a", 1, 2, "system", "原文");
liveCaptions.Update(oldCaption, true);
liveCaptions.Fail("system", "synthetic private detail");
liveCaptions.Update(new("b", 2, 3, "mic", "我说的话"), true);
Check(liveCaptions.Warning == "系统字幕异常" && liveCaptions.Details.Contains("private") &&
    !liveCaptions.Text("双语").Contains("private") && liveCaptions.Text("双语").Contains("我说的话"), "overlay details");
Check(liveCaptions.Translate(oldCaption with { Translation = "译文" }) && liveCaptions.Warning != "" &&
    liveCaptions.Text("译文").Contains("译文"), "a delayed translation cannot clear a speech error");

liveCaptions.Update(new("c", 3, 4, "system", "恢复"), true);
Check(liveCaptions.Warning == "" && !liveCaptions.Translate(oldCaption), "track recovery and stale translation");
liveCaptions.Fail("system", "backlog", 96000);
liveCaptions.Update(new("d", 4, 5, "system", "迟到的定稿"), true, 48000);
Check(liveCaptions.Warning == "系统字幕异常" && liveCaptions.Details == "backlog", "late final cleared outage");
Check(liveCaptions.CanReconnect && liveCaptions.BeginReconnect().SequenceEqual(["system"]) &&
    !liveCaptions.CanReconnect && liveCaptions.Warning == "字幕重连中" && liveCaptions.Details == "", "manual reconnect");
liveCaptions.Fail("system", "old pipe", 96000);
Check(liveCaptions.Warning == "字幕重连中" && liveCaptions.Text("双语").Contains("我说的话"), "other track preserved");
liveCaptions.Fail("system", "retry failed", 100000);
Check(liveCaptions.CanReconnect && liveCaptions.Details == "retry failed", "retry enabled after new failure");
liveCaptions.BeginReconnect();
liveCaptions.Update(new("e", 7, 8, "system", "恢复后"), true, 112000);
liveCaptions.Fail("system", "late failure", 48000);
Check(liveCaptions.Warning == "" && liveCaptions.Text("原文").Contains("恢复后"), "late outage after resume");
Console.WriteLine("PASS per-track caption outage, continued speech, private error details and recovery");
Console.WriteLine("PASS old cloud finals and failures cannot change the new stream status");
liveCaptions.Fail("local", "local failure");
Check(!liveCaptions.CanReconnect && liveCaptions.BeginReconnect().Length == 0, "local mode cannot open a cloud pipe");

var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
var translated = new System.Collections.Concurrent.ConcurrentQueue<Cue>();
var translations = new CaptionTranslations(async (cue, _, _) =>
{
    translated.Enqueue(cue);
    await gate.Task;
});
foreach (var i in Enumerable.Range(0, 20))
{
    translations.Submit(new($"mic-{i}", i, i + 1, "mic", "原文"));
    translations.Submit(new($"system-{i}", i, i + 1, "system", "原文"));
}
translations.Submit(new("note", 0, 0, null, "笔记"));
Check(translated.Count == 2, "bounded translations");
gate.SetResult();
await translations.Finish();
Check(translated.Count == 40 && translated.GroupBy(c => c.Track).All(g =>
    g.Select(c => (int)c.Time).SequenceEqual(Enumerable.Range(0, 20))), "ordered translations");
var stopped = new CaptionTranslations((c, _, token) =>
{
    translated.Enqueue(c);
    return Task.Delay(Timeout.Infinite, token);
});
stopped.Submit(new("first", 0, 1, "mic", "请求"));
stopped.Submit(new("second", 1, 2, "mic", "排队"));
stopped.Cancel();
await stopped.Finish().WaitAsync(TimeSpan.FromSeconds(2));
Check(translated.Count == 41 && translated.Last().Id == "first", "cancel pending translations");
Console.WriteLine("PASS ordered and cancellable dual-track translation queue");

var cloud = new Cloud(Environment.ProcessPath!, new CloudSettings { Profile = "test profile", Model = "test-model" });
Check(!cloud.Settings.UseOpenAI && cloud.Settings.ProviderName == "Amazon Bedrock", "AWS remains default");
foreach (var (profile, modelError, speechError) in new[] {
    ("5", "AWS 拒绝访问", "AWS 拒绝访问"),
    ("6", "Bedrock 用量", "Transcribe 并发"),
    ("7", "Bedrock 请求超时", "Transcribe 连接超时"),
    ("8", "AWS 配置", "AWS 配置")
})
{
    var rejected = new Cloud(Environment.ProcessPath!, cloud.Settings with { Profile = profile });
    try { await rejected.Converse(profile == "8" ? new string('云', 400000) : "会议内容"); throw new Exception("ignored AWS error"); }
    catch (InvalidOperationException ex) { Check(ex.Message.Contains(modelError), "AWS text errors"); }
    var reported = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
    var track = new StreamingTrack(rejected, "system", (_, _, _) => throw new Exception("unexpected cue"),
        (message, _) => reported.SetResult(message));
    track.Append(new short[800], 0);
    // No more audio or stop command should be required to observe a rejected connection.
    Check((await reported.Task.WaitAsync(TimeSpan.FromSeconds(5))).Contains(speechError), "AWS speech errors");
    await track.Finish();
}
Console.WriteLine("PASS AWS authentication, service limits and timeouts on speech and text pipes");
var recover = new Cloud(Environment.ProcessPath!, cloud.Settings with { Profile = "recover" });
var failure = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
var resumedCaptions = new List<Cue>();
var reconnectStream = new StreamingTrack(recover, "system", (cue, final, start) =>
{
    Check(final && start == 1600, "unexpected stream offset");
    resumedCaptions.Add(cue);
}, (message, _) => failure.SetResult(message));
reconnectStream.Append(Enumerable.Repeat((short)1024, 800).ToArray(), 0);
Check((await failure.Task.WaitAsync(TimeSpan.FromSeconds(5))).Contains("超时"), "first stream failed");
reconnectStream.Append(new short[800], 800);
reconnectStream.Close();
reconnectStream.Append(Enumerable.Repeat((short)4096, 800).ToArray(), 1600);
await reconnectStream.Finish().WaitAsync(TimeSpan.FromSeconds(5));
Check(resumedCaptions.Single() is { Text: "已恢复", Time: .1, Track: "system" }, "reconnected Transcribe");
Console.WriteLine("PASS manual Transcribe reconnect at new PCM offset without replay");

var assemblyOptions = cloud.Settings with { Transcribe = true, UseAssemblyAI = true, Language = "zh-CN" };
var assembly = new Cloud(Environment.ProcessPath!, assemblyOptions, () => throw new Exception("wrong key"),
    () => "synthetic-assembly");
var assemblyRows = new List<(Cue Cue, bool Final)>();
var assemblyTrack = new StreamingTrack(assembly, "system", (cue, final, start) =>
{
    Check(start == 68000, "AssemblyAI stream start");
    assemblyRows.Add((cue, final));
}, (message, _) => throw new Exception(message));
assemblyTrack.Append(Enumerable.Repeat((short)4096, 800).ToArray(), 68000);
await assemblyTrack.Finish();
Check(assemblyRows.Count == 2 && !assemblyRows[0].Final && assemblyRows[1].Final &&
    assemblyRows[0].Cue.Id == assemblyRows[1].Cue.Id && assemblyRows[1].Cue is { Time: 4.25, Speaker: "A", Text: "定稿" },
    "AssemblyAI speaker, offset and preview");
foreach (var (service, expected) in new[] { (assembly, "AssemblyAI 拒绝访问"),
    (new Cloud(Environment.ProcessPath!, assemblyOptions), "保存 AssemblyAI") })
{
    var messages = new List<string>();
    var track = new StreamingTrack(service, "mic", (_, _, _) => throw new Exception("unexpected caption"),
        (message, _) => messages.Add(message));
    track.Append(Enumerable.Repeat((short)4096, 800).ToArray(), 0);
    await track.Finish();
    Check(messages.Single().Contains(expected), "AssemblyAI authentication");
}
int keyReads = 0;
var updatedKey = new Cloud(Environment.ProcessPath!, assemblyOptions, null,
    () => ++keyReads == 1 ? "" : "synthetic-assembly");
var keyError = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
var afterKeyUpdate = new List<Cue>();
var assemblyRetry = new StreamingTrack(updatedKey, "system", (cue, final, _) =>
{
    if (final) afterKeyUpdate.Add(cue);
}, (message, _) => keyError.SetResult(message));
assemblyRetry.Append(new short[800], 0);
Check((await keyError.Task.WaitAsync(TimeSpan.FromSeconds(5))).Contains("保存 AssemblyAI"), "initial missing key");
assemblyRetry.Close();
assemblyRetry.Append(Enumerable.Repeat((short)4096, 800).ToArray(), 800);
await assemblyRetry.Finish().WaitAsync(TimeSpan.FromSeconds(5));
Check(keyReads == 2 && afterKeyUpdate.Single().Time == .05, "new speech session reads corrected key");
Console.WriteLine("PASS manual AssemblyAI reconnect after updating the key");
Console.WriteLine("PASS AssemblyAI dual-track arguments, key isolation, PCM alignment, captions and authorization errors");
var alternate = cloud.Settings with { UseOpenAI = true, OpenAIModel = "mock-openai" };
var openAI = new Cloud(Environment.ProcessPath!, alternate, () => "synthetic-token");
Check(await openAI.Converse("项目 A\n会议原文") == "模拟回复", "OpenAI text reply");
foreach (var (service, text, expected) in new[] {
    (new Cloud(Environment.ProcessPath!, alternate), "missing", "保存"),
    (openAI, "auth", "拒绝访问"),
    (openAI, "quota", "限制"),
    (openAI, "timeout", "OpenAI 请求超时")
})
{
    try { await service.Converse(text); throw new Exception("unexpected cloud reply"); }
    catch (InvalidOperationException ex) { Check(ex.Message.Contains(expected), "OpenAI errors"); }
}
Console.WriteLine("PASS opt-in OpenAI model, pipe-only token, missing key, authorization and quota errors");
var markerPath = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
using (var stop = new CancellationTokenSource())
{
    try
    {
        var request = cloud.Converse("slow:" + markerPath, stop.Token);
        for (int i = 0; i < 400 && !File.Exists(markerPath); i++) await Task.Delay(10);
        Check(File.Exists(markerPath), "mock worker started");
        stop.Cancel();
        await request.WaitAsync(TimeSpan.FromSeconds(2));
        throw new Exception("unexpected delayed reply");
    }
    catch (OperationCanceledException) when (stop.IsCancellationRequested) { }
    finally { File.Delete(markerPath); }
}
Console.WriteLine("PASS cancelling an in-flight Bedrock request stops the helper");
var events = new System.Collections.Concurrent.ConcurrentQueue<(Cue Cue, bool Final)>();
var failures = new System.Collections.Concurrent.ConcurrentQueue<string>();
var firstDraft = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
var stream = new StreamingTrack(cloud, "system", (cue, final, start) =>
{
    Check(start is 16000 or 64000 && cue.Time >= start / 16000d && cue.Time < start / 16000d + 1, "AWS stream start");
    events.Enqueue((cue, final));
    if (cue.Text == "draft" && !final) firstDraft.TrySetResult();
}, (message, _) => failures.Enqueue(message));
foreach (long frame in new[] { 16000, 64000 })
{
    stream.Append(Enumerable.Repeat((short)4096, 1600).ToArray(), frame);
    if (frame == 16000)
    {
        await firstDraft.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Check(events.Count == 1, "only the partial should be ready before the stream closes");
        Console.WriteLine("PASS cloud preview delivered while audio input is still open");
    }
    stream.Close();
}
await stream.Finish();
Check(failures.IsEmpty && events.Count == 10, "stream " + string.Join(", ", failures));
var cleared = events.Where(e => e.Final && e.Cue.Text == "").ToList();
Check(cleared.Count == 2 && cleared.All(e => events.Any(p => !p.Final && p.Cue.Id == e.Cue.Id &&
    p.Cue.Text == "abandoned")), "clear interrupted previews");
var finals = events.Where(e => e.Final && e.Cue.Speaker == "0").Select(e => e.Cue).OrderBy(c => c.Time).ToList();
Check(finals.Count == 2 && finals[0].Time == 1 && finals[1].Time == 4 && finals[0].Id != finals[1].Id, "stream offset");
foreach (var cue in finals)
{
    var reply = events.Single(e => e.Final && e.Cue.Speaker == "1" && e.Cue.SpeakerSession == cue.SpeakerSession).Cue;
    Check(reply.Text == "回复" && reply.Time == cue.End && reply.Id != cue.Id, "second speaker");
    Check(cue.Track == "system" && cue.Text == "远端" && cue.Speaker == "0", "speaker");
    Check(events.Single(e => !e.Final && e.Cue.Id == cue.Id).Cue.Text == "draft", "partial");
}
foreach (var service in new[] { cloud, openAI })
{
    using var session = new Cloud.TranslationSession();
    Check(await session.Translate(service, "first\n会议") == "1\nfirst\n会议", "first translation");
    try { await session.Translate(service, "quota"); throw new Exception("quota not reported"); }
    catch (InvalidOperationException ex) { Check(ex.Message.Contains("限制"), "quota in session"); }
    var large = new string('会', 40000);
    Check(await session.Translate(service, large) == "3\n" + large, "reuse after quota and large line");
    using var cancel = new CancellationTokenSource(TimeSpan.FromMilliseconds(150));
    try { await session.Translate(service, "stall", cancel.Token); throw new Exception("cancellation"); }
    catch (OperationCanceledException) { }
}
Console.WriteLine("PASS shared translation workers, multiline replies, quota recovery and cancellation");
foreach (var (prompt, message) in new[] { ("limit", "上下文或输出上限"), ("filtered", "完整文字") })
{
    try
    {
        await cloud.Converse(prompt);
        throw new Exception("unexpected partial result");
    }
    catch (InvalidOperationException ex) { Check(ex.Message.Contains(message), "incomplete response"); }
}
Console.WriteLine("PASS truncated and filtered Bedrock output rejected");
var summary = await cloud.Summarize(Meeting.New(DateTimeOffset.Now), finals);
Check(summary.Title == "会议标题" && summary.Project == "测试项目" && summary.Summary == "纪要 [00:00:04]", "summary");
Check(SourceLink.Summary(summary.Summary, finals).Single() == new SourceLink(3, 10, 1), "minutes link");
Ui.SetLanguage("en");
var englishSummary = await cloud.Summarize(Meeting.New(DateTimeOffset.Now), finals);
Check(englishSummary.Title == "Review" && englishSummary.Project == "" && englishSummary.Summary == "Decision [00:00:04]",
    "English minutes and unassigned project");
Ui.SetLanguage("zh-Hans");
var stamps = "📌 [00:00:01][00:00:02] [12:01] [00:00:04] [25:01:02]";
var labels = SourceLink.Summary(stamps, [finals[0], finals[0] with { Time = 1.9 }, finals[1],
    finals[1] with { Time = 90062 }]).ToList();
Check(labels.Select(link => link.Index).SequenceEqual([0, 2, 3]) &&
    stamps.Substring(labels[0].Start, labels[0].Length) == "[00:00:01]", "same-second links and unknown timestamps");
var citations = "结论 [2][1] [0] [3] [00:00:04] [1] [99999999999999]";
Check(SourceLink.Answer(citations, 2).Select(link => link.Index).SequenceEqual([1, 0, 0]), "answer links");
Console.WriteLine("PASS clickable minutes and answer references, duplicates and unresolved labels");
Console.WriteLine("PASS offline Transcribe PCM, captions, pause, Bedrock translation and minutes");
