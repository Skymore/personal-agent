import AVFoundation
import QuartzCore
import os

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
    case failed, unreadableClip, partialRepair
    var errorDescription: String? {
        switch self {
        case .failed: return ui("Whisper 识别失败，录音继续保存。", "Whisper transcription failed. Recording continues.")
        case .partialRepair: return ui("已跳过无法读取的音频分段，其他分段的字幕补全已完成。", "Skipped unreadable segments. Other captions are complete.")
        case .unreadableClip: return ui("无法读取一个音频分段，已跳过该段字幕。", "Skipped captions for an unreadable audio segment.")
        }
    }
}

// The caption queue is the only client. Requests and replies are both length-prefixed.
final class WhisperSession {
    private let process = Process()
    private let exited = DispatchSemaphore(value: 0)
    private let input = Pipe()
    private let output = Pipe()

    init(_ config: Whisper) throws {
        process.executableURL = config.binary
        process.arguments = [config.model.path, config.language]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // Reading disk-backed finals can resume on another thread after reporting progress.
        process.terminationHandler = { [exited] _ in exited.signal() }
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
        var cue = Cue(id: chunk.clip.id, time: chunk.clip.time, end: chunk.end, track: chunk.clip.track, text: "")
        guard let first = chunk.samples.firstIndex(where: AudioChunk.audible),
              let last = chunk.samples.lastIndex(where: AudioChunk.audible) else { return cue }
        // Keep the full signal for inference. Limit quiet margins on the displayed timeline to 100 ms.
        cue.time += Double(max(0, first - 1600)) / 16000
        cue.end = chunk.clip.time + Double(min(chunk.samples.count, last + 1 + 1600)) / 16000
        cue.text = try transcribe(chunk.samples)
        return cue
    }

    func recognizeForRepair(_ chunk: AudioChunk) async throws -> Cue {
        // A stopped repair must unblock both a full input pipe and a pending reply.
        try await withTaskCancellationHandler {
            do { return try recognize(chunk) }
            catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { [process] in
            if process.isRunning { process.terminate() }
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        exited.wait()
    }
}

extension Clip {
    func read() throws -> AudioChunk {
        let count = try storedFrames()
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000)
        else { throw RecordingError.format }
        // A single read can return fewer frames than requested, even for an uncompressed WAV.
        var samples: [Int16] = []
        samples.reserveCapacity(count)
        while samples.count < count {
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { throw RecognitionError.unreadableClip }
            samples.append(contentsOf: UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
        }
        return AudioChunk(clip: self, samples: samples, final: true)
    }
}

// All mutable state and results are confined to the serial worker queue.
final class CaptionQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "agent.whisper", qos: .userInitiated)
    private let previews = OSAllocatedUnfairLock(initialState: [Track: (chunk: AudioChunk, queued: Double)]())
    private var session: WhisperSession?
    private var partials: [Track: Cue] = [:]
    private let deliver: (Result<Cue, Error>, Bool) -> Void

    init(whisper: Whisper = .bundled, deliver: @escaping (Result<Cue, Error>, Bool) -> Void) {
        self.deliver = deliver
        queue.async { [self] in
            do { session = try WhisperSession(whisper) }
            catch { deliver(.failure(RecognitionError.failed), true) }
        }
    }

    func submit(_ chunk: AudioChunk) {
        let clip = chunk.clip
        let final = chunk.final
        if final {
            // A complete WAV supersedes any draft still waiting for inference.
            previews.withLock { pending in
                if pending[clip.track]?.chunk.clip == clip { pending[clip.track] = nil }
            }
        } else {
            let replaced = previews.withLock { pending in
                let previous = pending.updateValue((chunk, CACurrentMediaTime()), forKey: clip.track)
                return previous?.chunk.clip == clip
            }
            if replaced { return }
        }
        queue.async { [self] in
            guard let session else { return }
            let input: AudioChunk
            do {
                if final {
                    input = try clip.read()
                } else {
                    let latest: (AudioChunk, Double)? = previews.withLock { pending in
                        guard pending[clip.track]?.chunk.clip == clip else { return nil }
                        return pending.removeValue(forKey: clip.track)
                    }
                    guard let (draft, queued) = latest, CACurrentMediaTime() - queued <= 1.5 else { return }
                    input = draft
                }
            } catch {
                clearPreview(clip.track)
                deliver(.failure(RecognitionError.unreadableClip), true)
                return
            }
            do {
                let cue = try session.recognize(input)
                partials[clip.track] = input.final || cue.text.isEmpty ? nil : cue
                deliver(.success(cue), input.final)
            } catch {
                for track in Track.allCases { clearPreview(track) }
                session.close()
                self.session = nil
                deliver(.failure(RecognitionError.failed), true)
            }
        }
    }

    private func clearPreview(_ track: Track) {
        guard var pending = partials.removeValue(forKey: track) else { return }
        pending.text = ""
        deliver(.success(pending), true)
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
    static func fill(_ id: UUID, library: Library, whisper: Whisper,
                     progress: @MainActor (Cue?, Double) -> Void) async throws {
        try Task.checkCancellation()
        let clips = try library.clips(id)
        guard !clips.isEmpty else { throw RecordingError.empty }
        let existing = try await Catalog.transcript(id, root: library.root)
        let ids = Set(existing.map(\.id))
        let spoken = Dictionary(grouping: existing, by: \.track)
        var cursors: [Track: Int] = [:]
        var skipped = false
        var session: WhisperSession?
        defer { session?.close() }
        for (index, clip) in clips.enumerated() {
            try Task.checkCancellation()
            var result: Cue?
            if !ids.contains(clip.id) {
                // Both lists are in time order. Only inspect each earlier cue once.
                let rows = spoken[clip.track] ?? []
                var cursor = cursors[clip.track, default: 0]
                while cursor < rows.count && rows[cursor].end <= clip.time { cursor += 1 }
                cursors[clip.track] = cursor
                var chunk: AudioChunk?
                do {
                    if try cursor == rows.count || rows[cursor].time >= clip.storedEnd() {
                        chunk = try clip.read()
                    }
                } catch { skipped = true }
                if let chunk, chunk.voiced {
                    if session == nil { session = try WhisperSession(whisper) }
                    if let cue = try await session?.recognizeForRepair(chunk), !cue.text.isEmpty { result = cue }
                }
            }
            try Task.checkCancellation()
            if result != nil || index % 10 == 0 || index + 1 == clips.count {
                await progress(result, Double(index + 1) / Double(clips.count))
            }
        }
        if skipped { throw RecognitionError.partialRepair }
    }
}
