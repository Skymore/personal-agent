using Microsoft.Data.Sqlite;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace PersonalAgent.Core;

public sealed partial record Meeting(string Id, double Created, string Title, string Project = "",
    double Duration = 0, bool Finished = false, string Summary = "")
{
    public Cue[] Cues { get; init; } = [];
    [JsonIgnore] public bool HasNotes { get; init; }
    [JsonIgnore] public string ListDetails => $"{LocalDate:g} · {(Project.Length == 0 ? Ui.T("未分类", "Unassigned") : Project)}" +
        (HasNotes ? Ui.T(" · 笔记", " · Notes") : "");
    [JsonExtensionData] public Dictionary<string, JsonElement>? Other { get; init; }
    public static Meeting New(DateTimeOffset now) =>
        new(Guid.NewGuid().ToString().ToUpperInvariant(), CalendarLink.Timestamp(now),
            now.LocalDateTime.ToString("g"));
    public override string ToString() => Title;
}

public sealed record Cue(string Id, double Time, double End, string? Track, string Text,
    string? Translation = null, string? Speaker = null, string? SpeakerName = null)
{
    [JsonIgnore] public string Label => SpeakerName ?? Track switch
    {
        "mic" => Ui.T("我", "Me"), "system" => Speaker is null ? Ui.T("系统", "System") : Ui.T($"发言人 {Speaker}", $"Speaker {Speaker}"), _ => Ui.T("笔记", "Note")
    };
    [JsonIgnore] public Guid? SpeakerSession =>
        Track == "system" && Speaker != null && Id.Length >= 36 && Guid.TryParse(Id.AsSpan(0, 36), out var id) ? id : null;
    internal static string Clock(double time)
    {
        int seconds = (int)time;
        return $"{seconds / 3600:00}:{seconds / 60 % 60:00}:{seconds % 60:00}";
    }
    [JsonIgnore] public string Timestamp => Clock(Time);
    [JsonIgnore] public string Heading => $"{Timestamp}   {Label}";
    [JsonIgnore] public string Body => string.IsNullOrEmpty(Translation) ? Text : Text + "\n" + Translation;
}

public sealed record LibrarySection(string Title, string? Project = null, bool Notes = false)
{
    public static LibrarySection All => new(Ui.T("全部会议", "All Meetings"));
    public bool Includes(Meeting meeting) =>
        (Project == null || meeting.Project == Project) && (!Notes || meeting.HasNotes);
    public override string ToString() => Title;
}

public sealed partial class Library : IDisposable
{
    static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
    readonly SqliteConnection db;
    public string Root { get; }
    public string Folder(string id) => Path.Combine(Root, id);

    public Library(string root, bool readOnly = false)
    {
        Root = root;
        if (!readOnly) Directory.CreateDirectory(root);
        db = new SqliteConnection(new SqliteConnectionStringBuilder
        {
            DataSource = Path.Combine(root, "Meetings.sqlite"), Pooling = false,
            Mode = readOnly ? SqliteOpenMode.ReadOnly : SqliteOpenMode.ReadWriteCreate
        }.ToString());
        db.Open();
        if (readOnly) return;
        using var schema = new StreamReader(typeof(Library).Assembly.GetManifestResourceStream("catalog.sql")!);
        using var init = Command(schema.ReadToEnd() + "\nPRAGMA user_version=1;");
        init.ExecuteNonQuery();
    }

    SqliteCommand Command(string sql, params object[] args)
    {
        var command = db.CreateCommand();
        command.CommandText = sql;
        for (int i = 0; i < args.Length; i++) command.Parameters.AddWithValue($"$p{i}", args[i]);
        return command;
    }

    public Meeting? Get(string id)
    {
        using var cmd = Command("SELECT metadata FROM meetings WHERE id=$p0", id);
        return cmd.ExecuteScalar() is string json ? JsonSerializer.Deserialize<Meeting>(json, Json) : null;
    }

    public void Save(Meeting record)
    {
        Directory.CreateDirectory(Folder(record.Id));
        using var cmd = Command("""
            INSERT INTO meetings VALUES($p0,$p1)
            ON CONFLICT(id) DO UPDATE SET metadata=excluded.metadata
            """, record.Id, JsonSerializer.Serialize(record, Json));
        cmd.ExecuteNonQuery();
    }

    public Cue? GetCue(string id, string key)
    {
        using var cmd = Command("SELECT payload FROM cues WHERE meeting=$p0 AND id=$p1", id, key);
        return cmd.ExecuteScalar() is string json ? JsonSerializer.Deserialize<Cue>(json, Json) : null;
    }

    public Task<List<Cue>> CorrectAsync(string id, Cue original, Cue edited, bool sameSpeaker) =>
        Task.Run(() =>
        {
            using var writer = new Library(Root);
            return writer.Correct(id, original, edited, sameSpeaker);
        });

