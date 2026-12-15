import Foundation
import SQLite3

struct CatalogError: LocalizedError {
    let errorDescription: String?
    init(_ db: OpaquePointer?) {
        errorDescription = ui("记录库 · ", "Library · ") + String(cString: sqlite3_errmsg(db))
    }
}

struct SearchHit {
    let meeting: UUID
    let cue: Cue
}

struct MeetingHits {
    let first: Cue
    var ids: [String] = []
}

// Metadata stays small. Each final caption, translation or note updates just one row.
final class Catalog {
    private let db: OpaquePointer
    // Keep other writes out of a multi-row edit on this connection, including late captions.
    private let access = NSRecursiveLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(reading root: URL) throws {
        var connection: OpaquePointer?
        let path = root.appending(path: "Meetings.sqlite").path
        guard sqlite3_open_v2(path, &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let connection else {
            let error = CatalogError(connection)
            sqlite3_close(connection)
            throw error
        }
        db = connection
        // Short search terms can scan the entire corpus before SQLite yields its first row.
        sqlite3_progress_handler(db, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    init(root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "Meetings.sqlite")
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK, let connection else {
            let error = CatalogError(connection)
            sqlite3_close(connection)
            throw error
        }
        db = connection
        let schema = Bundle.main.resourceURL!.appending(path: "catalog.sql")
        try execute(String(contentsOf: schema, encoding: .utf8))
        if try query("PRAGMA user_version", [], { $0.string(0) }).first == "0" {
            try importRecords(root)
        }
    }

    deinit { sqlite3_close(db) }

    // Import the first public build's record.json files exactly once, keeping the originals.
    private func importRecords(_ root: URL) throws {
        try execute("BEGIN")
        do {
            for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                where UUID(uuidString: folder.lastPathComponent) != nil {
                let file = folder.appending(path: "record.json")
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let meeting = try decoder.decode(Meeting.self, from: Data(contentsOf: file))
                try save(meeting)
                for cue in meeting.cues { try save(cue, in: meeting.id) }
            }
            try execute("PRAGMA user_version=1; COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func save(_ answer: SavedAnswer) throws {
        let json = String(decoding: try encoder.encode(answer), as: UTF8.self)
        try write("INSERT INTO answers(id,payload) VALUES(?,?)", [answer.id.uuidString, json])
    }

    func answers() throws -> [SavedAnswer] {
        try query("SELECT payload FROM answers ORDER BY rowid DESC", []) {
            try decoder.decode(SavedAnswer.self, from: $0.data(0))
        }
    }

    func removeAnswer(_ id: UUID) throws {
        try write("DELETE FROM answers WHERE id=?", [id.uuidString])
    }

    func save(_ report: DailyReport) throws {
        let json = String(decoding: try encoder.encode(report), as: UTF8.self)
        try write("INSERT OR REPLACE INTO reports(day,payload) VALUES(?,?)", [report.day, json])
    }

    func report(day: String) throws -> DailyReport? {
        try query("SELECT payload FROM reports WHERE day=?", [day]) {
            try decoder.decode(DailyReport.self, from: $0.data(0))
        }.first
    }

    func save(_ meeting: Meeting) throws {
        var metadata = meeting
        metadata.cues = []
        let json = String(decoding: try encoder.encode(metadata), as: UTF8.self)
        try write("INSERT INTO meetings VALUES(?,?) ON CONFLICT(id) DO UPDATE SET metadata=excluded.metadata",
                  [meeting.id.uuidString, json])
    }

    func save(_ cue: Cue, in meeting: UUID) throws {
        let json = String(decoding: try encoder.encode(cue), as: UTF8.self)
        try write("""
            INSERT INTO cues(meeting,id,start,payload,body,note) VALUES(?,?,?,?,?,?)
            ON CONFLICT(meeting,id) DO UPDATE SET start=excluded.start,payload=excluded.payload,
               body=excluded.body,note=excluded.note
            """, [meeting.uuidString, cue.id, String(cue.time), json, cue.searchText, cue.track == nil ? "1" : "0"])
    }

    func cue(_ key: String, in meeting: UUID) throws -> Cue? {
        try query("SELECT payload FROM cues WHERE meeting=? AND id=?", [meeting.uuidString, key]) {
            try decoder.decode(Cue.self, from: $0.data(0))
        }.first
    }

    func saveTranslation(_ text: String, for source: Cue, in meeting: UUID) throws -> Cue? {
        try access.withLock {
            guard var row = try cue(source.id, in: meeting),
                  row.text == source.text, row.translation == nil else { return nil }
            row.translation = text
            try save(row, in: meeting)
            return row
        }
    }

    @discardableResult
    func correct(_ cue: Cue, in meeting: UUID, sameSpeaker: Bool, preserveTranslation: Bool = false) async throws -> [String: Cue] {
        try access.withLock {
            var edit = cue
            if preserveTranslation { edit.translation = try self.cue(cue.id, in: meeting)?.translation }
            return try applyCorrection(edit, in: meeting, sameSpeaker: sameSpeaker)
        }
    }

    private func applyCorrection(_ cue: Cue, in meeting: UUID, sameSpeaker: Bool) throws -> [String: Cue] {
        guard sameSpeaker, let session = cue.speakerSession else {
            try save(cue, in: meeting)
            return [cue.id: cue]
        }
        var edits: [String: Cue] = [:]
        try execute("BEGIN")
        do {
            for var row in try cues(meeting) where row.speakerSession == session && row.speaker == cue.speaker {
                row.speakerName = cue.speakerName
                if row.id == cue.id { row = cue }
                try save(row, in: meeting)
                edits[row.id] = row
            }
            try execute("COMMIT")
            return edits
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func remove(_ id: UUID) throws {
        try write("DELETE FROM meetings WHERE id=?", [id.uuidString])
    }

    func meetings() throws -> [Meeting] {
        try query("""
            SELECT metadata,
                (SELECT payload FROM cues WHERE meeting=meetings.id ORDER BY start LIMIT 1),
                EXISTS(SELECT 1 FROM cues WHERE meeting=meetings.id AND note=1)
            FROM meetings
            """, []) { row in
                var meeting = try decoder.decode(Meeting.self, from: row.data(0))
                if sqlite3_column_type(row, 1) != SQLITE_NULL {
                    meeting.preview = try decoder.decode(Cue.self, from: row.data(1)).text
                }
                meeting.hasNotes = sqlite3_column_int(row, 2) != 0
                return meeting
            }
    }

    // These reads run off the UI actor with their own SQLite connection and inherit cancellation.
    static func transcript(_ id: UUID, root: URL) async throws -> [Cue] {
        try Task.checkCancellation()
        return try Catalog(reading: root).cues(id)
    }

    static func matches(_ query: String, root: URL) async throws -> [UUID: MeetingHits] {
        try Task.checkCancellation()
        let catalog = try Catalog(reading: root)
        var hits: [UUID: MeetingHits] = [:]
        // The list needs one excerpt per meeting. Navigation only uses ordered cue IDs.
        try catalog.visitMatches(query) { id, row in
            if hits[id] == nil {
                hits[id] = MeetingHits(first: try catalog.decoder.decode(Cue.self, from: row.data(2)))
            }
            hits[id]!.ids.append(row.string(1))
        }
        return hits
    }

    func cues(_ id: UUID) throws -> [Cue] {
        try query("SELECT payload FROM cues WHERE meeting=? ORDER BY start,rowid", [id.uuidString]) {
            try Task.checkCancellation()
            return try decoder.decode(Cue.self, from: $0.data(0))
        }
    }

    func search(_ text: String) throws -> [SearchHit] {
        var hits = [SearchHit]()
        try visitMatches(text) { id, row in
            hits.append(SearchHit(meeting: id, cue: try decoder.decode(Cue.self, from: row.data(2))))
        }
        return hits
    }

    func matchPositions(_ text: String, _ visit: (UUID, String, Double) -> Void) throws {
        try visitMatches(text, positionsOnly: true) { id, row in
            visit(id, row.string(1), sqlite3_column_double(row, 2))
        }
    }

    private func visitMatches(_ text: String, positionsOnly: Bool = false,
                              _ visit: (UUID, OpaquePointer) throws -> Void) throws {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        // Trigrams require at least three characters. Short Chinese searches use literal matching.
        let indexed = term.unicodeScalars.count >= 3
        let column = positionsOnly ? "start" : "payload"
        let rows = indexed
            ? "FROM transcripts JOIN cues ON cues.rowid=transcripts.rowid WHERE transcripts MATCH ?"
            : "FROM cues WHERE instr(lower(body),lower(?))>0"
        let order = positionsOnly ? "" : " ORDER BY meeting,start,cues.rowid"
        let literal = indexed ? "\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : term
        _ = try query("SELECT meeting,id,\(column) \(rows)\(order)", [literal]) {
            try Task.checkCancellation()
            try visit(UUID(uuidString: $0.string(0))!, $0)
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CatalogError(db) }
    }

    private func write(_ sql: String, _ values: [String]) throws {
        _ = try query(sql, values) { _ in () }
    }

    private func query<T>(_ sql: String, _ values: [String], _ read: (OpaquePointer) throws -> T) throws -> [T] {
        access.lock()
        defer { access.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw CatalogError(db)
        }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, Int32(i + 1), value, -1, transient) == SQLITE_OK else {
                throw CatalogError(db)
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try read(statement))
            case SQLITE_DONE: return rows
            case SQLITE_INTERRUPT: throw CancellationError()
            default: throw CatalogError(db)
            }
        }
    }
}

private extension OpaquePointer {
    func string(_ column: Int32) -> String { String(cString: sqlite3_column_text(self, column)) }
    func data(_ column: Int32) -> Data {
        Data(bytes: sqlite3_column_blob(self, column), count: Int(sqlite3_column_bytes(self, column)))
    }
}
