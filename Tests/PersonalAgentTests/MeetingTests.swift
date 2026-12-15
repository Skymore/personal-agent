import Foundation
import AVFoundation


private func sandbox() throws -> Library {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return Library(root: root)
}

func pauseAndResume() {
    var t = Timeline(now: 100)
    t.toggle(103)
    precondition(t.elapsed(115) == 3)
    t.toggle(122)
    precondition(t.elapsed(127) == 8)
    t.toggle(133)
    t.toggle(134)
    precondition(t.elapsed(135) == 15)
}

func searchAndSubtitles() {
    var m = Meeting()
    m.upsert(Cue(id: "a", time: 3601.456, end: 3602, track: .system, text: "Hello"))
    m.upsert(Cue(id: "b", time: 0, end: 0, track: nil, text: "笔记"))
    m.upsert(Cue(id: "a", time: 3601.456, end: 3602, track: .system, text: "讨论 Swift"))
    precondition(m.cues.map(\.id) == ["b", "a"])
    precondition(m.matches("swift"))
    precondition(m.matches("讨论"))
    precondition(!m.matches("Hello"))
    precondition(m.subtitles(vtt: false) == "1\n01:00:01,456 --> 01:00:02,000\n系统 · 讨论 Swift\n")
    precondition(m.subtitles(vtt: true).hasPrefix("WEBVTT\n\n1\n01:00:01.456"))
    precondition(m.markdown().contains("笔记"))
}

func interruptionAndMix() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let m = Meeting()
    try db.save(m)
    var chunks: [AudioChunk] = []
    let writer = SegmentWriter(folder: db.folder(m.id)) { chunks.append($0) }
    let signal = (0..<16000).map { Int16(sin(Double($0) * 0.13) * 3000) }
    for second in 0..<8 {
        try writer.append(signal, to: .system, at: Double(second))
        if second < 2 || second >= 5 { try writer.append(signal, to: .mic, at: Double(second)) }
        if second == 1 { try writer.flush(.mic) }
    }
    let recovered = try db.load().first!
    precondition(recovered.duration == 6)
    precondition(!recovered.finished)
    try writer.flushAll()
    let clips = try db.clips(m.id)
    precondition(clips.count == 4)
    precondition(clips.filter { $0.track == .mic }.map(\.time) == [0, 5])
    precondition(chunks.filter { !$0.final && $0.clip.track == .system }.count == 3)
    let mix = try await Playback.mix(clips)
    let duration = try await mix.load(.duration)
    let tracks = try await mix.loadTracks(withMediaType: .audio)
    precondition(tracks.count == 2)
    precondition(abs(duration.seconds - 8) < 0.001)
    let output = db.root.appending(path: "result.m4a")
    try await Playback.export(clips, to: output)
    let length = try await AVURLAsset(url: output).load(.duration)
    precondition(abs(length.seconds - 8) < 0.1)
}

func whisperSample() throws {
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build")
    let engine = Whisper(binary: dir.appending(path: "whisper-build/bin/whisper-cli"),
                         model: dir.appending(path: "ggml-tiny.bin"))
    guard engine.available else { print("SKIP Whisper (run scripts/build.sh first)"); return }
    let text = try engine.transcribe(dir.appending(path: "whisper.cpp/samples/jfk.wav"))
    precondition(text.contains("country"))
    print("PASS Whisper")
}

@main
struct Checks {
    static func main() async throws {
        pauseAndResume()
        searchAndSubtitles()
        try await interruptionAndMix()
        print("PASS timeline, search, subtitles, recovery, audio mix and M4A")
        try whisperSample()
    }
}
