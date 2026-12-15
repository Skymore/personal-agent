using System.Text.RegularExpressions;

namespace PersonalAgent.Core;

public sealed partial record Meeting
{
    public double? MediaRemovedAt { get; init; }
}

public sealed record MediaBatch(string Id, string[] Files, long Bytes)
{
    public static List<MediaBatch> Scan(string root)
    {
        using var reader = new Library(root, readOnly: true);
        var result = new List<MediaBatch>();
        foreach (var meeting in reader.Meetings().OrderBy(m => m.Created))
        {
            if (!meeting.Finished || meeting.MediaRemovedAt != null || !Guid.TryParseExact(meeting.Id, "D", out _)) continue;
            var folder = new DirectoryInfo(reader.Folder(meeting.Id));
            if (!folder.Exists || folder.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            var files = folder.EnumerateFiles().Where(file => !file.Attributes.HasFlag(FileAttributes.ReparsePoint) &&
                Regex.IsMatch(file.Name, @"\A(?:(?:mic|system)-[0-9]+\.wav|screen-[0-9]+\.mp4)\z")).ToList();
            if (files.Count > 0)
                result.Add(new(meeting.Id, files.Select(f => f.FullName).ToArray(), files.Sum(f => f.Length)));
        }
        return result;
    }

    public static IEnumerable<MediaBatch> Excess(List<MediaBatch> batches, long limit)
    {
        if (limit <= 0) yield break;
        var total = batches.Sum(batch => batch.Bytes);
        foreach (var batch in batches)
        {
            if (total <= limit) yield break;
            yield return batch;
            total -= batch.Bytes;
        }
    }

    public void RemoveFiles()
    {
        foreach (var file in Files) File.Delete(file);
    }
}
