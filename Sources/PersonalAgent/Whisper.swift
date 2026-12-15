import Foundation
import QuartzCore

struct Whisper {
    let binary: URL
    let model: URL
    var language = "auto"

    static var bundled: Whisper {
        let dir = Bundle.main.resourceURL!
        return Whisper(binary: Bundle.main.executableURL!.deletingLastPathComponent().appending(path: "whisper-cli"),
                       model: dir.appending(path: "ggml-tiny.bin"),
                       language: UserDefaults.standard.string(forKey: "language") ?? "auto")
    }

    var available: Bool {
        FileManager.default.isExecutableFile(atPath: binary.path) && FileManager.default.fileExists(atPath: model.path)
    }

    func transcribe(_ url: URL) throws -> String {
        let tool = Process()
        tool.executableURL = binary
        tool.arguments = ["-m", model.path, "-f", url.path, "-l", language, "-nt", "-np", "-bs", "1", "-bo", "1"]
        let pipe = Pipe()
        tool.standardOutput = pipe
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw RecognitionError.failed }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum RecognitionError: LocalizedError {
    case failed
    var errorDescription: String? { "Whisper 识别失败，录音继续保存。" }
}

final class CaptionQueue {
    private let queue = DispatchQueue(label: "agent.whisper", qos: .userInitiated)
    private let whisper = Whisper.bundled
    private let deliver: (Result<Cue, Error>, Bool) -> Void

    init(deliver: @escaping (Result<Cue, Error>, Bool) -> Void) {
        self.deliver = deliver
    }

    func submit(_ chunk: AudioChunk) {
        guard whisper.available else { return }
        let submitted = CACurrentMediaTime()
        queue.async { [self] in
            if !chunk.final && CACurrentMediaTime() - submitted > 1.5 { return }
            do {
                var text = ""
                if chunk.samples.contains(where: { abs(Int($0)) > 250 }) {
                    let url = chunk.final ? chunk.clip.url : FileManager.default.temporaryDirectory
                        .appending(path: UUID().uuidString + ".wav")
                    if !chunk.final { try chunk.wav().write(to: url) }
                    defer { if !chunk.final { try? FileManager.default.removeItem(at: url) } }
                    text = try whisper.transcribe(url)
                }
                let cue = Cue(id: chunk.clip.id, time: chunk.clip.time, end: chunk.end,
                              track: chunk.clip.track, text: text)
                deliver(.success(cue), chunk.final)
            } catch { deliver(.failure(error), chunk.final) }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in queue.async { DispatchQueue.main.async { continuation.resume() } } }
    }
}
