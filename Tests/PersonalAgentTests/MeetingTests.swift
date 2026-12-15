import Foundation
import AVFoundation
import ScreenCaptureKit


func sandbox() throws -> Library {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return Library(root: root)
}

func interfaceOptions() {
    precondition(InterfaceLanguage.system.resolved(preferred: ["fr", "zh-Hant", "en-US"]) == .chinese)
    precondition(InterfaceLanguage.system.resolved(preferred: ["en-GB", "zh-Hans"]) == .english)
    precondition(InterfaceLanguage.english.resolved(preferred: ["zh-CN"]) == .english)
    precondition(Appearance.system.native == nil)
    precondition(Appearance.dark.native?.name == .darkAqua && Appearance.light.native?.name == .aqua)
    let cue = Cue(id: "test", time: 0, end: 1, track: .system, text: "原文", translation: "Original", speaker: "2")
    let meeting = Meeting(cues: [cue])
    Interface.shared.language = .english
    precondition(cue.label == "Speaker 2" && Track.mic.label == "Me")
    precondition(meeting.subtitles(vtt: true).contains("Speaker 2 · 原文\nOriginal"))
    precondition(RecordingError.microphone.localizedDescription.contains("microphone"))
    Interface.shared.language = .chinese
    precondition(cue.label == "发言人 2" && Track.mic.label == "我")
    precondition(meeting.subtitles(vtt: true).contains("发言人 2 · 原文\nOriginal"))
    print("PASS interface language and appearance, bilingual subtitle content preserved")
}

func recordingPermissionMessages() {
    let declined = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue)
    precondition(RecordingError.startMessage(declined).contains("屏幕与系统音频录制权限"))
    let other = NSError(domain: "test", code: declined.code, userInfo: [NSLocalizedDescriptionKey: "other"])
    precondition(RecordingError.startMessage(other) == "other")
    precondition(RecordingError.startMessage(RecordingError.microphone).contains("麦克风权限"))
    print("PASS synthetic permission errors preserve unrelated failures")
}

func pauseAndResume() {
    var t = Timeline(now: 100)
    precondition(CaptureClock.hostTime(.invalid, clock: nil) == nil)
    precondition(CaptureClock.hostTime(.indefinite, clock: CaptureClock.host) == nil)
    precondition(t.position(99.99, track: .system) == nil)
    t.toggle(103)
    precondition(t.elapsed(115) == 3)
    precondition(t.position(110, track: .mic) == nil)
    t.toggle(122)
    precondition(t.position(121.99, track: .system) == nil)
    precondition(t.elapsed(127) == 8)
    // A callback delivered late must stay aligned with the screen frame at capture time.
    let pts = CMTime(value: 125250, timescale: 1000)
    let captured = CaptureClock.hostTime(pts, clock: CaptureClock.host)!
    precondition(t.position(captured, track: .system) == 6.25)
    precondition(t.position(captured, track: .mic) == captured - t.start)
    t.toggleMic(128)
    precondition(t.position(129, track: .mic) == nil)
    precondition(t.position(129, track: .system) == 10)
    t.toggle(133)
    t.toggle(134)
    precondition(t.elapsed(135) == 15)
    precondition(t.position(135, track: .mic) == nil)
    t.toggleMic(136)
    precondition(t.position(135.99, track: .mic) == nil)
    precondition(t.position(136, track: .mic) == 16)
    print("PASS shared capture clock, delayed timestamps, pause and mic boundaries")
}

func searchAndSubtitles() {
    var m = Meeting()
    m.upsert(Cue(id: "a", time: 3601.456, end: 3602, track: .system, text: "Hello"))
    m.upsert(Cue(id: "b", time: 0, end: 0, track: nil, text: "笔记"))
    m.upsert(Cue(id: "a", time: 3601.456, end: 3602, track: .system, text: "讨论 Swift"))
    precondition(m.cues.map(\.id) == ["b", "a"])
    m.project = "Swift"
    precondition(m.matchesMetadata("swift"))
    precondition(m.subtitles(vtt: false) == "1\n01:00:01,456 --> 01:00:02,000\n系统 · 讨论 Swift\n")
    precondition(m.subtitles(vtt: true).hasPrefix("WEBVTT\n\n1\n01:00:01.456"))
    precondition(m.markdown().contains("笔记"))
    let draft = Cue(id: "draft", time: 3602, end: 3603, track: .mic, text: "preview")
    for index in 0..<8 {
        m.upsert(Cue(id: "note-\(index)", time: 3603, end: 3603, track: nil, text: "private"))
    }
    precondition((m.cues + [draft]).latestCaptions().map(\.id) == ["a", "draft"])
    m.cues[1].translation = "Discuss Swift"
    precondition(m.markdown().contains("Discuss Swift"))
    precondition(m.subtitles(vtt: true).contains("讨论 Swift\nDiscuss Swift"))
}

