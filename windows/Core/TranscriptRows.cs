using System.Collections.ObjectModel;
using System.Collections.Specialized;

namespace PersonalAgent.Core;

// Library.Transcript is ordered by start time and insertion order for simultaneous speakers.
public sealed class TranscriptRows : ObservableCollection<Cue>
{
    double longest;

    public TranscriptRows(IEnumerable<Cue> ordered) : base(ordered)
    {
        foreach (var cue in this) longest = Math.Max(longest, cue.End - cue.Time);
    }

    int After(double time)
    {
        int low = 0, high = Count;
        while (low < high)
        {
            int mid = low + (high - low) / 2;
            if (this[mid].Time <= time) low = mid + 1;
            else high = mid;
        }
        return low;
    }

    public bool Upsert(Cue cue)
    {
        longest = Math.Max(longest, cue.End - cue.Time);
        int at = After(cue.Time);
        for (int i = at - 1; i >= 0 && this[i].Time == cue.Time; i--)
        {
            if (this[i].Id != cue.Id) continue;
            this[i] = cue;
            return false;
        }
        Insert(at, cue);
        return true;
    }

    // A bulk rename changes neither timestamps nor ordering. Refresh the list once.
    public void ApplyCorrections(List<Cue> changes)
    {
        if (changes.Count == 1) { Upsert(changes[0]); return; }
        var edits = changes.ToDictionary(c => c.Id);
        for (int i = 0; i < Count; i++)
            if (edits.TryGetValue(this[i].Id, out var cue)) Items[i] = cue;
        OnPropertyChanged(new("Item[]"));
        OnCollectionChanged(new(NotifyCollectionChangedAction.Reset));
    }

    public List<Cue> Matches(string query)
    {
        query = query.Trim();
        if (query.Length == 0) return [];
        return this.Where(c => c.Text.Contains(query, StringComparison.OrdinalIgnoreCase) ||
            c.Translation?.Contains(query, StringComparison.OrdinalIgnoreCase) == true ||
            c.SpeakerName?.Contains(query, StringComparison.OrdinalIgnoreCase) == true ||
            c.Speaker?.Contains(query, StringComparison.OrdinalIgnoreCase) == true).ToList();
    }

    public Cue? Playing(double time)
    {
        for (int i = After(time) - 1; i >= 0 && this[i].Time >= time - longest; i--)
        {
            var cue = this[i];
            if (cue.Track != null && time < cue.End) return cue;
        }
        return null;
    }
}
