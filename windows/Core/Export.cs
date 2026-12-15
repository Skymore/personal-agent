using NAudio.MediaFoundation;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace PersonalAgent.Core;

public static class Export
{
    static string Stamp(double seconds, bool vtt)
    {
        long ms = (long)Math.Round(seconds * 1000, MidpointRounding.AwayFromZero);
        return Cue.Clock(ms / 1000) + (vtt ? "." : ",") + $"{ms % 1000:000}";
    }

    static string Line(string text) =>
        string.Join(" ", text.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries));

    public static string Subtitles(IEnumerable<Cue> rows, bool vtt)
    {
        var blocks = rows.Where(c => c.Track != null).Select((c, index) =>
            $"{index + 1}\n{Stamp(c.Time, vtt)} --> {Stamp(c.End, vtt)}\n{c.Label} · {Line(c.Text)}" +
            (c.Translation == null ? "" : "\n" + Line(c.Translation)));
        return (vtt ? "WEBVTT\n\n" : "") + string.Join("\n\n", blocks) + "\n";
    }

    public static string Markdown(Meeting meeting, IEnumerable<Cue> rows)
    {
        var lines = rows.Select(c => $"- [{c.Timestamp}] **{c.Label}** {c.Text}" +
            (c.Translation == null ? "" : "  \n  " + c.Translation));
        return string.Join("\n\n", new[] { "# " + meeting.Title, meeting.Summary }.Concat(lines));
    }

    public static void Save(Meeting meeting, IReadOnlyList<Cue> rows, string folder, string destination,
        CancellationToken cancellation = default)
    {
        cancellation.ThrowIfCancellationRequested();
        var ext = Path.GetExtension(destination).ToLowerInvariant();
        var temp = Path.Combine(Path.GetDirectoryName(destination)!, Guid.NewGuid() + ext);
        try
        {
            switch (ext)
            {
                case ".md": File.WriteAllText(temp, Markdown(meeting, rows)); break;
                case ".srt":
                case ".vtt": File.WriteAllText(temp, Subtitles(rows, ext == ".vtt")); break;
                case ".mp3":
                case ".m4a":
                    var mix = new MeetingMix(folder, duration: meeting.Duration) { Cancellation = cancellation };
                    if (mix.Frames == 0) throw new InvalidOperationException(Ui.T("这条记录没有可导出的音频。", "No audio to export."));
                    MediaFoundationApi.Startup();
                    var audio = new WdlResamplingSampleProvider(mix, 44100).ToWaveProvider16();
                    if (ext == ".mp3") MediaFoundationEncoder.EncodeToMp3(audio, temp, 96000);
                    else MediaFoundationEncoder.EncodeToAac(audio, temp, 96000);
                    break;
                default: throw new InvalidOperationException(Ui.T("不支持该文件格式。", "Unsupported file format."));
            }
            cancellation.ThrowIfCancellationRequested();
            File.Move(temp, destination, true);
        }
        finally { File.Delete(temp); }
    }
}