func recoverUnevenTracks() throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let live = Meeting()
    try db.save(live)
    let writer = SegmentWriter(folder: db.folder(live.id)) { _ in }
    // Two short mic intervals finish before the system track reaches its six-second boundary.
    for second in 0..<6 {
        let buffer = [Int16](repeating: 1234, count: 16000)
        try writer.append(buffer, to: .system, at: Double(second))
        if second == 1 || second == 3 {
            try writer.append(buffer, to: .mic, at: Double(second))
            try writer.flush(.mic)
        }
    }
    let recovered = try db.load()
    precondition(recovered.first?.duration == 6, "longest committed track ends at 6s")
    let missing = Meeting()
    try db.save(missing)
    try db.catalog.save(Cue(id: "note", time: 0, end: 0, track: nil, text: "保存的笔记"), in: missing.id)
    try FileManager.default.removeItem(at: db.folder(missing.id))
    let all = try db.load()
    let notes = try db.catalog.cues(missing.id)
    precondition(all.count == 2 && notes.first?.text == "保存的笔记")
    print("PASS interrupted dual-track recovery with repeated mic toggles and missing media directory")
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
    precondition(chunks.filter { !$0.final && $0.clip.track == .system }.count == 7)
    let mix = try await Playback.mix(clips).asset
    let duration = try await mix.load(.duration)
    let tracks = try await mix.loadTracks(withMediaType: .audio)
    precondition(tracks.count == 2)
    precondition(abs(duration.seconds - 8) < 0.001)
    let output = db.root.appending(path: "result.m4a")
    try await db.export(m, to: output)
    let length = try await AVURLAsset(url: output).load(.duration)
    precondition(abs(length.seconds - 8) < 0.1)
    let mp3 = db.root.appending(path: "result.mp3")
    try Data("previous".utf8).write(to: mp3)
    let encoder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LAME"]!)
    try await Playback.export(clips, to: mp3, encoder: encoder)
    let mp3Duration = try await AVURLAsset(url: mp3).load(.duration)
    precondition(abs(mp3Duration.seconds - 8) < 0.2, "mp3 duration \(mp3Duration.seconds)")
    let original = try Data(contentsOf: mp3)
    do {
        try await Playback.export(clips, to: mp3, encoder: db.root.appending(path: "missing-encoder"))
        preconditionFailure("unexpected MP3 encoder")
    } catch {
        let existing = try Data(contentsOf: mp3)
        precondition(existing == original)
    }
    print("PASS mixed MP3 and existing export preserved on failure")
    try await movieCheck(db, m.id, clips)
}

func speechSamples(_ url: URL) throws -> [Int16] {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
}

