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

func recallChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Library(root: root).catalog
    let one = Meeting(created: Date(timeIntervalSince1970: 1), title: "周一", project: "Alpha", finished: true)
    let two = Meeting(created: Date(timeIntervalSince1970: 2), title: "周二", project: "Beta", finished: true)
    let three = Meeting(title: "周三", project: "Beta", finished: true)
    for m in [one, two, three] { try store.save(m) }
    try store.save(Cue(id: "x", time: 8, end: 10, track: .system, text: "选择 SQLite 数据库"), in: one.id)
    try store.save(Cue(id: "x", time: 12, end: 14, track: .mic, text: "SQLite 已上线"), in: two.id)
    try store.save(Cue(id: "x", time: 15, end: 18, track: .mic, text: "SQLite excluded"), in: three.id)
    let question = "Why did Alpha choose SQLite?"
    let hits = try await Recall.retrieve(question, meetings: [one, two], root: root)
    precondition(hits.map(\.meetingID) == [one.id, two.id])
    let prompt = Recall.prompt(question: question, sources: hits)
    precondition(prompt.contains("[1]") && prompt.contains("00:00:12") && !prompt.contains("excluded"))
    let chinese = try await Recall.retrieve("数据库", meetings: [one, two, three], root: root)
    precondition(chinese.first?.meetingID == one.id)
    for i in 0..<30 {
        try store.save(Cue(id: "many-\(i)", time: Double(30 + i), end: Double(31 + i),
                           track: .mic, text: "SQLite"), in: two.id)
    }
    let spread = try await Recall.retrieve("SQLite", meetings: [one, two], root: root)
    precondition(spread.count == 20 && spread.prefix(2).map(\.meetingID) == [two.id, one.id])
    precondition(spread[2].cue.id == "many-0")
    try store.save(Cue(id: "many-29", time: 59, end: 60, track: .mic, text: "SQLite", translation: "budget"), in: two.id)
    let multi = try await Recall.retrieve("SQLite budget", meetings: [one, two], root: root)
    precondition(multi.count == 20 && multi.first?.cue.id == "many-29" && multi.first?.cue.translation == "budget")
    print("PASS balanced cross-meeting recall under 30 repeated matches")
    print("PASS late multi-keyword translated quote ranked before limiting to 20 sources")
    let combined = SavedAnswer(question: question, text: "结论 [1][2]", evidence: hits)
    let single = SavedAnswer(question: "数据库", text: "决定 [1]", evidence: chinese)
    try store.save(combined)
    try store.save(single)
    let reopened = try Catalog(reading: root)
    let history = try reopened.answers()
    precondition(history == [single, combined])
    try store.save(Cue(id: "x", time: 8, end: 10, track: .system, text: "已校正"), in: one.id)
    let restored = try combined.resolve(in: reopened, meetings: [one, two])
    precondition(restored[0].cue.text == "已校正" && restored[1].cue.text == "SQLite 已上线")
    try store.remove(two.id)
    let remaining = try reopened.answers()
    precondition(remaining == [single])
    try store.removeAnswer(single.id)
    let empty = try reopened.answers()
    let intact = try reopened.cues(one.id)
    precondition(empty.isEmpty && intact.count == 1)
    print("PASS cross-meeting recall, durable answer references, corrected sources and deletion")
}

func mediaStorageChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = Library(root: root)
    let db = try library.catalog
    var oldest = Meeting(created: Date(timeIntervalSince1970: 1), title: "one", finished: true)
    let newer = Meeting(created: Date(timeIntervalSince1970: 2), title: "two", finished: true)
    let active = Meeting(created: Date(timeIntervalSince1970: 0), title: "unfinished")
    for meeting in [newer, active, oldest] {
        try library.save(meeting)
        let folder = library.folder(meeting.id)
        try Data(count: 100).write(to: folder.appending(path: "system-0.wav"))
        try Data(count: 200).write(to: folder.appending(path: "screen-900.mp4"))
        try Data(count: 5).write(to: folder.appending(path: "notes.txt"))
    }
    let note = Cue(id: "note", time: 0, end: 0, track: nil, text: "preserved note")
    try db.save(note, in: oldest.id)
    let batches = try await MediaBatch.scan(library.load(), library: library)
    precondition(batches.map(\.id) == [oldest.id, newer.id])
    precondition(MediaBatch.excess(batches, limit: 0).isEmpty)
    precondition(MediaBatch.excess(batches, limit: 600).isEmpty)
    let remove = MediaBatch.excess(batches, limit: 300)
    precondition(remove.map(\.id) == [oldest.id])
    try await remove[0].removeFiles()
    oldest.mediaRemovedAt = Date()
    try library.save(oldest)
    let originals = try db.cues(oldest.id)
    precondition(originals == [note])
    let files = try FileManager.default.contentsOfDirectory(atPath: library.folder(oldest.id).path)
    precondition(files == ["notes.txt"])
    let loaded = try library.load()
    precondition(loaded.first { $0.id == oldest.id }?.mediaRemovedAt != nil)
    let kept = try library.clips(active.id)
    precondition(kept.count == 1)
    let affected = DailyReport(day: "2026-12-10", created: Date(),
                               projects: [ProjectDay(name: "one", meetings: [oldest.id, newer.id], text: "shared")])
    let other = DailyReport(day: "2026-12-11", created: Date(),
                            projects: [ProjectDay(name: "two", meetings: [newer.id], text: "separate")])
    try db.save(affected)
    try db.save(other)
    try db.remove(oldest.id)
    let references = try db.report(day: affected.day)
    let remaining = try db.report(day: other.day)
    let hits = try db.search("preserved")
    precondition(references == nil && remaining == other && hits.isEmpty)
    print("PASS default retention, oldest-first media cap, note retention and derived report removal")
}

func speakerChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Catalog(root: root)
    var meeting = Meeting()
    try db.save(meeting)
    let session = UUID().uuidString
    var first = Cue(id: session + "-0", time: 0, end: 1, track: .system, text: "旧版文字", speaker: "0")
    let same = Cue(id: session + "-1", time: 1, end: 2, track: .system, text: "另句话", translation: "another", speaker: "0")
    let other = Cue(id: session + "-2", time: 2, end: 3, track: .system, text: "其他发言", speaker: "1")
    let resumed = Cue(id: UUID().uuidString + "-0", time: 3, end: 4, track: .system, text: "恢复发言", speaker: "0")
    for row in [first, same, other, resumed] { try db.save(row, in: meeting.id) }
    let beforeCorrection = first
    first.speakerName = "Taylor"
    first.text = "校正文字"
    try await db.correct(first, in: meeting.id, sameSpeaker: true)
    let rows = try db.cues(meeting.id)
    precondition(rows[0] == first && rows[1].label == "Taylor" && rows[1].translation == "another")
    precondition(rows[2] == other && rows[3] == resumed)
    meeting.cues = rows
    precondition(meeting.subtitles(vtt: true).contains("Taylor · 校正文字"))
    let names = try db.search("Taylor")
    let old = try db.search("旧版文字")
    precondition(names.count == 2 && old.isEmpty)
    let stale = try db.saveTranslation("obsolete", for: beforeCorrection, in: meeting.id)
    let duplicate = try db.saveTranslation("duplicate", for: same, in: meeting.id)
    var source = first
    source.speakerName = nil
    let late = try db.saveTranslation("corrected", for: source, in: meeting.id)
    precondition(stale == nil && duplicate == nil && late?.speakerName == "Taylor" && late?.translation == "corrected")
    first.speakerName = nil
    try await db.correct(first, in: meeting.id, sameSpeaker: false)
    let reset = try db.cue(first.id, in: meeting.id)
    let remaining = try db.search("Taylor")
    precondition(reset?.label == "发言人 0" && remaining.count == 1)
    print("PASS speaker correction, stream boundaries, search index and export")
}

@MainActor
func transcriptSelectionChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = Library(root: root)
    let big = Meeting(created: Date(timeIntervalSince1970: 2), title: "long", finished: true)
    let small = Meeting(created: Date(timeIntervalSince1970: 1), title: "short", finished: true)
    for record in [big, small] { try library.save(record) }
    let original = Cue(id: "first", time: 0, end: 1, track: .mic, text: "short cue")
    try library.catalog.save(original, in: small.id)
    for i in 0..<2000 {
        try library.catalog.save(Cue(id: "s-\(i)", time: Double(i), end: Double(i+1), track: .system,
                                     text: "测试语音 \(i)"), in: big.id)
    }
    let read = try Catalog(reading: root)
    let scan = Task { try read.search("无") }
    scan.cancel()
    do {
        _ = try await scan.value
        preconditionFailure("cancelled scan reached the end")
    } catch is CancellationError {}
    let fresh = try read.search("音")
    precondition(fresh.count == 2000)
    for keyword in ["音", "测试语音"] {
        let hits = try await Catalog.matches(keyword, root: root)
        precondition(hits.count == 1 && hits[big.id]?.first == fresh[0].cue)
        precondition(hits[big.id]?.ids == fresh.map { $0.cue.id })
    }
    let searchRecord = Meeting(created: .distantPast, title: "search", finished: true)
    try library.save(searchRecord)
    try library.catalog.save(original, in: searchRecord.id)
    let sameTime = Cue(id: "another", time: 0, end: 4, track: .system, text: "short reply")
    try library.catalog.save(sameTime, in: searchRecord.id)
    let compact = try await Catalog.matches("SHORT", root: root)
    precondition(compact[small.id]?.first == original && compact[searchRecord.id]?.ids == [original.id, sameTime.id])
    var changed = sameTime
    changed.text = "reply"
    try library.catalog.save(changed, in: searchRecord.id)
    let updated = try await Catalog.matches("short", root: root)
    precondition(updated[searchRecord.id]?.ids == [original.id])
    print("PASS compact short and FTS search navigation, tied timestamps and corrections")
    print("PASS SQLite cancels a no-match scan and reuses the reader")
    let store = Store(library: library)
    precondition(store.readingTranscript && store.selected == big.id && store.current?.cues.isEmpty == true)
    for _ in 0..<10 {
        store.selected = small.id
        store.selected = big.id
    }
    store.selected = small.id
    // Simulate a translation arriving after selection and before the asynchronous read completes.
    var translated = original
    translated.translation = "短句"
    let index = store.meetings.firstIndex { $0.id == small.id }!
    store.meetings[index].upsert(translated)
    for _ in 0..<300 where store.readingTranscript { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!store.readingTranscript && store.current?.cues == [translated], store.error)
    precondition(store.meetings.first { $0.id == big.id }?.cues.isEmpty == true)
    var edited = translated
    edited.text = "新文字"
    try await store.correct(edited, original: translated, in: small.id, sameSpeaker: false)
    precondition(store.current?.preview == "新文字" && store.current?.cues == [edited] && !store.readingTranscript)
    store.selected = big.id
    for _ in 0..<300 where store.readingTranscript { try await Task.sleep(for: .milliseconds(10)) }
    precondition(store.current?.cues.count == 2000 && store.current?.cues.last?.id == "s-1999", store.error)
    store.selected = nil
    precondition(store.meetings.allSatisfy { $0.cues.isEmpty } && !store.readingTranscript)
    print("PASS cancellable transcript selection, concurrent translation and in-place edit")
}

