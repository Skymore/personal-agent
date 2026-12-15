using System.Runtime.InteropServices;
using PersonalAgent.Core;

namespace PersonalAgent;

// Query the already-running classic Outlook instance on its own STA. Never start Outlook or modify its calendar.
static class OutlookCalendar
{
    [DllImport("oleaut32.dll", PreserveSig = false)]
    static extern void GetActiveObject(ref Guid clsid, nint reserved, [MarshalAs(UnmanagedType.IUnknown)] out object instance);

    public static Task<List<CalendarLink>> Matches(Meeting record)
    {
        var task = new TaskCompletionSource<List<CalendarLink>>(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            try { task.SetResult(ReadAppointments(record)); }
            catch (Exception) { task.SetException(new InvalidOperationException(Ui.T("无法读取日历，请确认经典版 Outlook 已打开并允许访问。", "Can’t read the calendar. Open classic Outlook and allow calendar access."))); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        return task.Task;
    }

    static List<CalendarLink> ReadAppointments(Meeting record)
    {
        var clsid = Type.GetTypeFromProgID("Outlook.Application", true)!.GUID;
        GetActiveObject(ref clsid, 0, out var instance);
        dynamic outlook = instance;
        dynamic items = outlook.GetNamespace("MAPI").GetDefaultFolder(9).Items;
        items.Sort("[Start]");
        items.IncludeRecurrences = true;
        var end = CalendarLink.LocalTime(record.EndedAt ?? record.Created + record.Duration);
        // Outlook date filters have minute precision. Check exact timestamps after restricting.
        string query = $"[Start] < '{end.AddMinutes(1):g}' AND [End] > '{record.LocalDate.AddMinutes(-1):g}'";
        var appointments = new List<CalendarLink>();
        foreach (dynamic item in items.Restrict(query))
        {
            if (item.AllDayEvent || (int)item.MeetingStatus is 5 or 7 || (int)item.ResponseStatus == 4) continue;
            string title = item.Subject;
            if (string.IsNullOrWhiteSpace(title)) continue;
            var start = CalendarLink.Timestamp(new DateTimeOffset((DateTime)item.Start));
            var finish = CalendarLink.Timestamp(new DateTimeOffset((DateTime)item.End));
            var names = new List<string>();
            foreach (dynamic recipient in item.Recipients)
            {
                if (recipient.Type == 3 || recipient.MeetingResponseStatus == 4) continue;
                string name = recipient.Name;
                if (!string.IsNullOrWhiteSpace(name)) names.Add(name);
            }
            appointments.Add(new CalendarLink($"{item.EntryID}-{start}", title, start, finish, names.Distinct().ToArray()));
        }
        return CalendarLink.Overlaps(record, appointments);
    }
}