// Sample growing inputs at one-second intervals without sleeping between requests.
func dualTrackInference(_ dir: URL, _ engine: Whisper, _ mic: [Int16]) throws {
    let system = try speechSamples(dir.appending(path: "test-system.wav"))
    var config = engine
    config.language = "auto"
    let session = try WhisperSession(config)
    defer { session.close() }
    var times: [Int] = []
    for second in 0..<60 {
        let length = (second % 6 + 1) * 16000
        let start = ProcessInfo.processInfo.systemUptime
        for track in Track.allCases {
            let source = track == .mic ? mic : system
            var audio = Array(source.prefix(length))
            audio += Array(repeating: 0, count: length - audio.count)
            let clip = Clip(folder: dir, track: track, time: Double(second - second % 6))
            let final = length == 96000
            let cue = try session.recognize(AudioChunk(clip: clip, samples: audio, final: final))
            let expectedEnd = clip.time + Double(min(length, source.count)) / 16000
            precondition(cue.track == track && cue.time == clip.time && abs(cue.end - expectedEnd) <= 0.101)
            if final {
                precondition(cue.text.localizedCaseInsensitiveContains(track == .mic ? "meeting" : "budget"), cue.text)
            }
        }
        times.append(Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
    }
    let warm = times.dropFirst().sorted()
    print("PASS 60 synthetic seconds, 120 auto-language requests, 20 distinct-track finals")
    print("Whisper paired inference in ms: first \(times[0]), warm median \(warm[29]), p95 \(warm[56])")
}

func whisperSample() async throws {
    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build")
    let engine = Whisper(binary: dir.appending(path: "speech/agent-speech"),
                         model: dir.appending(path: "ggml-tiny.bin"), language: "en")
    guard engine.available else { print("SKIP Whisper (run scripts/build.sh first)"); return }
    let samples = try speechSamples(dir.appending(path: "test-speech.wav"))
    let session = try WhisperSession(engine)
    for n in 1...3 {
        let start = Date()
        let text = try session.transcribe(samples)
        precondition(text.localizedCaseInsensitiveContains("meeting"), text)
        print("Whisper request \(n): \(Int(Date().timeIntervalSince(start) * 1000)) ms")
    }
    session.close()
    if CommandLine.arguments.contains("--hour") {
        try dualTrackInference(dir, engine, samples)
        try spokenBoundary(dir, engine, samples)
    }
    var replies: [(Cue, Bool)] = []
    let previewReady = DispatchSemaphore(value: 0)
    let queue = CaptionQueue(whisper: engine) { result, final in
        replies.append((try! result.get(), final))
        if !final { previewReady.signal() }
    }
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let clip = Clip(folder: folder, track: .mic, time: 5)
    let final = AudioChunk(clip: clip, samples: samples, final: true)
    let silent = AudioChunk(clip: Clip(folder: folder, track: .system, time: 5),
                            samples: Array(repeating: 0, count: 16000), final: true)
    try final.wav().write(to: clip.url)
    try silent.wav().write(to: silent.clip.url)
    queue.submit(AudioChunk(clip: clip, samples: Array(samples.prefix(32000)), final: false))
    precondition(previewReady.wait(timeout: .now() + 20) == .success)
    queue.submit(final)
    queue.submit(silent)
    await queue.drain()
    precondition(replies.count == 3 && !replies[0].1 && replies[1].1)
    precondition(replies[0].0.id == replies[1].0.id && replies[1].0.time == 5)
    precondition(replies[1].0.text.localizedCaseInsensitiveContains("meeting"))
    precondition(replies[2].0.text.isEmpty && replies[2].0.track == .system)
    print("PASS resident Whisper, preview and disk-backed final, silent track")
    let lost = Clip(folder: folder, track: .system, time: 11)
    let partial = Clip(folder: folder, track: .mic, time: 11)
    try final.wav().write(to: lost.url)
    try final.wav().write(to: partial.url)
    let cloud = Cue(id: "cloud", time: 11.3, end: 12, track: .mic, text: "corrected")
    let note = Cue(id: "note", time: 11.3, end: 11.3, track: nil, text: "private")
    var added: [Cue] = []
    var last = 0.0
    for row in [replies[1].0, cloud, note] { try db.catalog.save(row, in: meeting.id) }
    try await OfflineCaptions.fill(meeting.id, library: db, whisper: engine) { cue, progress in
        if let cue { added.append(cue) }
        last = progress
    }
    precondition(last == 1 && added.count == 1 && added[0].id == lost.id)
    precondition(added[0].text.localizedCaseInsensitiveContains("meeting"))
    try db.catalog.save(added[0], in: meeting.id)
    let unavailable = Whisper(binary: folder.appending(path: "missing-worker"), model: engine.model)
    try await OfflineCaptions.fill(meeting.id, library: db, whisper: unavailable) { cue, _ in
        precondition(cue == nil)
    }
    print("PASS local repair skips covered audio and avoids loading Whisper for silence")
}

@main
struct Checks {
    static func main() async throws {
        signal(SIGPIPE, SIG_IGN)
        Interface.shared.language = .chinese
        if CommandLine.arguments.dropFirst().first == "--silent" {
            let destination = URL(fileURLWithPath: CommandLine.arguments.last!)
            if destination.deletingLastPathComponent().lastPathComponent == "flush" {
                _ = FileHandle.standardInput.readDataToEndOfFile()
            }
            try Data("partial".utf8).write(to: destination)
            sleep(4)
            return
        }
        if CommandLine.arguments.dropFirst().first?.hasSuffix("/mock-speech") == true {
            try mockSpeechWorker()
            return
        }
        if let first = CommandLine.arguments.dropFirst().first, ["-region", "-model", "-language", "-session"].contains(first) {
            syntheticCloudWorker()
            return
        }
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--interrupt-recording" {
            try await interruptSyntheticRecording(root: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--realtime" {
            try await realtimeCaptions(seconds: Int(CommandLine.arguments[2])!)
            return
        }
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--exchange" {
            let library = Library(root: URL(fileURLWithPath: CommandLine.arguments[2]))
            var record = try library.load().first!
            precondition(record.created.timeIntervalSince1970 == 1800000000 && record.title == "跨平台")
            precondition(record.calendarLink?.attendees == ["周明"] && record.calendarLink?.start == record.created)
            let lines = try library.catalog.cues(record.id)
            precondition(lines.first?.text == "Test note")
            let day = DailyReport.key(record.created)
            let report = try library.catalog.report(day: day)
            precondition(report?.projects.first?.text == "来自 Windows")
            try library.catalog.save(DailyReport(day: day, created: Date(),
                projects: [ProjectDay(name: "Alpha", meetings: [record.id], text: "日报 Swift")]))
            let history = try library.catalog.answers()
            let evidence = try history[0].resolve(in: library.catalog, meetings: [record])
            precondition(history[0].text == "来自 C# [1]" && evidence.first?.cue.id == "mic-0.wav")
            let mix = try await Playback.mix(library.clips(record.id)).asset
            let duration = try await mix.load(.duration)
            precondition(duration.seconds == 1)
            let writer = SegmentWriter(folder: library.folder(record.id)) { _ in }
            try writer.append(Array(repeating: 4096, count: 16000), to: .system, at: 0)
            try writer.flushAll()
            try library.catalog.save(Cue(id: "system-0.wav", time: 0.1, end: 0.5, track: .system, text: "测试",
                                         speakerName: "Taylor"), in: record.id)
            let found = try await Recall.retrieve("Taylor", meetings: [record], root: library.root)
            try library.catalog.save(SavedAnswer(question: "跨平台", text: "来自 Swift [1]", evidence: found))
            record.summary = "来自 Swift"
            try library.save(record)
            try library.catalog.save(Cue(id: "note", time: 0.5, end: 0.5, track: nil, text: "确认"), in: record.id)
            return
        }
        interfaceOptions()
        try await transcriptTableChecks()
        recordingPermissionMessages()
        pauseAndResume()
        try convertCaptureBuffers()
        try packetTimingChecks()
        try await audioInterruptionChecks()
        try idlePacketChecks()
        try speechBoundaryChecks()
        searchAndSubtitles()
        transcriptTimelineChecks()
        captionLayoutChecks()
        inputMeterChecks()
        try catalogChecks()
        try await speakerChecks()
        try await transcriptSelectionChecks()
        try await recallChecks()
        referenceChecks()
        try calendarChecks()
        try await dailyReportChecks()
        try await mediaStorageChecks()
        try recoverUnevenTracks()
        try await recoverKilledRecording()
        try await interruptionAndMix()
        try await quietTimeline()
        try await dualTrackPlayback()
        try await batchedAudioChecks()
        try await truncatedWAVChecks()
        try await exactMediaOffsets()
        try await cancelStalledEncoder()
        try await screenOnlyPlayback()
        try await damagedPlayback()
        try await playbackRequests()
        try await exportRequests()
        try await screenSegmentChecks()
        try await screenFailureChecks()
        print("PASS timeline, search, subtitles, recovery, audio mix and M4A")
        try await cloudPipelineChecks()
        try captionOutageChecks()
        try overlappingCaptionChecks()
        try await incompleteMinutesChecks()
        await translationQueueChecks()
        try await interruptedWhisper()
        try await repairWithDamagedWAV()
        try await cancelBusyRepair("stall-input")
        try await cancelBusyRepair("stall-reply")
        try await whisperSample()
        if CommandLine.arguments.contains("--hour") {
            try await hourOfAudio()
            try await largeLibraryChecks()
            try await bulkSpeakerChecks()
        }
    }
}

func convertCaptureBuffers() throws {
    let device = AudioCapture(folder: FileManager.default.temporaryDirectory, emit: { _ in },
                              failure: { _ in preconditionFailure() })
    let formats: [(rate: Int, channels: UInt32, frames: Int, blocks: Int, solo: Int?)] = [
        (48000, 1, 4800, 10, nil), (48000, 2, 4800, 10, nil),
        (48000, 2, 4800, 10, 0), (48000, 2, 4800, 10, 1),
        (44100, 1, 512, 500, nil), (48000, 2, 512, 500, nil), (16000, 1, 320, 50, nil)
    ]
    for (rate, channels, frames, blocks, solo) in formats {
        let source = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channels)!
        let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames))!
        input.frameLength = input.frameCapacity
        for channel in 0..<Int(channels) {
            for index in 0..<frames {
                input.floatChannelData![channel][index] = solo == nil || solo == channel ? Float(sin(Double(index) * 0.1)) * 0.4 : 0
            }
        }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: source.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        precondition(status == noErr)
        let attached = CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: input.audioBufferList)
        precondition(attached == noErr)
        var converted: [Int16] = []
        for _ in 0..<blocks {
            converted += try device.convert(sample!, for: channels == 1 ? .mic : .system)
        }
        FileHandle.standardError.write(Data("Converted \(rate) Hz \(channels) channels, \(converted.count) samples, peak \(converted.max() ?? 0)\n".utf8))
        precondition(abs(converted.count - frames * blocks * 16000 / rate) <= 2)
        // Exclude the filter transition when switching channels on the same converter.
        let peak = converted.suffix(converted.count / 2).max()!
        if solo != nil { precondition((6200...7100).contains(peak), "lost or unbalanced stereo channel") }
        else { precondition(peak > 12000) }
    }
    print("PASS left-only and right-only stereo downmix, format changes and fractional 44.1/48 kHz resampling")
}

