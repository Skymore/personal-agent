import AVFoundation
import QuartzCore

struct Whisper {
    let binary: URL
    let model: URL
    var language = "auto"

    static var bundled: Whisper {
        let dir = Bundle.main.resourceURL!
        return Whisper(binary: Bundle.main.executableURL!.deletingLastPathComponent().appending(path: "agent-speech"),
                       model: dir.appending(path: "ggml-tiny.bin"),
                       language: UserDefaults.standard.string(forKey: "language") ?? "auto")
    }

    var available: Bool {
        FileManager.default.isExecutableFile(atPath: binary.path) && FileManager.default.fileExists(atPath: model.path)
    }
}

enum RecognitionError: LocalizedError {
    case failed
    var errorDescription: String? { "Whisper 识别失败，录音继续保存。" }
}

// The caption queue is the only client. Requests and replies are both length-prefixed.
final class WhisperSession {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(_ config: Whisper) throws {
        process.executableURL = config.binary
        process.arguments = [config.model.path, config.language]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func transcribe(_ samples: [Int16]) throws -> String {
        let bytes = UInt32(samples.count * 2).littleEndian
        let writer = input.fileHandleForWriting
        try withUnsafeBytes(of: bytes) { try writer.write(contentsOf: Data($0)) }
        try samples.withUnsafeBytes { try writer.write(contentsOf: Data($0)) }
        let header = try read(4)
        let count = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let text = try read(Int(UInt32(littleEndian: count)))
        return String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func read(_ count: Int) throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            guard let bytes = try output.fileHandleForReading.read(upToCount: count - buffer.count),
                  !bytes.isEmpty else { throw RecognitionError.failed }
            buffer.append(bytes)
        }
        return buffer
    }

    func recognize(_ chunk: AudioChunk) throws -> Cue {
        let voiced = chunk.samples.contains { abs(Int($0)) > 250 }
        let text = voiced ? try transcribe(chunk.samples) : ""
        return Cue(id: chunk.clip.id, time: chunk.clip.time, end: chunk.end, track: chunk.clip.track, text: text)
    }

    func close() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }
}

extension Clip {
    func read() throws -> AudioChunk {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw RecordingError.format }
        try file.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
        return AudioChunk(clip: self, samples: samples, final: true)
    }
}

// All mutable state and results are confined to the serial worker queue.
final class CaptionQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "agent.whisper", qos: .userInitiated)
    private let previews = DispatchSemaphore(value: 2)
    private var session: WhisperSession?
    private let deliver: (Result<Cue, Error>, Bool) -> Void

    init(whisper: Whisper = .bundled, deliver: @escaping (Result<Cue, Error>, Bool) -> Void) {
        self.deliver = deliver
        queue.async { [self] in
            do { session = try WhisperSession(whisper) }
            catch { deliver(.failure(RecognitionError.failed), true) }
        }
    }

    func submit(_ chunk: AudioChunk) {
        // Finals are already on disk. Retain only their file references if inference falls behind.
        let clip = chunk.clip
        let preview = chunk.final ? nil : chunk
        if preview != nil && previews.wait(timeout: .now()) != .success { return }
        let submitted = CACurrentMediaTime()
        queue.async { [self] in
            defer { if preview != nil { previews.signal() } }
            guard let session else { return }
            if preview != nil && CACurrentMediaTime() - submitted > 1.5 { return }
            do {
                let cue = try session.recognize(preview ?? clip.read())
                deliver(.success(cue), preview == nil)
            } catch {
                session.close()
                self.session = nil
                deliver(.failure(RecognitionError.failed), preview == nil)
            }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                session?.close()
                session = nil
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

// Never replace a corrected or cloud-generated cue. Partially covered clips are left intact.
enum OfflineCaptions {
    static func fill(_ clips: [Clip], existing: [Cue], whisper: Whisper,
                     progress: @MainActor (Cue?, Double) -> Void) async throws {
        guard !clips.isEmpty else { throw RecordingError.empty }
        let session = try WhisperSession(whisper)
        defer { session.close() }
        let ids = Set(existing.map(\.id))
        let spoken = existing.filter { $0.track != nil }
        for (index, clip) in clips.enumerated() {
            try Task.checkCancellation()
            var result: Cue?
            if !ids.contains(clip.id) {
                let chunk = try clip.read()
                if !spoken.contains(where: { $0.track == clip.track && $0.end > clip.time && $0.time < chunk.end }) {
                    let cue = try session.recognize(chunk)
                    if !cue.text.isEmpty { result = cue }
                }
            }
            try Task.checkCancellation()
            if result != nil || index % 10 == 0 || index + 1 == clips.count {
                await progress(result, Double(index + 1) / Double(clips.count))
            }
        }
    }
}
