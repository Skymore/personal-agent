using PersonalAgent.Core;

static void Check(bool pass, string name)
{
    if (!pass) throw new InvalidOperationException(name);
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
