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
