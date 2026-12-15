import AVFoundation
import ScreenCaptureKit

private func syntheticFrame(_ level: Int32 = 160) -> CVPixelBuffer {
    var image: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA,
                                     [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
    precondition(status == kCVReturnSuccess)
    CVPixelBufferLockBaseAddress(image!, [])
    memset(CVPixelBufferGetBaseAddress(image!), level, CVPixelBufferGetBytesPerRow(image!) * 180)
    CVPixelBufferUnlockBaseAddress(image!, [])
    return image!
}

func screenSegmentChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(root: root)
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let segments = ScreenSegments(folder: folder) { error in preconditionFailure(error.localizedDescription) }
    let image = syntheticFrame()
    for t in [2.5, 2.6, 18.0, 29.0, 32.5, 32.7, 35.0] {
        try segments.append(image, at: t)
        try await Task.sleep(for: .milliseconds(10))
    }
    let visible = try db.videos(meeting.id)
    precondition(!visible.contains { $0.time == 32.5 })
    await withCheckedContinuation { done in
        segments.finish(at: 40) { done.resume() }
    }
    try Data("unfinished".utf8).write(to: folder.appending(path: "pending-41000.mp4"))
    let parts = try db.videos(meeting.id)
    precondition(parts.map(\.time) == [2.5, 32.5])
    for (part, seconds) in zip(parts, [30.0, 7.5]) {
        let asset = AVURLAsset(url: part.url)
        let duration = try await asset.load(.duration)
        precondition(abs(duration.seconds - seconds) < 0.01, "duration \(duration.seconds) expected \(seconds)")
    }
    print("PASS segmented H.264, delayed first frame, static tail and partial-file isolation")

    let still = Meeting()
    try db.save(still)
    let slides = ScreenSegments(folder: db.folder(still.id)) { error in preconditionFailure(error.localizedDescription) }
    try slides.checkpoint(at: 0)
    try slides.append(image, at: 1)
    for second in 2..<75 {
        try slides.checkpoint(at: Double(second))
    }
    await withCheckedContinuation { done in
        slides.finish(at: 75) { done.resume() }
    }
    let saved = try db.videos(still.id)
    precondition(saved.map(\.time) == [1, 31, 61])
    for (part, seconds) in zip(saved, [30.0, 30.0, 14.0]) {
        let asset = AVURLAsset(url: part.url)
        let duration = try await asset.load(.duration)
        precondition(abs(duration.seconds - seconds) < 0.01, "static clip duration \(duration.seconds)")
        let generator = AVAssetImageGenerator(asset: asset)
        let frame = try await generator.image(at: CMTime(seconds: seconds - 1, preferredTimescale: 600))
        precondition(frame.image.width == 320 && frame.image.height == 180)
    }
    print("PASS 74s static screen with one input frame checkpoints to three decodable MP4s")

    let interrupted = Meeting()
    try db.save(interrupted)
    let screen = ScreenSegments(folder: db.folder(interrupted.id)) { error in
        preconditionFailure(error.localizedDescription)
    }
    try screen.append(image, at: 1, status: .started)
    try screen.append(nil, at: 2, status: .idle)
    try screen.append(nil, at: 3, status: .blank)
    try screen.append(image, at: 2.9) // Late callback from before the blank screen.
    try screen.checkpoint(at: 33)
    try screen.append(image, at: 35)
    try screen.append(nil, at: 36, status: .suspended)
    try screen.checkpoint(at: 66)
    try screen.append(image, at: 70)
    try screen.append(nil, at: 72, status: .stopped)
    await withCheckedContinuation { done in
        screen.finish(at: 80) { done.resume() }
    }
    let spans = try db.videos(interrupted.id)
    precondition(spans.map(\.time) == [1, 35, 70])
    for (span, seconds) in zip(spans, [2.0, 1.0, 2.0]) {
        let duration = try await AVURLAsset(url: span.url).load(.duration)
        precondition(abs(duration.seconds - seconds) < 0.01, "unexpected frozen screen at \(span.time)")
    }
    print("PASS idle slides retained, blank and suspended screens close clips without stale checkpoints")
}

