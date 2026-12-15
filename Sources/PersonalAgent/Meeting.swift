import Foundation

enum Track: String, Codable, CaseIterable {
    case mic, system
    var label: String { self == .mic ? ui("我", "Me") : ui("系统", "System") }
}

struct Cue: Identifiable, Codable, Equatable {
    var id: String
    var time: Double
    var end: Double
    var track: Track?
    var text: String
    var translation: String?
    var speaker: String?
    var speakerName: String?
    // Transcribe restarts speaker numbering with every new stream.
    var speakerSession: UUID? {
        guard track == .system, speaker != nil else { return nil }
        return UUID(uuidString: String(id.prefix(36)))
    }
    var searchText: String { [text, translation, speaker, speakerName].compactMap { $0 }.joined(separator: "\n") }
    var label: String {
        if let speakerName { return speakerName }
        if track == .system, let speaker { return ui("发言人 ", "Speaker ") + speaker }
        return track?.label ?? ui("笔记", "Note")
    }
}

extension Array where Element == Cue {
    // Cues are kept in timestamp order. Ties preserve the order of committed rows.
    func insertionPoint(after time: Double) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if self[mid].time <= time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // A long utterance can start before several replies but still be the latest speech.
    func latestCaptions() -> [Cue] {
        let ordered = filter { $0.track != nil }.sorted {
            if $0.end != $1.end { return $0.end < $1.end }
            if $0.time != $1.time { return $0.time < $1.time }
            return $0.id < $1.id
        }
        return Array(ordered.suffix(2))
    }

    func withPreviews(_ previews: [Cue]) -> TranscriptRows {
        TranscriptRows(self, previews: previews)
    }

    func active(at time: Double) -> Cue? {
        self[..<insertionPoint(after: time)].last { $0.track != nil && time < $0.end }
    }
}

// SwiftUI can read the two live previews in place without copying a whole day's transcript.
struct TranscriptRows: RandomAccessCollection {
    private let committed: [Cue]
    private let pending: [(index: Int, cue: Cue)]

    init(_ rows: [Cue], previews: [Cue]) {
        committed = rows
        let ordered = previews.sorted { $0.time == $1.time ? $0.id < $1.id : $0.time < $1.time }
        pending = ordered.enumerated().map { offset, cue in
            (rows.insertionPoint(after: cue.time) + offset, cue)
        }
    }

    var startIndex: Int { 0 }
    var endIndex: Int { committed.count + pending.count }

    subscript(position: Int) -> Cue {
        var index = position
        for preview in pending {
            if preview.index == position { return preview.cue }
            if preview.index > position { break }
            index -= 1
        }
        return committed[index]
    }
}

struct TranscriptMatches: Equatable {
    let term: String
    let ids: [String]

    func selection(after previous: Self, focused: String?) -> String? {
        if term == previous.term, let focused, ids.contains(focused) { return focused }
        return ids.first
    }
}

struct Clip: Identifiable, Equatable {
    let url: URL
    let track: Track
    let frame: Int64
    var time: Double { Double(frame) / 16000 }
    var id: String { url.lastPathComponent }

    // Both recorders use a 44-byte PCM header. AVFoundation silently shortens a truncated file.
    func storedFrames() throws -> Int {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let header = try file.read(upToCount: 44), header.count == 44 else {
            throw RecognitionError.unreadableClip
        }
        let size = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self)) }
        guard size > 0, size.isMultiple(of: 2), try file.seekToEnd() == UInt64(size) + 44 else {
            throw RecognitionError.unreadableClip
        }
        return Int(size) / 2
    }

    func storedEnd() throws -> Double {
        time + Double(try storedFrames()) / 16000
    }

    init(folder: URL, track: Track, time: Double) {
        self.track = track
        frame = Int64((time * 16000).rounded())
        url = folder.appendingPathComponent("\(track.rawValue)-\(frame).wav")
    }

    init?(url: URL) {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")
        guard url.pathExtension == "wav", parts.count == 2,
              let source = Track(rawValue: String(parts[0])), let frame = Int64(parts[1]) else { return nil }
        self.url = url
        track = source
        self.frame = frame
    }
}

struct Meeting: Identifiable, Codable {
    var id = UUID()
    var created = Date()
    var title = Date().formatted(date: .abbreviated, time: .shortened)
    var project = ""
    var duration: Double = 0
    var finished = false
    var cues: [Cue] = []
    var summary = ""
    var endedAt: Date?
    var mediaRemovedAt: Date?
    var calendarLink: CalendarLink?
    var defaultTitle: String { created.formatted(date: .abbreviated, time: .shortened) }

