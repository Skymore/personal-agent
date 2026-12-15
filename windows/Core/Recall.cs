using System.Text.RegularExpressions;
using System.Text.Json;

namespace PersonalAgent.Core;

public sealed record Evidence(Meeting Record, Cue Cue)
{
    public string Heading => $"{Record.LocalDate:g} · {Record.Project} · {Record.Title} · {Cue.Heading}";
    public string Quote => $"{Heading}\n{Cue.Body}";
}

public readonly record struct SourceLink(int Start, int Length, int Index)
{
    public static IEnumerable<SourceLink> Summary(string text, IReadOnlyList<Cue> cues)
    {
        var labels = new Dictionary<string, int>();
        for (int i = 0; i < cues.Count; i++) labels.TryAdd(cues[i].Timestamp, i);
        return Resolve(text, token => labels.GetValueOrDefault(token, -1));
    }

    public static IEnumerable<SourceLink> Answer(string text, int count) =>
        Resolve(text, token => int.TryParse(token, out int n) && n > 0 && n <= count ? n - 1 : -1);

    static IEnumerable<SourceLink> Resolve(string text, Func<string, int> resolve)
    {
        foreach (Match match in Regex.Matches(text, @"\[([0-9:]+)\]"))
        {
            int index = resolve(match.Groups[1].Value);
            if (index >= 0) yield return new(match.Index, match.Length, index);
        }
    }
}

public sealed record Reference(string Meeting, string Cue);

public sealed record SavedAnswer(string Id, double Created, string Question, string Text, Reference[] Sources)
{
    public static SavedAnswer New(string question, string text, IEnumerable<Evidence> sources) =>
        new(Guid.NewGuid().ToString().ToUpperInvariant(), DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000d - 978307200,
            question, text, sources.Select(s => new Reference(s.Record.Id, s.Cue.Id)).ToArray());

    public override string ToString() => Question;
}

public sealed partial class Library
{
    static string MatchRows(string query) => query.EnumerateRunes().Take(3).Count() < 3
        ? "FROM cues WHERE instr(lower(body),lower($p0))>0"
        : """
          FROM transcripts JOIN cues ON cues.rowid=transcripts.rowid
          WHERE transcripts MATCH ('"' || replace($p0,'"','""') || '"')
          """;

    public List<Evidence> FindEvidence(IEnumerable<string> terms, IEnumerable<Meeting> records, CancellationToken cancellation = default)
    {
        var scope = records.ToDictionary(m => m.Id);
        var hits = new Dictionary<Reference, (double Time, int Score)>();
        var weights = new Dictionary<string, int>();
        var words = terms.Where(t => t.Length > 0).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        foreach (var word in words)
        {
            cancellation.ThrowIfCancellationRequested();
            using var cmd = Command("SELECT meeting,id,start " + MatchRows(word), word);
            using var reader = cmd.ExecuteReader();
            while (reader.Read())
            {
                cancellation.ThrowIfCancellationRequested();
                var key = new Reference(reader.GetString(0), reader.GetString(1));
                if (!scope.TryGetValue(key.Meeting, out var meeting)) continue;
                if (hits.TryGetValue(key, out var hit)) hits[key] = (hit.Time, hit.Score + 2);
                else
                {
                    if (!weights.TryGetValue(meeting.Id, out int weight))
                    {
                        var metadata = new[] { meeting.Title, meeting.Project, meeting.Summary, meeting.CalendarLink?.Title ?? "" }
                            .Concat(meeting.CalendarLink?.Attendees ?? []).ToArray();
                        weight = words.Count(w => metadata.Any(t => t.Contains(w, StringComparison.OrdinalIgnoreCase)));
                        weights.Add(meeting.Id, weight);
                    }
                    hits.Add(key, (reader.GetDouble(2), weight + 2));
                }
            }
        }
        // At the same score, show one quote per meeting before a second quote.
        var ranked = hits.GroupBy(t => (t.Value.Score, t.Key.Meeting))
            .SelectMany(group => group.OrderBy(t => t.Value.Time)
                .ThenBy(t => t.Key.Cue, StringComparer.Ordinal).Take(20)
                .Select((hit, round) => (hit.Key, hit.Value.Score, round)))
            .OrderByDescending(t => t.Score).ThenBy(t => t.round).ThenByDescending(t => scope[t.Key.Meeting].Created)
            .ThenBy(t => t.Key.Meeting, StringComparer.Ordinal).Take(20);
        // Decode the transcript only for the excerpts shown in the source list.
        var result = new List<Evidence>();
        foreach (var hit in ranked)
        {
            cancellation.ThrowIfCancellationRequested();
            if (GetCue(hit.Key.Meeting, hit.Key.Cue) is { } cue)
                result.Add(new Evidence(scope[hit.Key.Meeting], cue));
        }
        return result;
    }

    public List<Evidence> Resolve(SavedAnswer answer)
    {
        var result = new List<Evidence>();
        foreach (var key in answer.Sources)
        {
            using var cmd = Command("""
                SELECT m.metadata,c.payload FROM meetings m JOIN cues c ON m.id=c.meeting
                WHERE m.id=$p0 AND c.id=$p1
                """, key.Meeting, key.Cue);
            using var reader = cmd.ExecuteReader();
            if (!reader.Read()) throw new InvalidOperationException(Ui.T("找不到这条问答的来源。", "Source meeting unavailable."));
            result.Add(new Evidence(JsonSerializer.Deserialize<Meeting>(reader.GetString(0), Json)!,
                JsonSerializer.Deserialize<Cue>(reader.GetString(1), Json)!));
        }
        return result;
    }

    public List<SavedAnswer> Answers()
    {
        using var cmd = Command("SELECT payload FROM answers ORDER BY rowid DESC");
        using var reader = cmd.ExecuteReader();
        var history = new List<SavedAnswer>();
        while (reader.Read()) history.Add(JsonSerializer.Deserialize<SavedAnswer>(reader.GetString(0), Json)!);
        return history;
    }

    public void Save(SavedAnswer entry)
    {
        using var cmd = Command("INSERT INTO answers(id,payload) VALUES($p0,$p1)", entry.Id, JsonSerializer.Serialize(entry, Json));
        cmd.ExecuteNonQuery();
    }

    public void RemoveAnswer(string id)
    {
        using var cmd = Command("DELETE FROM answers WHERE id=$p0", id);
        cmd.ExecuteNonQuery();
    }
}
