import AVFoundation
import ScreenCaptureKit

func screenSegmentChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = Library(root: root)
    let meeting = Meeting()
    try db.save(meeting)
    let folder = db.folder(meeting.id)
    let segments = ScreenSegments(folder: folder) { error in preconditionFailure(error.localizedDescription) }
    var image: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA,
                                     [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
    precondition(status == kCVReturnSuccess)
    CVPixelBufferLockBaseAddress(image!, [])
    memset(CVPixelBufferGetBaseAddress(image!), 160, CVPixelBufferGetBytesPerRow(image!) * 180)
    CVPixelBufferUnlockBaseAddress(image!, [])
    for t in [2.5, 2.6, 18.0, 29.0, 32.5, 32.7, 35.0] {
        try segments.append(image!, at: t)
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
    try slides.append(image!, at: 1)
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