// Only the synthetic worker exits abruptly. Keep the database and unfinished writers open.
func interruptSyntheticRecording(root: URL) async throws {
    let db = Library(root: root)
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let audio = SegmentWriter(folder: folder) { _ in }
    let screen = ScreenSegments(folder: folder) { error in preconditionFailure(error.localizedDescription) }
    try screen.append(syntheticFrame(), at: 0)
    for second in 0..<33 {
        for track in Track.allCases {
            let signal = [Int16](repeating: track == .mic ? 500 : 1000, count: 16000)
            try audio.append(signal, to: track, at: Double(second))
        }
    }
    try screen.checkpoint(at: 30)
    for _ in 0..<500 {
        if try !db.videos(meeting.id).isEmpty { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try db.catalog.save(Cue(id: "caption", time: 21, end: 22, track: .system, text: "预算审批"), in: meeting.id)
    try db.catalog.save(Cue(id: "note", time: 29, end: 29, track: nil, text: "确认"), in: meeting.id)
    withExtendedLifetime((db, audio, screen)) { _ = raise(SIGKILL) }
}

func recoverKilledRecording() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let child = Process()
    child.executableURL = Bundle.main.executableURL
    child.arguments = ["--interrupt-recording", root.path]
    let status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
        child.terminationHandler = { worker in
            precondition(worker.terminationReason == .uncaughtSignal)
            continuation.resume(returning: worker.terminationStatus)
        }
        do { try child.run() } catch { continuation.resume(throwing: error) }
    }
    precondition(status == SIGKILL)
    let db = Library(root: root)
    let meeting = try db.load().first!
    precondition(!meeting.finished && meeting.duration == 30)
    let clips = try db.clips(meeting.id)
    for track in Track.allCases {
        precondition(clips.filter { $0.track == track }.map(\.time) == [0, 6, 12, 18, 24])
    }
    let mix = try await Playback.mix(clips).asset
    let duration = try await mix.load(.duration)
    precondition(duration.seconds == 30)
    let videos = try db.videos(meeting.id)
    precondition(videos.count == 1 && videos[0].time == 0)
    let frames = AVAssetImageGenerator(asset: AVURLAsset(url: videos[0].url))
    let frame = try await frames.image(at: CMTime(value: 29, timescale: 1))
    precondition(frame.image.width == 320)
    let cues = try db.catalog.cues(meeting.id)
    let hits = try db.catalog.search("预算审批")
    precondition(cues.map(\.id) == ["caption", "note"] && hits.first?.cue.id == "caption")
    print("PASS abrupt worker exit preserves committed dual-track WAVs, H.264, notes and searchable captions")
}

@MainActor
func screenOnlyPlayback() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    try await syntheticMovie(folder.appending(path: "screen-2000.mp4"), width: 320, height: 180)
    try Data("partial".utf8).write(to: folder.appending(path: "pending-3000.mp4"))
    let store = Store(library: db)
    store.player.isMuted = true
    store.scrub(to: 2.25)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(20)) }
    precondition(store.error.isEmpty, store.error)
    precondition(store.hasVideo && store.media?.formats == PlaybackFiles.textFormats + ["mp4"])
    precondition(store.current?.duration == 3 && abs(store.player.currentTime().seconds - 2.25) < 0.01)
    var saved = store.current!
    saved.duration = 5
    saved.finished = true
    let output = db.root.appending(path: "slides.mp4")
    try await db.export(saved, to: output)
    let movie = AVURLAsset(url: output)
    let length = try await movie.load(.duration)
    precondition(abs(length.seconds - 5) < 0.1, "screen-only duration \(length.seconds)")
    let generator = AVAssetImageGenerator(asset: movie)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
    for seconds in [1.0, 2.5, 4.0] {
        let frame = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        let pixel = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        pixel.draw(frame.image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let level = pixel.data!.load(as: UInt8.self)
        precondition(seconds == 2.5 ? level > 150 : level < 10, "unexpected pixel at \(seconds): \(level)")
    }
    let original = try db.clips(meeting.id)
    precondition(original.isEmpty)
    print("PASS screen-only recovery, muted seek and MP4 with black head and tail without source WAVs")
}

@MainActor
func damagedPlayback() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let writer = SegmentWriter(folder: folder) { _ in }
    for second in 0..<3 {
        for track in Track.allCases {
            try writer.append(Array(repeating: 512, count: 16000), to: track, at: Double(second))
        }
        try writer.flushAll()
    }
    let damaged = Data("truncated".utf8)
    try damaged.write(to: Clip(folder: folder, track: .system, time: 1).url)
    try damaged.write(to: folder.appending(path: "screen-1000.mp4"))
    let movie = folder.appending(path: "screen-4000.mp4")
    try await syntheticMovie(movie, width: 320, height: 180)
    try damaged.write(to: folder.appending(path: "screen-5000.mp4"))

    let store = Store(library: db)
    store.player.isMuted = true
    store.scrub(to: 4.5)
    for _ in 0..<300 where store.loading { try await Task.sleep(for: .milliseconds(20)) }
    precondition(store.error.contains("跳过 3 个") && store.hasVideo, store.error)
    precondition(store.current?.duration == 5 && abs(store.player.currentTime().seconds - 4.5) < 0.01)
    let asset = store.player.currentItem!.asset
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    var starts = [[Double]]()
    for track in tracks {
        let segments = try await track.load(.segments)
        starts.append(segments.filter { !$0.isEmpty && $0.timeMapping.target.duration.seconds > 0.01 }
            .map { $0.timeMapping.target.start.seconds })
    }
    precondition(starts.contains([0, 1, 2]) && starts.contains([0, 2]), "unexpected audio timeline: \(starts)")
    let destination = db.root.appending(path: "saved.mp4")
    try Data("original".utf8).write(to: destination)
    do {
        try await db.export(store.current!, to: destination)
        preconditionFailure("partial export replaced an existing file")
    } catch RecordingError.incompleteExport {}
    let saved = try String(contentsOf: destination, encoding: .utf8)
    precondition(saved == "original")

    let clips = try db.clips(meeting.id)
    let badVideo = VideoPart(url: folder.appending(path: "screen-1000.mp4"))!
    let audio = try await Playback.mix(clips, videos: [badVideo], duration: 5)
    precondition(audio.layout == nil && audio.skipped == 2)
    do {
        _ = try await Playback.mix([Clip(folder: folder, track: .system, time: 1)], videos: [badVideo], duration: 5)
        preconditionFailure("silence alone must not count as recovered media")
    } catch RecordingError.unreadableMedia {}
    print("PASS partial playback keeps intact tracks, timestamps and prior export after damaged WAV and MP4")
}

