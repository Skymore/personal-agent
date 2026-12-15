using System.Text.Json.Serialization;

namespace PersonalAgent.Core;

public sealed record CalendarLink(string Id, string Title, double Start, double End, string[] Attendees)
{
    public static double Timestamp(DateTimeOffset value) => value.ToUnixTimeMilliseconds() / 1000d - 978307200;
    public static DateTime LocalTime(double value) =>
        DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Round((value + 978307200) * 1000)).LocalDateTime;

    public static List<CalendarLink> Overlaps(Meeting meeting, IEnumerable<CalendarLink> appointments) =>
        appointments.Where(a => a.Start < (meeting.EndedAt ?? meeting.Created + meeting.Duration) && a.End > meeting.Created)
            .OrderBy(a => a.Start).ToList();

    public override string ToString() => $"{LocalTime(Start):t} · {Title}";
}

public sealed partial record Meeting
{
    public CalendarLink? CalendarLink { get; init; }
    public double? EndedAt { get; init; }
    [JsonIgnore] public DateTime LocalDate => CalendarLink.LocalTime(Created);
    [JsonIgnore] public string DefaultTitle => LocalDate.ToString("g");

    public Meeting Link(CalendarLink? item) => this with
    {
        Title = Title == DefaultTitle || Title == CalendarLink?.Title ? item?.Title ?? DefaultTitle : Title,
        CalendarLink = item
    };

    public Meeting LinkUnique(IReadOnlyList<CalendarLink> matches) =>
        CalendarLink == null && matches.Count == 1 ? Link(matches[0]) : this;

    public Meeting WithMinutes(Meeting result) => this with
    {
        Title = Title == DefaultTitle && CalendarLink == null ? result.Title : Title,
        Project = Project.Length == 0 ? result.Project : Project,
        Summary = result.Summary
    };
}
