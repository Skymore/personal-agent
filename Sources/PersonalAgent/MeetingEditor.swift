import SwiftUI

struct MeetingEditor: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var meeting: Meeting
    @State private var candidates: [CalendarLink] = []
    @AppStorage("calendarEnabled") var enabled = false

    var body: some View {
        Form {
            TextField("标题", text: $meeting.title)
            TextField("项目", text: $meeting.project)
            if !candidates.isEmpty || meeting.calendarLink != nil {
                Picker("日历关联", selection: Binding(
                    get: { meeting.calendarLink?.id },
                    set: { id in meeting.link(candidates.first { $0.id == id }) })) {
                    Text("不关联").tag(nil as String?)
                    ForEach(candidates) { event in
                        Text(event.start.formatted(date: .omitted, time: .shortened) + " · " + event.title)
                            .tag(Optional(event.id))
                    }
                }
                if let selected = meeting.calendarLink {
                    Text(selected.attendees.joined(separator: "、")).foregroundStyle(.secondary)
                }
            } else if enabled && meeting.finished {
                Text("没有找到重叠的日程").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("取消") { dismiss() }
                Button("保存") {
                    store.rename(meeting.id, title: meeting.title, project: meeting.project, event: meeting.calendarLink)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440)
        .task {
            if let existing = meeting.calendarLink { candidates = [existing] }
            guard enabled, meeting.finished else { return }
            let end = meeting.endedAt ?? meeting.created.addingTimeInterval(meeting.duration)
            var events = await SystemCalendar.matches(start: meeting.created, end: end)
            if let existing = meeting.calendarLink, !events.contains(where: { $0.id == existing.id }) {
                events.append(existing)
            }
            candidates = events
        }
    }
}