func syntheticMovie(_ file: URL, width: Int, height: Int) async throws {
    let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width, AVVideoHeightKey: height
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
        sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    writer.add(input)
    precondition(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    for index in 0..<15 {
        var pixel: CVPixelBuffer?
        precondition(CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pixel) == kCVReturnSuccess)
        CVPixelBufferLockBaseAddress(pixel!, [])
        memset(CVPixelBufferGetBaseAddress(pixel!), 180, CVPixelBufferGetBytesPerRow(pixel!) * height)
        CVPixelBufferUnlockBaseAddress(pixel!, [])
        while !input.isReadyForMoreMediaData {
            if let error = writer.error { throw error }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(adaptor.append(pixel!, withPresentationTime: CMTime(value: Int64(index), timescale: 15)))
    }
    writer.endSession(atSourceTime: CMTime(seconds: 1, preferredTimescale: 15))
    input.markAsFinished()
    await writer.finishWriting()
    if let error = writer.error { throw error }
}

func movieCheck(_ db: Library, _ id: UUID, _ clips: [Clip]) async throws {
    precondition(ScreenRecorder.dimensions(CGSize(width: 3840, height: 2160), pixelsPerPoint: 1) == (1920, 1080))
    precondition(ScreenRecorder.dimensions(CGSize(width: 1000, height: 1000), pixelsPerPoint: 2) == (1080, 1080))
    let small = CGSize(width: 321, height: 181)
    precondition(ScreenRecorder.dimensions(small, pixelsPerPoint: 1) == (320, 180))
    precondition(ScreenRecorder.dimensions(small, pixelsPerPoint: 2) == (642, 362))
    try await syntheticMovie(db.folder(id).appending(path: "screen-1000.mp4"), width: 320, height: 180)
    try await syntheticMovie(db.folder(id).appending(path: "screen-5000.mp4"), width: 60, height: 120)
    try await syntheticMovie(db.folder(id).appending(path: "screen-6200.mp4"), width: 160, height: 90)
    let parts = try db.videos(id)
    precondition(parts.map(\.time) == [1, 5, 6.2])
    let composition = try await Playback.mix(clips, videos: parts.reversed()).asset
    let video = try await composition.loadTracks(withMediaType: .video)[0]
    let segments = try await video.load(.segments).filter { !$0.isEmpty }
    precondition(segments.map { $0.timeMapping.target.start.seconds } == [1, 5, 6.2])
    let movie = db.root.appending(path: "export.mp4")
    try await Playback.export(clips, to: movie, videos: parts)
    let output = AVURLAsset(url: movie)
    let duration = try await output.load(.duration)
    let audio = try await output.loadTracks(withMediaType: .audio)
    let frames = try await output.loadTracks(withMediaType: .video)
    precondition(!audio.isEmpty && !frames.isEmpty && abs(duration.seconds - 8) < 0.1)
    let generator = AVAssetImageGenerator(asset: output)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
    for time in [0.5, 1.5, 3.5, 5.5, 6.7, 7.5] {
        let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
        precondition(abs(frame.actualTime.seconds - time) <= 0.1)
        let context = CGContext(data: nil, width: 100, height: 10, bitsPerComponent: 8, bytesPerRow: 400,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(frame.image, in: CGRect(x: 0, y: 0, width: 100, height: 10))
        let levels = [12, 39, 50, 61, 88].map { x in Int(context.data!.load(fromByteOffset: 2000 + x * 4, as: UInt8.self)) }
        let lit = levels.map { $0 > 150 }
        let expected = time == 1.5 || time == 6.7 ? Array(repeating: true, count: 5)
            : [false, time == 5.5, time == 5.5, time == 5.5, false]
        precondition(lit == expected && levels.allSatisfy { $0 > 150 || $0 < 10 },
                     "frame at \(time) brightness \(levels), expected \(expected)")
    }
    print("PASS MP4 centered portrait and landscape clips, black gaps and 8s of audio")
}

// Accelerated media workload, independent of real-time device capture.
func hourOfAudio() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let frames = (0..<1600).map { Int16(sin(Double($0) * 0.3) * 4000) }
    let marks = [0, 60, 18000, 35999]
    let writer = SegmentWriter(folder: db.folder(meeting.id)) { _ in }
    let start = Date()
    var timeline = Timeline(now: 100000)
    for n in 0..<36000 {
        if n == 18000 {
            try writer.flushAll()
            timeline.toggle(101800)
            timeline.toggle(101860)
        }
        let ticks = 1000000 + n + (n >= 18000 ? 600 : 0)
        let pts = CMTime(value: Int64(ticks), timescale: 10)
        let captured = CaptureClock.hostTime(pts, clock: CaptureClock.host)!
        for track in Track.allCases {
            var samples = frames
            if let index = marks.firstIndex(of: n) {
                samples[0] = Int16(12000 + index) * (track == .mic ? 1 : -1)
            }
            try writer.append(samples, to: track, at: timeline.position(captured, track: track)!)
        }
    }
    try writer.flushAll()
    let clips = try db.clips(meeting.id)
    precondition(clips.count == 1200)
    let recovered = try db.load()
    precondition(recovered.first?.duration == 3600)
    let loadStart = Date()
    let mix = try await Playback.mix(clips).asset
    let duration = try await mix.load(.duration)
    precondition(abs(duration.seconds - 3600) < 0.001)
    let tracks = try await mix.loadTracks(withMediaType: .audio)
    precondition(tracks.count == 2)
    let composeTime = Date().timeIntervalSince(loadStart)
    for (index, tick) in marks.enumerated() {
        let frame = tick * 1600
        var found: [Int16] = []
        for track in tracks {
            let reader = try AVAssetReader(asset: mix)
            reader.timeRange = CMTimeRange(start: CMTime(value: Int64(max(0, frame - 320)), timescale: 16000),
                                           duration: CMTime(value: 640, timescale: 16000))
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            precondition(reader.startReading())
            while let sample = output.copyNextSampleBuffer() {
                // Segment boundaries can emit a marker. Output PTS follows the composition timeline.
                guard let block = sample.dataBuffer else { continue }
                let startFrame = Int((sample.outputPresentationTimeStamp.seconds * 16000).rounded())
                let offset = frame - startFrame
                guard offset >= 0, offset < sample.numSamples else { continue }
                var value: Int16 = 0
                let status = CMBlockBufferCopyDataBytes(block, atOffset: offset * 2, dataLength: 2, destination: &value)
                precondition(status == noErr)
                found.append(value)
            }
            if let error = reader.error { throw error }
        }
        let amplitude = Int16(12000 + index)
        precondition(found.sorted() == [-amplitude, amplitude], "expected marker at frame \(frame), found \(found)")
    }
    print("PASS sample-accurate seeks on both tracks at 0, 6, 1800 and 3599.9 seconds")
    print("PASS 1h synthetic audio: write + recover \(loadStart.timeIntervalSince(start))s, compose \(composeTime)s")

    try await hourPlayback(db)
    try await hourOfScreen(db, meeting.id, clips)

    let destination = db.root.appending(path: "hour.m4a")
    try Data("original".utf8).write(to: destination)
    let export = Task { try await db.export(meeting, to: destination) }
    func encoding() throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: db.root.path)
            .contains { $0.hasPrefix(".") && $0.hasSuffix(".m4a") }
    }
    let deadline = Date().addingTimeInterval(20)
    while try !encoding() {
        precondition(Date() < deadline, "no temporary audio output")
        try await Task.sleep(for: .milliseconds(10))
    }
    export.cancel()
    if case .success = await export.result { preconditionFailure("cancelled export committed") }
    let preserved = try Data(contentsOf: destination)
    let leftover = try encoding()
    precondition(!leftover && preserved == Data("original".utf8))
    print("PASS cancellation during 1h M4A encoding cleans up temporary output and preserves original")
}

