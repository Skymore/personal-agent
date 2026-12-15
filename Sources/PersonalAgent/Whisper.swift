import Foundation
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

    func close() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }
}

// All mutable state and results are confined to the serial worker queue.
final class CaptionQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "agent.whisper", qos: .userInitiated)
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
        let submitted = CACurrentMediaTime()
        queue.async { [self] in
            guard let session else { return }
            if !chunk.final && CACurrentMediaTime() - submitted > 1.5 { return }
            do {
                var text = ""
                if chunk.samples.contains(where: { abs(Int($0)) > 250 }) {
                    text = try session.transcribe(chunk.samples)
                }
                let cue = Cue(id: chunk.clip.id, time: chunk.clip.time, end: chunk.end,
                              track: chunk.clip.track, text: text)
                deliver(.success(cue), chunk.final)
            } catch {
                session.close()
                self.session = nil
                deliver(.failure(RecognitionError.failed), chunk.final)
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