@MainActor
func screenFailureChecks() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let store = Store(library: db)
    store.liveID = UUID()
    let id = store.liveID
    var old: ScreenRecorder!
    store.videoBusy = true
    await store.startScreenRecorder { recorder in
        old = recorder
        recorder.report(RecordingError.video)
        for _ in 0..<100 where !recorder.failed { try await Task.sleep(for: .milliseconds(5)) }
    }
    precondition(store.video == nil && !store.videoBusy && store.error == RecordingError.video.localizedDescription)

    store.error = ""
    store.videoBusy = true
    await store.startScreenRecorder { _ in }
    let active = store.video!
    old.report(RecordingError.display)
    await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
    precondition(store.video === active && !store.videoBusy && store.error.isEmpty)
    active.report(RecordingError.video)
    for _ in 0..<100 where store.video != nil || store.videoBusy { try await Task.sleep(for: .milliseconds(5)) }
    precondition(store.video == nil && !store.videoBusy && store.liveID == id && store.error == RecordingError.video.localizedDescription)
    print("PASS early screen failure, stale callback after restart and audio session retained")
}

func exactMediaOffsets() async throws {
    let db = try sandbox()
    defer { try? FileManager.default.removeItem(at: db.root) }
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    // Converting 1001 ticks to seconds and truncating back to ticks produces 1000.
    let clip = Clip(folder: folder, track: .mic, time: 1001.0 / 16000)
    try AudioChunk.wav(Array(repeating: 12000, count: 1600)).write(to: clip.url)
    try await syntheticMovie(folder.appending(path: "screen-1001.mp4"), width: 320, height: 180)
    let playback = try await Playback.mix(db.clips(meeting.id), videos: db.videos(meeting.id))
    for (type, scale) in [(AVMediaType.audio, CMTimeScale(16000)), (.video, 1000)] {
        let track = try await playback.asset.loadTracks(withMediaType: type).first!
        let segment = try await track.load(.segments).first { !$0.isEmpty }!
        precondition(segment.timeMapping.target.start == CMTime(value: 1001, timescale: scale))
    }
    print("PASS WAV and MP4 retain exact integer start positions after filename round trip")
}

func hourOfScreen(_ db: Library, _ id: UUID, _ clips: [Clip]) async throws {
    let folder = db.folder(id)
    let images = [syntheticFrame(40), syntheticFrame(210)]
    let interval = 30.0008
    for index in 0..<120 {
        let screen = ScreenSegments(folder: folder) { error in preconditionFailure(error.localizedDescription) }
        try screen.append(images[index % 2], at: Double(index) * interval)
        // The first half simulates older containers whose rounded duration overruns the next start.
        let tail = index < 60 ? 0.001 : 0
        let end = min(3600, Double(index + 1) * interval + tail)
        await withCheckedContinuation { done in screen.finish(at: end) { done.resume() } }
    }
    let videos = try db.videos(id)
    let playback = try await Playback.mix(clips, videos: videos, duration: 3600)
    let video = try await playback.asset.loadTracks(withMediaType: .video).first!
    let spans = try await video.load(.segments)
    precondition(spans.count == 120 && !spans.contains(where: \.isEmpty))
    for (index, span) in spans.enumerated() {
        let delta = abs(span.timeMapping.target.start.seconds - Double(index) * interval)
        precondition(delta <= 0.000501, "segment \(index) drifted by \(delta)s")
    }
    let duration = try await playback.asset.load(.duration)
    precondition(duration.seconds == 3600)
    let generator = AVAssetImageGenerator(asset: playback.asset)
    generator.videoComposition = playback.layout
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 15)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 15)
    for tick in [2, 26997, 27004, 53998] {
        let time = CMTime(value: Int64(tick), timescale: 15)
        let frame = try await generator.image(at: time)
        let pixel = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        pixel.draw(frame.image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let level = Int(pixel.data!.load(as: UInt8.self))
        let expected = Int(time.seconds / interval) % 2 == 0 ? 40 : 210
        precondition(abs(level - expected) < 20, "tick \(tick) expected \(expected) got \(level)")
    }
    print("PASS 1h dual audio and 120 fractional H.264 clips, no gaps, frame placement within 0.5 ms")
}