    List<Cue> Correct(string id, Cue original, Cue edited, bool sameSpeaker)
    {
        if (edited.Text == original.Text && edited.Translation == original.Translation)
            edited = edited with { Translation = GetCue(id, original.Id)?.Translation };
        var changes = new List<Cue> { edited };
        if (sameSpeaker && original.SpeakerSession is Guid session)
        {
            foreach (var other in Transcript(id))
            {
                if (other.Id != original.Id && other.SpeakerSession == session && other.Speaker == original.Speaker)
                    changes.Add(other with { SpeakerName = edited.SpeakerName });
            }
        }
        using var transaction = db.BeginTransaction();
        foreach (var cue in changes) Save(id, cue, transaction);
        transaction.Commit();
        return changes;
    }

    public void Save(string id, Cue cue) => Save(id, cue, null);

    void Save(string id, Cue cue, SqliteTransaction? transaction)
    {
        using var cmd = Command("""
            INSERT INTO cues(meeting,id,start,payload,body,note) VALUES($p0,$p1,$p2,$p3,$p4,$p5)
            ON CONFLICT(meeting,id) DO UPDATE SET start=excluded.start, payload=excluded.payload,
                body=excluded.body,note=excluded.note
            """, id, cue.Id, cue.Time, JsonSerializer.Serialize(cue, Json),
            string.Join("\n", cue.Text, cue.Translation, cue.Speaker, cue.SpeakerName), cue.Track is null ? 1 : 0);
        cmd.Transaction = transaction;
        cmd.ExecuteNonQuery();
    }

    public List<LibrarySection> Sections()
    {
        var sections = new List<LibrarySection> { LibrarySection.All, new(Ui.T("含重点和笔记", "Bookmarks & Notes"), Notes: true) };
        using var cmd = Command("SELECT DISTINCT json_extract(metadata, '$.project') AS name FROM meetings ORDER BY name COLLATE NOCASE");
        using var reader = cmd.ExecuteReader();
        while (reader.Read())
        {
            var project = reader.GetString(0);
            sections.Add(new LibrarySection(project.Length == 0 ? Ui.T("未分类", "Unassigned") : project, project));
        }
        return sections;
    }

    public List<Meeting> Meetings(string query = "")
    {
        query = query.Trim();
        using var command = Command($"""
            SELECT metadata, EXISTS(SELECT 1 FROM cues WHERE meeting=meetings.id AND note=1)
            FROM meetings WHERE $p0=''
                OR instr(lower(json_extract(metadata, '$.title')),lower($p0))>0
                OR instr(lower(json_extract(metadata, '$.project')),lower($p0))>0
                OR instr(lower(json_extract(metadata, '$.summary')),lower($p0))>0
                OR instr(lower(json_extract(metadata, '$.calendarLink.title')),lower($p0))>0
                OR EXISTS(SELECT 1 FROM json_each(metadata, '$.calendarLink.attendees') WHERE instr(lower(value),lower($p0))>0)
                OR id IN (SELECT meeting {MatchRows(query)})
            ORDER BY json_extract(metadata, '$.created') DESC
            """, query);
        using var reader = command.ExecuteReader();
        var records = new List<Meeting>();
        while (reader.Read())
        {
            var record = JsonSerializer.Deserialize<Meeting>(reader.GetString(0), Json)!;
            if (!record.Finished)
                record = record with { Duration = AudioPart.RecoveredDuration(Folder(record.Id)) };
            records.Add(record with { HasNotes = reader.GetBoolean(1) });
        }
        return records;
    }

    public Task<List<Cue>> TranscriptAsync(string id, CancellationToken cancellation = default) =>
        Task.Run(() =>
        {
            using var reader = new Library(Root, readOnly: true);
            return reader.Transcript(id, cancellation);
        }, cancellation);

    public List<Cue> Transcript(string id, CancellationToken cancellation = default)
    {
        using var cmd = Command("SELECT payload FROM cues WHERE meeting=$p0 ORDER BY start,rowid", id);
        using var reader = cmd.ExecuteReader();
        var rows = new List<Cue>();
        while (reader.Read())
        {
            cancellation.ThrowIfCancellationRequested();
            rows.Add(JsonSerializer.Deserialize<Cue>(reader.GetString(0), Json)!);
        }
        return rows;
    }

    public void Discard(string id, Action<string> recycle)
    {
        if (!Guid.TryParseExact(id, "D", out _)) throw new ArgumentException(Ui.T("无效的会议编号。", "Invalid meeting ID."));
        using var transaction = db.BeginTransaction();
        using var cmd = Command("DELETE FROM meetings WHERE id=$p0", id);
        cmd.Transaction = transaction;
        if (cmd.ExecuteNonQuery() == 0) return;
        var folder = Folder(id);
        if (Directory.Exists(folder)) recycle(folder);
        transaction.Commit();
    }

    public void RemoveEmpty(string id)
    {
        using var cmd = Command("DELETE FROM meetings WHERE id=$p0 AND NOT EXISTS(SELECT 1 FROM cues WHERE meeting=$p0)", id);
        cmd.ExecuteNonQuery();
        if (Directory.Exists(Folder(id)) && !Directory.EnumerateFileSystemEntries(Folder(id)).Any())
            Directory.Delete(Folder(id));
    }

    public void Dispose() => db.Dispose();
}
