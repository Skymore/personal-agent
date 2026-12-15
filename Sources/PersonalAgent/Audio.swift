import AVFoundation
import ScreenCaptureKit
import os

enum CaptureClock {
    static let host = CMClockGetHostTimeClock()
    static var now: Double { CMClockGetTime(host).seconds }

    static func hostTime(_ timestamp: CMTime, clock: CMClock?) -> Double? {
        guard timestamp.isNumeric else { return nil }
        let converted = CMSyncConvertTime(timestamp, from: clock ?? host, to: host)
        return converted.isNumeric ? converted.seconds : nil
    }
}

struct AudioChunk {
    let clip: Clip
    let samples: [Int16]
    let final: Bool
    static func audible(_ sample: Int16) -> Bool { sample.magnitude > 250 }
    var voiced: Bool { samples.contains(where: Self.audible) }
    var end: Double { clip.time + Double(samples.count) / 16000 }

    func wav() -> Data { Self.wav(samples) }

    static func wav(_ samples: [Int16]) -> Data {
        let length = UInt32(samples.count * 2)
        var data = Data()
        func word<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        word(length + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        word(UInt32(16))
        word(UInt16(1))
        word(UInt16(1))
        word(UInt32(16000))
        word(UInt32(32000))
        word(UInt16(2))
        word(UInt16(16))
        data.append(contentsOf: "data".utf8)
        word(length)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

// Access only on the capture queue. Close both tracks at pause boundaries.
final class SegmentWriter {
    let folder: URL
    let emit: (AudioChunk) -> Void
    private var buffers: [Track: [Int16]] = [:]
    private var starts: [Track: Int] = [:]
    private var nextPreview: [Track: Int] = [:]
    private var voiceEnd: [Track: Int] = [:]

    init(folder: URL, emit: @escaping (AudioChunk) -> Void) {
        self.folder = folder
        self.emit = emit
    }

    // Use one sample clock for the WAV, local captions and Transcribe.
    @discardableResult
    func append(_ audio: [Int16], to track: Track, at time: Double) throws -> (samples: [Int16], time: Double)? {
        guard !audio.isEmpty else { return nil }
        var frame = Int((time * 16000).rounded())
        var samples = audio
        if let start = starts[track] {
            let expected = start + (buffers[track]?.count ?? 0)
            let gap = frame - expected
            if gap > 4000 {
                try flush(track)
            } else {
                // Ignore sub-millisecond conversion jitter. Compare to the running end so it cannot accumulate.
                if gap >= 16 {
                    samples = Array(repeating: 0, count: gap) + audio
                } else if gap <= -16 {
                    guard audio.count > -gap else { return nil }
                    samples = Array(audio.dropFirst(-gap))
                }
                frame = expected
            }
        }
        let last = samples.lastIndex(where: AudioChunk.audible)
        // Keep new speech out of a mostly silent segment approaching its six-second limit.
        if last != nil, voiceEnd[track] == nil, (buffers[track]?.count ?? 0) >= 32000 {
            try flush(track)
        }
        if starts[track] == nil { starts[track] = frame }
        buffers[track, default: []].append(contentsOf: samples)
        let count = buffers[track]!.count
        if let last {
            // Start after 400 ms of context, then refresh every 300 ms while speech continues.
            if nextPreview[track] == nil {
                nextPreview[track] = count - samples.count + (voiceEnd[track] == nil ? 6400 : 4800)
            }
            voiceEnd[track] = count - samples.count + last + 1
        }
        // Prefer a 600 ms pause to cutting the next sentence in half.
        let pause = count >= 32000 && count - (voiceEnd[track] ?? count) >= 9600
        if count >= 96000 || pause {
            try flush(track)
            starts[track] = frame + samples.count
        } else if let due = nextPreview[track], count >= due {
            emit(chunk(track, final: false))
            nextPreview[track] = nil
        }
        return (samples, Double(frame) / 16000)
    }

    private func chunk(_ track: Track, final: Bool) -> AudioChunk {
        let clip = Clip(folder: folder, track: track, time: Double(starts[track]!) / 16000)
        return AudioChunk(clip: clip, samples: buffers[track]!, final: final)
    }

    func flush(_ track: Track) throws {
        if let buffer = buffers[track], !buffer.isEmpty {
            let part = chunk(track, final: true)
            try part.wav().write(to: part.clip.url, options: .atomic)
            buffers[track] = []
            nextPreview[track] = nil
            voiceEnd[track] = nil
            emit(part)
        }
        starts[track] = nil
    }

    // A loopback device can stop delivering packets entirely while the output is silent.
    func idleTracks(at time: Double) -> [Track] {
        Track.allCases.filter { track in
            guard let start = starts[track] else { return false }
            let end = start + (buffers[track]?.count ?? 0)
            return time - Double(end) / 16000 >= AudioMeters.idleInterval
        }
    }

    func flushAll() throws {
        for track in Track.allCases { try flush(track) }
    }
}

enum RecordingError: LocalizedError {
    case microphone, disconnected, display, format, empty, noVideo, video, unreadableMedia, incompleteExport
    static func startMessage(_ error: Error) -> String {
        if (error as? SCStreamError)?.code == .userDeclined {
            return ui("无法记录系统声音。请在「设置 → 通用 → 录制权限」中检查屏幕与系统音频录制权限。", "Can’t record system audio. Check Screen & System Audio Recording under Settings → General → Recording Permissions.")
        }
        return error.localizedDescription
    }

    var errorDescription: String? {
        switch self {
        case .microphone: return ui("请在「设置 → 通用 → 录制权限」中检查麦克风权限。", "Check microphone access under Settings → General → Recording Permissions.")
        case .disconnected: return ui("所选麦克风未连接，请在通用设置中重新选择。", "The selected microphone is disconnected. Choose another in General settings.")
        case .display: return ui("未找到可采集的显示器，请检查屏幕与系统音频录制权限。", "No display available. Check Screen & System Audio Recording permissions.")
        case .format: return ui("无法转换音频格式。", "Can’t convert the audio format.")
        case .video: return ui("视频编码失败，音轨继续单独保存。", "Video encoding failed. Audio recording continues.")
        case .noVideo: return ui("这条记录没有录屏。", "This meeting has no screen recording.")
        case .unreadableMedia: return ui("这条记录的音视频分段均无法读取。", "None of the media segments could be read.")
        case .incompleteExport: return ui("部分音视频分段无法读取，已停止导出。原有文件未改动。", "Export stopped because some media segments are unreadable. Existing files are unchanged.")
        case .empty: return ui("这条记录没有可播放的音频。", "No playable audio in this meeting.")
        }
    }
}

enum InputLevel: Equatable {
    case waiting, paused, muted, signal(Int)

    var label: String {
        switch self {
        case .waiting: return ui("等待音频数据", "Waiting for audio")
        case .paused: return ui("已暂停", "Paused")
        case .muted: return ui("已关闭", "Off")
        case .signal(0): return ui("静音", "Silent")
        case .signal(let value): return ui("音量 \(value) / 6", "Level \(value) of 6")
        }
    }
}

final class AudioMeters {
    static let idleInterval = 1.5

    private struct Peak {
        let time: Double
        let level: Double

        func decayed(at now: Double) -> Double { max(0, level - max(0, now - time) * 12) }
    }

    private let peaks = OSAllocatedUnfairLock(initialState: [Track: Peak]())

    func record(_ samples: [Int16], track: Track, at time: Double) {
        guard !samples.isEmpty else { return }
        let peak = samples.reduce(UInt16(0)) { max($0, $1.magnitude) }
        // Six 10 dB steps above -60 dBFS. Neither the UI nor the meter retains PCM.
        let level = max(0, 6 + 2 * log10(Double(max(1, peak)) / 32768))
        peaks.withLock { peaks in
            let previous = peaks[track]?.decayed(at: time) ?? 0
            peaks[track] = Peak(time: time, level: max(previous, level))
        }
    }

    func reset(_ track: Track) { peaks.withLock { $0[track] = nil } }

    func reading(_ track: Track, at now: Double, paused: Bool, muted: Bool) -> InputLevel {
        if paused { return .paused }
        if muted && track == .mic { return .muted }
        guard let peak = peaks.withLock({ $0[track] }), now - peak.time < Self.idleInterval else { return .waiting }
        return .signal(Int(ceil(peak.decayed(at: now))))
    }
}

final class AudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let meters = AudioMeters()
    private let queue = DispatchQueue(label: "agent.capture", qos: .userInitiated)
    private let writer: SegmentWriter
    private let streams: [Track: SpeechStream]
    private var stream: SCStream?
    private var idleTimer: DispatchSourceTimer?
    private var converters: [Track: AVAudioConverter] = [:]
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
    private let timeline = OSAllocatedUnfairLock(initialState: Timeline(now: 0))
    private var accepting = false
    private let failure: (Error) -> Void
    var elapsed: Double { timeline.withLock { $0.elapsed(CaptureClock.now) } }
    var origin: Double { timeline.withLock { $0.start } }

    init(folder: URL, streams: [Track: SpeechStream] = [:], emit: @escaping (AudioChunk) -> Void, failure: @escaping (Error) -> Void) {
        self.streams = streams
        self.writer = SegmentWriter(folder: folder, emit: emit)
        self.failure = failure
    }

    func start() async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw RecordingError.microphone }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let display = content.displays.first else { throw RecordingError.display }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.captureMicrophone = true
        if let id = UserDefaults.standard.string(forKey: "microphoneID"), !id.isEmpty {
            guard AVCaptureDevice(uniqueID: id)?.isConnected == true else { throw RecordingError.disconnected }
            config.microphoneCaptureDeviceID = id
        }
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
        self.stream = stream
        try await stream.startCapture()
        queue.sync {
            timeline.withLock { $0 = Timeline(now: CaptureClock.now) }
            accepting = true
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + AudioMeters.idleInterval, repeating: .milliseconds(250), leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            guard let self, self.accepting else { return }
            self.flushOnQueue(self.writer.idleTracks(at: self.elapsed))
        }
        idleTimer = timer
        timer.resume()
    }