@MainActor
func hourPlayback(_ db: Library) async throws {
    let store = Store(library: db)
    store.player.isMuted = true
    var maximumInterval = 0.0
    var timings = [Int]()
    for target in [1800.25, 3599.9, 5.999, 6.001, 0] {
        let start = CACurrentMediaTime()
        var previous = start
        store.scrub(to: target)
        // AVPlayer may complete an exact seek before the item reports ready.
        while store.loading || store.player.currentItem?.status == .unknown {
            try await Task.sleep(for: .milliseconds(10))
            let now = CACurrentMediaTime()
            maximumInterval = max(maximumInterval, now - previous)
            previous = now
            precondition(now - start < 30, "seek did not finish")
        }
        timings.append(Int((previous - start) * 1000))
        precondition(store.error.isEmpty && store.player.currentItem?.status == .readyToPlay,
                     store.player.currentItem?.error?.localizedDescription ?? store.error)
        precondition(abs(store.player.currentTime().seconds - target) <= 1.0 / 16000, "seek to \(target)")
        precondition(!store.playing && store.player.rate == 0)
    }
    print("PASS muted 1h AVPlayer seeks in ms \(timings), longest 10 ms main actor interval \(Int(maximumInterval * 1000)) ms")
    store.selected = nil
}

@MainActor
func playbackRequests() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let first = Meeting(duration: 24, finished: true)
    let second = Meeting(duration: 12, finished: true)
    for record in [first, second] {
        try db.save(record)
        let writer = SegmentWriter(folder: db.folder(record.id)) { _ in }
        for second in 0..<Int(record.duration) {
            try writer.append(Array(repeating: 0, count: 16000), to: .system, at: Double(second))
        }
        try writer.flushAll()
    }
    let movie = db.folder(first.id).appending(path: "screen-3000.mp4")
    try await syntheticMovie(movie, width: 960, height: 540)
    try Data("pending".utf8).write(to: db.folder(second.id).appending(path: "pending-1000.mp4"))
    let noMedia = Meeting(finished: true)
    try db.save(noMedia)
    let store = Store(library: db)
    store.player.isMuted = true
    for _ in 0..<200 where store.media == nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(store.current?.id == noMedia.id && store.media?.formats == PlaybackFiles.textFormats)
    for _ in 0..<10 {
        store.selected = second.id
        store.selected = first.id
    }
    for _ in 0..<200 where store.media == nil { try await Task.sleep(for: .milliseconds(10)) }
    let files = store.media!
    precondition(files.formats.contains("mp4") && files.videos.count == 1)
    let part = files.videos[0]
    precondition(part.time == 3 && store.player.currentItem == nil)
    precondition(part.url.resolvingSymlinksInPath().path == movie.resolvingSymlinksInPath().path)
    let preview = try await part.poster()
    precondition((799...800).contains(preview.width) && (449...450).contains(preview.height), "preview \(preview.width) x \(preview.height)")
    store.play(at: part.time)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(20)) }
    store.player.pause()
    precondition(store.hasVideo && (2.99...3.7).contains(store.player.currentTime().seconds))
    store.selected = second.id
    precondition(!store.hasVideo && store.media == nil && store.player.currentItem == nil)
    for _ in 0..<200 where store.media == nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(store.media?.formats == PlaybackFiles.textFormats + ["m4a", "mp3"])
    print("PASS media-aware exports, first screen poster, seek to video and fast meeting switching")
    let missing = AVPlayerItem(url: db.root.appending(path: "missing.wav"))
    store.installPlayback(missing)
    store.play()
    for _ in 0..<300 where store.player.currentItem != nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(missing.status == .failed && !store.error.isEmpty)
    precondition(!store.playing && !store.loading && store.player.currentItem == nil)
    store.error = ""
    store.scrub(to: 1)
    store.scrub(to: 2.5)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(20)) }
    precondition(!store.playing && store.player.rate == 0)
    precondition(abs(store.player.currentTime().seconds - 2.5) < 0.01)
    store.play()
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(20)) }
    store.scrub(to: 4)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(20)) }
    precondition(store.player.rate > 0 && (3.99...4.7).contains(store.player.currentTime().seconds))
    store.play()
    precondition(store.player.rate == 0)
    print("PASS player failure resets transport, paused scrubbing preserves silence and playing scrubbing resumes")
    store.play(at: 11.85)
    for _ in 0..<300 where store.loading || store.playing || store.player.currentTime().seconds < 12 {
        try await Task.sleep(for: .milliseconds(10))
    }
    precondition(!store.playing && store.player.rate == 0 && store.player.currentTime().seconds == 12)
    store.play()
    for _ in 0..<200 where store.loading { try await Task.sleep(for: .milliseconds(10)) }
    precondition(store.playing && store.player.rate > 0 && store.player.currentTime().seconds < 1)
    store.play()
    print("PASS playback ends with idle controls and restarts on the first click")
    store.elapsed = 3691.9
    precondition(store.recordingStatus == "录音中 · 01:01:31")
    store.paused = true
    store.muted = true
    precondition(store.recordingStatus == "已暂停 · 01:01:31 · 麦克风已关闭")
    store.paused = false
    store.muted = false
    store.selected = first.id
    store.play(at: 19)
    precondition(store.loading)
    store.selected = second.id
    store.play(at: 2)
    store.play(at: 4)
    store.play(at: 7.5)
    for _ in 0..<300 where store.loading {
        try await Task.sleep(for: .milliseconds(20))
    }
    precondition(!store.loading && store.error.isEmpty, store.error)
    store.player.pause()
    let duration = try await store.player.currentItem!.asset.load(.duration)
    let position = store.player.currentTime().seconds
    precondition(abs(duration.seconds - 12) < 0.01)
    precondition((7.49...8.2).contains(position), "seek ended at \(position)")
    store.selected = first.id
    store.play(at: 10)
    store.play()
    try await Task.sleep(for: .milliseconds(50))
    precondition(!store.loading && store.player.currentItem == nil && !store.playing)
    // Simulate an old playback request reaching AVPlayer after its item was removed.
    store.player.play()
    try await Task.sleep(for: .milliseconds(20))
    precondition(!store.playing && store.player.currentItem == nil)
    store.scrub(to: 3)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!store.playing && store.player.rate == 0 && abs(store.player.currentTime().seconds - 3) < 0.01)
    print("PASS rapid selection, coalesced seeks, cancellation and a late rate change with muted AVPlayer")
}