    mutating func link(_ event: CalendarLink?) {
        if title == defaultTitle || title == calendarLink?.title {
            title = event?.title ?? defaultTitle
        }
        calendarLink = event
    }
    var preview: String?
    var hasNotes = false

    private enum CodingKeys: String, CodingKey {
        case id, created, title, project, duration, finished, cues, summary, endedAt, calendarLink, mediaRemovedAt
    }

    mutating func upsert(_ cue: Cue) {
        if let index = cues.lastIndex(where: { $0.id == cue.id }) {
            if cues[index].time == cue.time {
                cues[index] = cue
                if index == 0 { preview = cue.text }
                return
            }
            cues.remove(at: index)
        }
        cues.insert(cue, at: cues.insertionPoint(after: cue.time))
        preview = cues.first?.text
        if cue.track == nil { hasNotes = true }
    }

    func matchesMetadata(_ query: String) -> Bool {
        query.isEmpty || ([title, project, summary, calendarLink?.title ?? ""] + (calendarLink?.attendees ?? [])).contains { $0.localizedCaseInsensitiveContains(query) }
    }

    func markdown() -> String {
        let lines = cues.map { cue in
            "- [\(clock(cue.time))] **\(cue.label)** \(cue.text)" + (cue.translation.map { "  \n  " + $0 } ?? "")
        }
        return (["# " + title, summary] + lines).joined(separator: "\n\n")
    }

    func subtitles(vtt: Bool) -> String {
        let blocks = cues.filter { $0.track != nil }.enumerated().map { index, cue in
            let start = timestamp(cue.time, vtt: vtt)
            let end = timestamp(cue.end, vtt: vtt)
            let lines = [cue.text, cue.translation].compactMap { $0 }.map { text in
                text.split(whereSeparator: \.isNewline).joined(separator: " ")
            }
            return "\(index + 1)\n\(start) --> \(end)\n\(cue.label) · " + lines.joined(separator: "\n")
        }
        return (vtt ? "WEBVTT\n\n" : "") + blocks.joined(separator: "\n\n") + "\n"
    }
}

func clock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
}

private func timestamp(_ seconds: Double, vtt: Bool) -> String {
    let ms = Int((seconds * 1000).rounded())
    return clock(Double(ms / 1000)) + (vtt ? "." : ",") + String(format: "%03d", ms % 1000)
}

struct Library {
    let root: URL
    private let connection: Result<Catalog, Error>
    var catalog: Catalog { get throws { try connection.get() } }

    init(root: URL) {
        self.root = root
        connection = Result { try Catalog(root: root) }
    }

    static let local = Library(root: URL.applicationSupportDirectory.appending(path: "PersonalAgent/Meetings"))

    func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }

    func save(_ meeting: Meeting) throws {
        let dir = folder(meeting.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try catalog.save(meeting)
    }

    func mediaFiles(_ id: UUID, keys: [URLResourceKey]? = nil) throws -> [URL] {
        let directory = folder(id)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                           options: .skipsHiddenFiles)
    }

    func clips(_ id: UUID) throws -> [Clip] {
        try mediaFiles(id).compactMap(Clip.init(url:)).sorted { $0.time < $1.time }
    }

    func load() throws -> [Meeting] {
        return try catalog.meetings().map { header in
            var meeting = header
            if !meeting.finished {
                // Repeated mic toggles can close several short clips inside one system clip.
                let parts = try clips(meeting.id)
                for track in Track.allCases {
                    for clip in parts.reversed() where clip.track == track {
                        guard let end = try? clip.storedEnd() else { continue }
                        meeting.duration = max(meeting.duration, end)
                        break
                    }
                }
            }
            return meeting
        }.sorted { $0.created > $1.created }
    }
}

struct Timeline {
    private(set) var start: Double
    private var pausedAt: Double?
    private var activeSince: Double
    private var micSince: Double?
    var paused: Bool { pausedAt != nil }
    var muted: Bool { micSince == nil }

    init(now: Double) {
        start = now
        activeSince = now
        micSince = now
    }

    func position(_ timestamp: Double, track: Track) -> Double? {
        guard !paused, timestamp >= activeSince else { return nil }
        if track == .mic {
            guard let micSince, timestamp >= micSince else { return nil }
        }
        return timestamp - start
    }

    mutating func toggleMic(_ now: Double) {
        micSince = muted ? now : nil
    }

    func elapsed(_ now: Double) -> Double { max(0, (pausedAt ?? now) - start) }

    mutating func toggle(_ now: Double) {
        if let pausedAt {
            start += now - pausedAt
            activeSince = now
            self.pausedAt = nil
        } else {
            pausedAt = now
        }
    }
}
