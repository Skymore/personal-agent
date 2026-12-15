import AVFoundation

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
}