func referenceChecks() {
    let cues = [
        Cue(id: "note", time: 7.5, end: 7.5, track: nil, text: "标记"),
        Cue(id: "a", time: 3601.2, end: 3603, track: .mic, text: "确认"),
        Cue(id: "b", time: 3601.7, end: 3609, track: .system, text: "收到")
    ]
    let input = "决定 [01:00:01]。未知 [02:00:30]，笔记 [00:00:07]。"
    let summary = References.summary(input, cues: cues)
    precondition(String(summary.characters) == input)
    precondition(summary.runs.compactMap { $0.link?.lastPathComponent } == ["1", "0"])
    let answer = References.answer("已确认 [2][1]，不明 [0] [3] https://example.org", count: 2)
    precondition(answer.runs.compactMap { $0.link?.lastPathComponent } == ["1", "0"])
    print("PASS summary timestamps and source links resolve only to known local evidence")
}

func transcriptTimelineChecks() {
    var meeting = Meeting()
    let a = Cue(id: "a", time: 1, end: 12, track: .mic, text: "first")
    let b = Cue(id: "b", time: 1, end: 4, track: .system, text: "second")
    let note = Cue(id: "n", time: 2, end: 2, track: nil, text: "note")
    for cue in [a, note, b] { meeting.upsert(cue) }
    var translated = a
    translated.translation = "第一句"
    meeting.upsert(translated)
    precondition(meeting.cues == [translated, b, note])
    let initial = TranscriptMatches(term: "test", ids: [a.id, b.id])
    let refreshed = TranscriptMatches(term: "test", ids: [note.id, translated.id, b.id])
    precondition(initial.selection(after: initial, focused: nil) == a.id)
    precondition(refreshed.selection(after: initial, focused: b.id) == b.id)
    precondition(refreshed.selection(after: initial, focused: a.id) == a.id)
    precondition(initial.selection(after: refreshed, focused: note.id) == a.id)
    let next = TranscriptMatches(term: "different", ids: [a.id, b.id])
    precondition(next.selection(after: refreshed, focused: b.id) == a.id)
    precondition(TranscriptMatches(term: "", ids: []).selection(after: next, focused: a.id) == nil)
    print("PASS search focus across delayed captions, translations, corrections and a new query")
    precondition(meeting.cues.active(at: 0.9) == nil && meeting.cues.active(at: 1) == b)
    precondition(meeting.cues.active(at: 2) == b && meeting.cues.active(at: 4) == translated)
    precondition(meeting.cues.active(at: 12) == nil)
    let timeline = (0..<10000).map { i in
        Cue(id: String(i), time: Double(i), end: Double(i + 1), track: .mic, text: "sample")
    }
    let preview = Cue(id: "p", time: 9997.5, end: 9999, track: .system, text: "preview")
    let rows = timeline.withPreviews([preview])
    precondition(rows[9998] == preview && rows.count == 10001 && timeline.count == 10000)
    for i in stride(from: 0, to: 10000, by: 7) {
        precondition(timeline.active(at: Double(i))?.id == String(i))
        precondition(rows[i < 9998 ? i : i + 1] == timeline[i])
    }
    var early = preview
    early.id = "early"
    early.time = 0
    var late = preview
    late.id = "late"
    late.time = 2
    precondition(Array(meeting.cues.withPreviews([late, early])) == [early, translated, b, note, late])
    late.time = 1
    early.time = 1
    precondition(Array(meeting.cues.withPreviews([late, early])) == [translated, b, early, late, note])
    precondition(Array([Cue]().withPreviews([late, early])) == [early, late])
    precondition(Array(meeting.cues.withPreviews([])) == meeting.cues)
    print("PASS 10,000-cue timeline, preview ordering, simultaneous speakers and stable translation")
}

