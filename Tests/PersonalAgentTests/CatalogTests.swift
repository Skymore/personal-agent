import Foundation

func catalogChecks() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var original = Meeting()
    original.finished = true
    let directory = root.appending(path: original.id.uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var line = Cue(id: "mic-0.wav", time: 1, end: 3, track: .mic, text: "讨论 Swift 和数据库")
    original.upsert(line)
    try JSONEncoder().encode(original).write(to: directory.appending(path: "record.json"))

    let db = try Library(root: root).catalog
    let second = Meeting()
    try db.save(second)
    let note = Cue(id: "n", time: 10, end: 10, track: nil, text: "100% \"Swift\"")
    try db.save(note, in: original.id)
    try db.save(line, in: second.id)
    line.text = "决定采用 SQLite"
    line.translation = "Choose SQLite"
    try db.save(line, in: original.id)
    let reopened = try Library(root: root).catalog
    let headers = try reopened.meetings()
    precondition(headers.count == 2 && headers.allSatisfy { $0.cues.isEmpty })
    precondition(headers.first(where: { $0.id == original.id })?.hasNotes == true)
    let rows = try reopened.cues(original.id)
    precondition(rows == [line, note])
    let reader = try Catalog(reading: root)
    for term in ["sqlite", "决定", "choose", "定", "100%", "\"swift\"", "%"] {
        let found = try reader.search(term)
        precondition(found.count == 1 && found.first?.meeting == original.id, term)
    }
    let old = try reader.search("数据库")
    precondition(old.count == 1 && old.first?.meeting == second.id)
    try reopened.remove(second.id)
    let removed = try reader.search("数据库")
    precondition(removed.isEmpty)
    print("PASS SQLite import, lazy transcripts, updates, literal multilingual FTS and index deletion")
}

func dailyReportChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Library(root: root).catalog
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 23, minute: 58))!
    var first = Meeting(created: date, title: "Project Alpha", project: "Alpha", finished: true, summary: "Shipped")
    first.upsert(Cue(id: "1", time: 0, end: 1, track: .mic, text: "not in prompt"))
    var second = Meeting(created: date.addingTimeInterval(30), title: "Next", project: "Alpha", finished: true)
    second.upsert(Cue(id: "2", time: 1, end: 2, track: nil, text: "Keep testing"))
    let noProject = Meeting(created: date, title: "Other", finished: true, summary: "Other topic")
    let tomorrow = Meeting(created: date.addingTimeInterval(300), title: "Other day", summary: "Tomorrow")
    let live = Meeting(created: date, title: "Active", summary: "In progress")
    let all = [tomorrow, second, first, noProject, live]
    for record in all {
        try db.save(record)
        for cue in record.cues { try db.save(cue, in: record.id) }
    }
    let day = DailyReport.key(date, calendar: calendar)
    precondition(day == "2026-12-15")
    let sources = DailyReport.sources(on: date, meetings: all, excluding: live.id, calendar: calendar)
    precondition(sources.count == 3)
    let report = try await DailyReport.make(day: day, meetings: sources, root: root) { prompt in
        precondition(!prompt.contains("not in prompt") && !prompt.contains("In progress"))
        if prompt.contains("Shipped") {
            precondition(prompt.contains("Keep testing") && !prompt.contains("Other topic"))
            return "Alpha report"
        }
        precondition(prompt.contains("Other topic"))
        return "Other report"
    }
    precondition(report.projects.first?.meetings == [first.id, second.id])
    precondition(report.markdown.contains("## 未分类") && report.markdown.contains("Alpha report"))
    try db.save(report)
    let loaded = try Catalog(reading: root).report(day: day)
    precondition(loaded == report)
    print("PASS local date, project grouping, source selection and daily report persistence")
}

func calendarChecks() throws {
    let base = Date(timeIntervalSince1970: 10000)
    func event(_ title: String, _ from: Double, _ to: Double) -> CalendarLink {
        CalendarLink(id: title, title: title, start: base.addingTimeInterval(from), end: base.addingTimeInterval(to),
                     attendees: ["Alex", "周明"])
    }
    let meeting = event("Team review", -20, 50)
    let before = event("Earlier", -90, 0)
    let after = event("Later", 60, 90)
    var matches = CalendarLink.overlaps(start: base, end: base.addingTimeInterval(60), candidates: [before, meeting, after])
    precondition(CalendarLink.automatic(matches) == meeting)
    matches.append(event("Conflicting", 20, 60))
    precondition(CalendarLink.automatic(matches) == nil && CalendarLink.automatic([]) == nil)
    var record = Meeting(created: base)
    record.title = record.defaultTitle
    record.link(meeting)
    precondition(record.title == "Team review" && record.matchesMetadata("周明"))
    let payload = try JSONEncoder().encode(record)
    let restored = try JSONDecoder().decode(Meeting.self, from: payload)
    precondition(restored.calendarLink == meeting)
    record.title = "My own title"
    record.link(nil)
    precondition(record.title == "My own title" && record.calendarLink == nil)
    print("PASS calendar boundaries, ambiguous events, attendee lookup and manual title preservation")
}

func recallChecks() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Library(root: root).catalog
    let one = Meeting(title: "周一", project: "Alpha", finished: true)
    let two = Meeting(title: "周二", project: "Beta", finished: true)
    let three = Meeting(title: "周三", project: "Beta", finished: true)
    for m in [one, two, three] { try store.save(m) }
    try store.save(Cue(id: "x", time: 8, end: 10, track: .system, text: "选择 SQLite 数据库"), in: one.id)
    try store.save(Cue(id: "x", time: 12, end: 14, track: .mic, text: "SQLite 已上线"), in: two.id)
    try store.save(Cue(id: "x", time: 15, end: 18, track: .mic, text: "SQLite excluded"), in: three.id)
    let question = "Why did Alpha choose SQLite?"
    let hits = try Recall.retrieve(question, meetings: [one, two], root: root)
    precondition(hits.map(\.meetingID) == [one.id, two.id])
    let prompt = Recall.prompt(question: question, sources: hits)
    precondition(prompt.contains("[1]") && prompt.contains("00:00:12") && !prompt.contains("excluded"))
    let chinese = try Recall.retrieve("数据库", meetings: [one, two, three], root: root)
    precondition(chinese.first?.meetingID == one.id)
    print("PASS cross-meeting recall, project ranking, scope and source timestamps")
}