func largeLibraryChecks() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    for index in 0..<10 {
        let record = Meeting(created: Date(timeIntervalSince1970: Double(index)), finished: true)
        try db.save(record)
        for i in 0..<2000 {
            let cue = Cue(id: "row-\(i)", time: Double(i), end: Double(i+1), track: .system,
                          text: "今天的会议主要讨论下周的计划和预算安排。\(i)",
                          translation: "We discussed next week's plans and budget.")
            try db.catalog.save(cue, in: record.id)
        }
    }
    let meetings = try db.load()
    for term in ["的", "预算安排"] {
        let start = Date()
        let hits = try await Catalog.matches(term, root: db.root)
        precondition(hits.count == 10 && hits.values.allSatisfy {
            $0.first.id == "row-0" && $0.ids.count == 2000 && $0.ids.last == "row-1999"
        })
        print("20k search \(term.count) chars: \(Int(-start.timeIntervalSinceNow * 1000)) ms")
    }
    let start = Date()
    let sources = try await Recall.retrieve("budget plans", meetings: meetings, root: db.root)
    precondition(sources.count == 20 && sources.prefix(10).map(\.meetingID) == meetings.map(\.id))
    precondition(sources.prefix(10).allSatisfy { $0.cue.id == "row-0" })
    precondition(sources.suffix(10).allSatisfy { $0.cue.id == "row-1" })
    print("PASS 20k matches across 10 meetings, two-term recall in \(Int(-start.timeIntervalSinceNow * 1000)) ms")
}

@MainActor
func bulkSpeakerChecks() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting(duration: 5000, finished: true)
    try db.save(meeting)
    let session = UUID().uuidString
    for index in 0..<5000 {
        try db.catalog.save(Cue(id: session + "-\(index)", time: Double(index), end: Double(index + 1),
                                track: .system, text: "这是一条合成会议记录。", speaker: index % 4 == 0 ? "B" : "A"),
                            in: meeting.id)
    }
    let store = Store(library: db)
    while store.readingTranscript { try await Task.sleep(for: .milliseconds(5)) }
    let original = store.current!.cues[1]
    var updated = original
    updated.speakerName = "Taylor"
    var translated = original
    translated.translation = "A synthetic meeting."
    store.receive(.success(translated), final: true, id: meeting.id, source: .system)
    let start = ContinuousClock.now
    var ticks = 0
    let timer = Task {
        while !Task.isCancelled {
            try await Task.sleep(for: .milliseconds(5))
            ticks += 1
        }
    }
    try await store.correct(updated, original: original, in: meeting.id, sameSpeaker: true)
    timer.cancel()
    let duration = start.duration(to: .now)
    let rows = try db.catalog.cues(meeting.id)
    let hits = try await Catalog.matches("Taylor", root: db.root)
    precondition(rows == store.current!.cues && rows[1].translation == translated.translation)
    precondition(rows[0].speakerName == nil && rows[1].speakerName == "Taylor" && hits[meeting.id]?.ids.count == 3750)
    precondition(ticks > 1, "blocked main actor")
    print("PASS 3750 speaker edits across 5k rows, late translation, FTS and \(ticks) main actor ticks in \(duration)")
}