@MainActor
func exportRequests() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let store = Store(library: db)
    var meeting = Meeting()
    meeting.upsert(Cue(id: "1", time: 0.5, end: 2, track: .mic, text: "会议", translation: "Meeting"))
    let url = db.root.appending(path: "captions.VTT")
    try "existing".write(to: url, atomically: true, encoding: .utf8)
    store.beginExport(meeting, to: url)
    precondition(store.exporting == meeting.id)
    store.cancelExport()
    while store.exporting != nil { await Task.yield() }
    let original = try String(contentsOf: url, encoding: .utf8)
    precondition(original == "existing" && store.error.isEmpty)
    store.beginExport(meeting, to: url)
    while store.exporting != nil { await Task.yield() }
    let captions = try String(contentsOf: url, encoding: .utf8)
    precondition(captions == meeting.subtitles(vtt: true) && store.error.isEmpty)
    for ext in ["md", "srt"] {
        let file = db.root.appending(path: "record." + ext)
        try await db.export(meeting, to: file)
        let expected = ext == "md" ? meeting.markdown() : meeting.subtitles(vtt: false)
        let saved = try String(contentsOf: file, encoding: .utf8)
        precondition(saved == expected)
    }
    print("PASS cancelled export preserves destination and allows another bilingual export")

    meeting.upsert(Cue(id: "2", time: 2, end: 3, track: .system, text: "不写入旧文件"))
    try db.save(meeting)
    try db.catalog.save(meeting.cues[0], in: meeting.id)
    let closing = Store(library: db)
    precondition(closing.unfinishedWork.isEmpty)
    closing.beginExport(meeting, to: url)
    closing.summarize(meeting.id, options: CloudOptions(model: "", provider: .bedrock))
    precondition(closing.unfinishedWork == ["生成纪要", "导出"])
    await closing.prepareForQuit()
    let kept = try String(contentsOf: url, encoding: .utf8)
    precondition(closing.unfinishedWork.isEmpty && closing.error.isEmpty && kept == captions)
    print("PASS quit drains cancelled summary and export without replacing the existing file")
}

func quietTimeline() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting(duration: 9, finished: true)
    try db.save(meeting)
    let writer = SegmentWriter(folder: db.folder(meeting.id)) { _ in }
    for second in [2.0, 5.0] {
        try writer.append(Array(repeating: Int16(4096), count: 16000), to: .system, at: second)
    }
    try writer.flushAll()
    let clips = try db.clips(meeting.id)
    let timeline = try await Playback.mix(clips, duration: meeting.duration).asset
    let length = try await timeline.load(.duration)
    precondition(length.seconds == 9)
    let pcm = try await mixedPCM(timeline)
    precondition(pcm.count == 9 * 16000)
    for (frame, value) in pcm.enumerated() {
        let second = frame / 16000
        precondition(value == (second == 2 || second == 5 ? 4096 : 0))
    }
    let encoder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LAME"]!)
    for ext in ["m4a", "mp3", "mp4"] {
        let file = db.root.appending(path: "quiet." + ext)
        if ext == "mp4" { try await syntheticMovie(db.folder(meeting.id).appending(path: "screen-7000.mp4"), width: 160, height: 90) }
        if ext == "mp3" { try await Playback.export(clips, to: file, duration: meeting.duration, encoder: encoder) }
        else { try await db.export(meeting, to: file) }
        let duration = try await AVURLAsset(url: file).load(.duration)
        precondition(abs(duration.seconds - 9) < 0.2, "silent tail \(ext) \(duration.seconds)")
    }
    let original = try db.clips(meeting.id)
    precondition(original == clips)
    print("PASS 9s silent head, gap and tail, exact PCM and full M4A, MP3 and MP4 duration")
}

// The child reads three synthetic requests. In interruption mode it exits during the third reply.
func mockSpeechWorker() throws {
    let input = FileHandle.standardInput, output = FileHandle.standardOutput
    func stall() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
        try Data().write(to: folder.appending(path: "waiting"))
        sleep(4)
    }
    if CommandLine.arguments.last == "stall-input" { try stall(); return }
    for request in 1...3 {
        guard let header = try input.read(upToCount: 4), header.count == 4 else { return }
        let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        let samples = try input.read(upToCount: size)
        precondition(samples?.count == size)
        if CommandLine.arguments.last == "stall-reply" { try stall() }
        if request == 3 && CommandLine.arguments.last == "interrupt" { return }
        try output.write(contentsOf: Data([2, 0, 0, 0, 111, 107]))
    }
}

