import SwiftUI

struct MeetingEditor: View {
    @ObservedObject var store: Store
    @Environment(\.dismiss) private var dismiss
    @State var meeting: Meeting
    @State private var candidates: [CalendarLink] = []
    @AppStorage("calendarEnabled") var enabled = false

    var body: some View {
        Form {
            TextField(ui("标题", "Title"), text: $meeting.title)
            TextField(ui("项目", "Projects"), text: $meeting.project)
            if !candidates.isEmpty || meeting.calendarLink != nil {
                Picker(ui("日历关联", "Calendar Event"), selection: Binding(
                    get: { meeting.calendarLink?.id },
                    set: { id in meeting.link(candidates.first { $0.id == id }) })) {
                    Text(ui("不关联", "None")).tag(nil as String?)
                    ForEach(candidates) { event in
                        Text(event.start.formatted(date: .omitted, time: .shortened) + " · " + event.title)
                            .tag(Optional(event.id))
                    }
                }
                if let selected = meeting.calendarLink {
                    Text(selected.attendees.joined(separator: ui("、", ", "))).foregroundStyle(.secondary)
                }
            } else if enabled && meeting.finished {
                Text(ui("没有找到重叠的日程", "No overlapping events")).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(ui("取消", "Cancel")) { dismiss() }
                Button(ui("保存", "Save")) {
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

struct CueEditor: View {
    let store: Store
    let meeting: UUID
    let original: Cue
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var translation: String
    @State private var speakerName: String
    @State private var sameSpeaker = false
    @State private var saving = false
    @State private var error = ""

    init(store: Store, meeting: UUID, original: Cue) {
        self.store = store
        self.meeting = meeting
        self.original = original
        _text = State(initialValue: original.text)
        _translation = State(initialValue: original.translation ?? "")
        _speakerName = State(initialValue: original.speakerName ?? "")
    }

    var body: some View {
        Form {
            Text(original.label + " · " + clock(original.time)).font(.headline)
            if original.track == .system {
                TextField(ui("发言人", "Speaker"), text: $speakerName, prompt: Text(ui("留空恢复原标签", "Leave blank to reset")))
                if original.speakerSession != nil {
                    Toggle(ui("将姓名应用于同一识别流中相同编号的发言", "Apply to the same speaker number in this stream"), isOn: $sameSpeaker)
                    Text(ui("暂停后编号可能变化，其他识别流不受影响。", "Speaker numbers can change after a pause. Other streams are unaffected.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            TextField(original.track == nil ? ui("笔记", "Note") : ui("原文", "Original"), text: $text, axis: .vertical).lineLimit(2...6)
            if original.track != nil {
                TextField(ui("译文", "Translation"), text: $translation, axis: .vertical).lineLimit(2...6)
            }
            Text(ui("修改会同步更新检索和导出。已生成的纪要与日报保持原样。", "Edits update search and exports. Existing summaries and reports stay unchanged."))
                .font(.caption).foregroundStyle(.secondary)
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            HStack {
                if saving { ProgressView(ui("正在保存…", "Saving…")).controlSize(.small) }
                Button(ui("取消", "Cancel")) { dismiss() }
                Button(ui("保存", "Save")) {
                    var cue = original
                    cue.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = speakerName.trimmingCharacters(in: .whitespacesAndNewlines)
                    cue.speakerName = name.isEmpty ? nil : name
                    let value = translation.trimmingCharacters(in: .whitespacesAndNewlines)
                    cue.translation = value.isEmpty ? nil : value
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            try await store.correct(cue, original: original, in: meeting, sameSpeaker: sameSpeaker)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .padding(24).frame(width: 480)
    }
}
