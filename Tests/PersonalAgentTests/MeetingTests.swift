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
        try convertCaptureBuffers()
        searchAndSubtitles()
        try await interruptionAndMix()
        print("PASS timeline, search, subtitles, recovery, audio mix and M4A")
        try whisperSample()
    }
}

func convertCaptureBuffers() throws {
    let device = AudioCapture(folder: FileManager.default.temporaryDirectory, emit: { _ in },
                              failure: { _ in preconditionFailure() })
    for channels: UInt32 in [1, 2] {
        let source = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: channels)!
        let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4800)!
        input.frameLength = 4800
        for channel in 0..<Int(channels) {
            for index in 0..<4800 {
                input.floatChannelData![channel][index] = Float(sin(Double(index) * 0.1)) * 0.4
            }
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: source.formatDescription,
            sampleCount: 4800, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        precondition(status == noErr)
        let attached = CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: input.audioBufferList)
        precondition(attached == noErr)
        var converted: [Int16] = []
        for _ in 0..<10 {
            converted += try device.convert(sample!, for: channels == 1 ? .mic : .system)
        }
        FileHandle.standardError.write(Data("Converted \(channels) channels, \(converted.count) samples, peak \(converted.max() ?? 0)\n".utf8))
        precondition(abs(converted.count - 16000) < 100)
        precondition(converted.max()! > 5000)
    }
    print("PASS stereo and mono 48 kHz to 16 kHz capture conversion")
}