func interruptedWhisper() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let mic = Clip(folder: db.root, track: .mic, time: 0)
    let system = Clip(folder: db.root, track: .system, time: 0)
    let samples = [Int16](repeating: 1024, count: 160)
    try AudioChunk.wav(samples).write(to: system.url)
    for mode in ["missing", "interrupt"] {
        let worker = Whisper(binary: Bundle.main.executableURL!, model: URL(filePath: "mock-speech"), language: mode)
        var pending = Set<String>()
        var finals = [String]()
        var failures = [RecognitionError]()
        var drafts = 0
        let bothReady = DispatchSemaphore(value: 0)
        let queue = CaptionQueue(whisper: worker) { result, final in
            switch result {
            case .success(let cue):
                if final {
                    pending.remove(cue.id)
                    if !cue.text.isEmpty { finals.append(cue.id) }
                } else {
                    pending.insert(cue.id)
                    drafts += 1
                    if drafts == 2 { bothReady.signal() }
                }
            case .failure(let error): failures.append(error as! RecognitionError)
            }
        }
        queue.submit(AudioChunk(clip: mic, samples: samples, final: false))
        queue.submit(AudioChunk(clip: system, samples: samples, final: false))
        precondition(bothReady.wait(timeout: .now() + 5) == .success)
        if mode == "missing" { queue.submit(AudioChunk(clip: mic, samples: samples, final: true)) }
        queue.submit(AudioChunk(clip: system, samples: samples, final: true))
        await queue.drain()
        precondition(drafts == 2 && pending.isEmpty)
        precondition(failures == (mode == "missing" ? [.unreadableClip] : [.failed]))
        precondition(finals == (mode == "missing" ? [system.id] : []))
    }
    print("PASS missing WAV isolated from next caption and worker exit clears both previews")
    let engine = Whisper(binary: Bundle.main.executableURL!, model: URL(filePath: "mock-speech"))
    for finishSystem in [false, true] {
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var displayed: [Cue] = []
        let slow = CaptionQueue(whisper: engine) { result, _ in
            displayed.append(try! result.get())
            if displayed.count == 1 {
                started.signal()
                precondition(resume.wait(timeout: .now() + 3) == .success)
            }
        }
        slow.submit(AudioChunk(clip: mic, samples: samples, final: false))
        precondition(started.wait(timeout: .now() + 3) == .success)
        for tick in 2...12 {
            let pcm = [Int16](repeating: 4096, count: tick * 160)
            for clip in [mic, system] { slow.submit(AudioChunk(clip: clip, samples: pcm, final: false)) }
        }
        if finishSystem { slow.submit(AudioChunk(clip: system, samples: samples, final: true)) }
        resume.signal()
        await slow.drain()
        precondition(displayed.map(\.track) == [.mic, .mic, .system] && displayed.map(\.end) == [0.01, 0.12, finishSystem ? 0.01 : 0.12])
    }
    print("PASS slow local worker skips superseded previews and keeps the other track current")

    let session = try WhisperSession(engine)
    defer { session.close() }
    let quiet = [Int16](repeating: 250, count: 3200)
    let clip = Clip(folder: db.root, track: .mic, time: 5)
    let cue = try session.recognize(AudioChunk(clip: clip, samples: quiet + samples + quiet, final: true))
    precondition(cue.id == clip.id && cue.time == 5.1 && cue.end == 5.31 && cue.text == "ok")
    print("PASS local caption timing preserves 100 ms around the signal without changing the file ID")
}

@MainActor
func repairWithDamagedWAV() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let worker = Whisper(binary: Bundle.main.executableURL!, model: URL(filePath: "mock-speech"))
    let broken = Clip(folder: folder, track: .system, time: 1)
    try Data("truncated".utf8).write(to: broken.url)
    for second in [0.0, 2.0] {
        let clip = Clip(folder: folder, track: .mic, time: second)
        try AudioChunk.wav([Int16](repeating: 1024, count: 160)).write(to: clip.url)
    }
    var added: [Cue] = []
    var last = 0.0
    do {
        try await OfflineCaptions.fill(meeting.id, library: db, whisper: worker) { cue, progress in
            if let cue { added.append(cue) }
            last = progress
        }
        preconditionFailure("a damaged segment was not reported")
    } catch RecognitionError.partialRepair {}
    precondition(last == 1 && added.map(\.time) == [0, 2] && added.allSatisfy { $0.text == "ok" })
    print("PASS local repair continues after a damaged WAV and reports skipped audio at completion")
}

func spokenBoundary(_ dir: URL, _ engine: Whisper, _ first: [Int16]) throws {
    let second = try speechSamples(dir.appending(path: "test-system.wav"))
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    var parts: [Clip] = []
    let writer = SegmentWriter(folder: db.root) { if $0.final { parts.append($0.clip) } }
    // A fixed six-second cut loses the beginning of the second sentence in this sample.
    let audio = first + [Int16](repeating: 0, count: 80000 - first.count) + second
    for start in stride(from: 0, to: audio.count, by: 1600) {
        try writer.append(Array(audio[start..<min(audio.count, start + 1600)]), to: .mic, at: Double(start) / 16000)
    }
    try writer.flushAll()
    let session = try WhisperSession(engine)
    defer { session.close() }
    let results = try parts.map { try session.recognize($0.read()) }
    precondition(results.count == 2 && results[0].end < parts[1].time && parts[1].time < 5)
    precondition((4.9...5.1).contains(results[1].time), "second sentence starts at 5 seconds")
    precondition(results[0].text.localizedCaseInsensitiveContains("meeting") &&
                 results[1].text.localizedCaseInsensitiveContains("budget") &&
                 results[1].text.localizedCaseInsensitiveContains("review"), results.map(\.text).joined(separator: " | "))
    print("PASS real local Whisper keeps the second synthetic sentence across the six-second boundary")
}

@MainActor
func cancelBusyRepair(_ mode: String) async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting(finished: true)
    try db.save(meeting)
    let clip = Clip(folder: db.folder(meeting.id), track: .mic, time: 0)
    try AudioChunk.wav(Array(repeating: 1024, count: mode == "stall-input" ? 96000 : 160)).write(to: clip.url)
    let worker = Whisper(binary: Bundle.main.executableURL!, model: db.root.appending(path: "mock-speech"), language: mode)
    let waiting = db.root.appending(path: "waiting")
    let repair = Task {
        try await OfflineCaptions.fill(meeting.id, library: db, whisper: worker) { _, _ in
            preconditionFailure("published a cancelled repair")
        }
    }
    for _ in 0..<500 where !FileManager.default.fileExists(atPath: waiting.path) {
        try await Task.sleep(for: .milliseconds(10))
    }
    precondition(FileManager.default.fileExists(atPath: waiting.path))
    let start = ContinuousClock.now
    repair.cancel()
    do {
        try await repair.value
        preconditionFailure("expected repair cancellation")
    } catch is CancellationError {}
    let elapsed = start.duration(to: .now)
    precondition(elapsed < .seconds(2))
    print("PASS stop offline repair during \(mode) in \(elapsed)")
}