    func reconnectCaptions(_ tracks: [Track]) {
        queue.async { [self] in
            guard accepting else { return }
            for track in tracks { streams[track]?.reconnect() }
        }
    }

    func togglePause(at time: Double) {
        let paused = timeline.withLock { $0.toggle(time); return $0.paused }
        if paused { flush(Track.allCases) }
    }

    func toggleMic() {
        let muted = timeline.withLock { $0.toggleMic(CaptureClock.now); return $0.muted }
        if muted { flush([.mic]) }
    }

    // Keep disk writes behind in-flight samples and off the UI thread.
    private func flush(_ tracks: [Track]) {
        queue.async { [self] in flushOnQueue(tracks) }
    }

    private func flushOnQueue(_ tracks: [Track]) {
        do {
            for track in tracks {
                meters.reset(track)
                streams[track]?.close()
                converters[track] = nil
                try writer.flush(track)
            }
        } catch {
            accepting = false
            failure(error)
        }
    }

    func stop(at time: Double) async throws -> Double {
        idleTimer?.cancel()
        idleTimer = nil
        let duration = timeline.withLock { $0.elapsed(time) }
        queue.sync {
            accepting = false
            streams.values.forEach { $0.close() }
        }
        try? await stream?.stopCapture()
        stream = nil
        try queue.sync { try writer.flushAll() }
        return duration
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { failure(error) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard accepting, sample.isValid, sample.numSamples > 0,
              let timestamp = CaptureClock.hostTime(sample.presentationTimeStamp, clock: stream.synchronizationClock)
        else { return }
        let track: Track = type == .microphone ? .mic : .system
        guard let time = timeline.withLock({ $0.position(timestamp, track: track) }) else { return }
        do {
            let audio = try convert(sample, for: track)
            guard let packet = try writer.append(audio, to: track, at: time) else { return }
            meters.record(audio, track: track, at: CaptureClock.now)
            streams[track]?.append(packet.samples, at: packet.time)
        } catch {
            accepting = false
            failure(error)
        }
    }

    func convert(_ sample: CMSampleBuffer, for track: Track) throws -> [Int16] {
        guard let description = sample.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let source = AVAudioFormat(streamDescription: asbd),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(sample.numSamples))
        else { throw RecordingError.format }
        input.frameLength = input.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(sample.numSamples),
                into: input.mutableAudioBufferList) == noErr else { throw RecordingError.format }
        if converters[track]?.inputFormat != source {
            converters[track] = AVAudioConverter(from: source, to: format)
            // Without downmixing, mono conversion keeps only the first input channel.
            converters[track]?.downmix = source.channelCount > 1
            converters[track]?.primeMethod = .none
        }
        let capacity = AVAudioFrameCount(ceil(Double(sample.numSamples) * 16000 / source.sampleRate))
        guard let converter = converters[track], let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
        else { throw RecordingError.format }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            state.pointee = supplied ? .noDataNow : .haveData
            if supplied { return nil }
            supplied = true
            return input
        }
        if let error { throw error }
        guard status != .error, let data = output.int16ChannelData else { throw RecordingError.format }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }
}
