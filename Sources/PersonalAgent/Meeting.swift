import Foundation

enum Track: String, Codable, CaseIterable {
    case mic, system
    var label: String { self == .mic ? "我" : "系统" }
}

struct Cue: Identifiable, Codable, Equatable {
    var id: String
    var time: Double
    var end: Double
    var track: Track?
    var text: String
    var translation: String?
    var speaker: String?
    var label: String {
        if track == .system, let speaker { return "发言人 " + speaker }
        return track?.label ?? "笔记"
    }
}

struct Clip: Identifiable, Equatable {
    let url: URL
    let track: Track
    let time: Double
    var id: String { url.lastPathComponent }

    init(folder: URL, track: Track, time: Double) {
        self.track = track
        self.time = time
        url = folder.appendingPathComponent("\(track.rawValue)-\(Int((time * 16000).rounded())).wav")
    }

    init?(url: URL) {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-")
        guard url.pathExtension == "wav", parts.count == 2,
              let source = Track(rawValue: String(parts[0])), let frame = Int(parts[1]) else { return nil }
        self.url = url
        track = source
        time = Double(frame) / 16000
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

    mutating func upsert(_ cue: Cue) {
        cues.removeAll { $0.id == cue.id }
        cues.insert(cue, at: cues.firstIndex { $0.time > cue.time } ?? cues.count)
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [title, project, summary].contains { $0.localizedCaseInsensitiveContains(query) }
            || cues.contains { $0.text.localizedCaseInsensitiveContains(query) }
    }

    func markdown() -> String {
        let lines = cues.map { "- [\(clock($0.time))] **\($0.label)** \($0.text)" }
        return (["# " + title, summary] + lines).joined(separator: "\n\n")
    }

    func subtitles(vtt: Bool) -> String {
        let blocks = cues.filter { $0.track != nil }.enumerated().map { index, cue in
            let start = timestamp(cue.time, vtt: vtt)
            let end = timestamp(cue.end, vtt: vtt)
            return "\(index + 1)\n\(start) --> \(end)\n\(cue.label) · \(cue.text)"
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
    static let local = Library(root: URL.applicationSupportDirectory.appending(path: "PersonalAgent/Meetings"))

    func folder(_ id: UUID) -> URL { root.appending(path: id.uuidString, directoryHint: .isDirectory) }

    func save(_ meeting: Meeting) throws {
        let dir = folder(meeting.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(meeting).write(to: dir.appending(path: "record.json"), options: .atomic)
    }

    func clips(_ id: UUID) throws -> [Clip] {
        try FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)
            .compactMap(Clip.init(url:)).sorted { $0.time < $1.time }
    }

    func load() throws -> [Meeting] {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .map { dir in
                let data = try Data(contentsOf: dir.appending(path: "record.json"))
                var meeting = try JSONDecoder().decode(Meeting.self, from: data)
                if !meeting.finished {
                    for clip in try clips(meeting.id).suffix(2) {
                        let bytes = try clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 44
                        meeting.duration = max(meeting.duration, clip.time + Double(bytes - 44) / 32000)
                    }
                }
                return meeting
            }.sorted { $0.created > $1.created }
    }
}

struct Timeline {
    private var start: Double
    private var pausedAt: Double?
    var paused: Bool { pausedAt != nil }
    init(now: Double) { start = now }

    func elapsed(_ now: Double) -> Double { max(0, (pausedAt ?? now) - start) }

    mutating func toggle(_ now: Double) {
        if let pausedAt {
            start += now - pausedAt
            self.pausedAt = nil
        } else {
            pausedAt = now
        }
    }
}
