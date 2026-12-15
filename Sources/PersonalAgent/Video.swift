import AVFoundation
import ScreenCaptureKit
import SwiftUI

struct VideoPart: Identifiable {
    let url: URL
    let milliseconds: Int64
    var time: Double { Double(milliseconds) / 1000 }
    var id: String { url.lastPathComponent }
    init?(url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "mp4", name.hasPrefix("screen-"),
              let ms = Int64(name.dropFirst(7)) else { return nil }
        self.url = url
        milliseconds = ms
    }
}

extension Library {
    func videos(_ id: UUID) throws -> [VideoPart] {
        try mediaFiles(id).compactMap(VideoPart.init(url:)).sorted { $0.time < $1.time }
    }
}

struct SourceChoice: Identifiable {
    let id: String
    let title: String
    let filter: SCContentFilter
    let display: Bool

    static func available() async throws -> [SourceChoice] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let pid = ProcessInfo.processInfo.processIdentifier
        let excluded = content.applications.filter { $0.processID == pid }
        var sources = content.displays.enumerated().map { index, screen in
            SourceChoice(id: "d\(screen.displayID)", title: ui("显示器 \(index + 1) · \(screen.width) × \(screen.height)", "Display \(index + 1) · \(screen.width) × \(screen.height)"),
                         filter: SCContentFilter(display: screen, excludingApplications: excluded, exceptingWindows: []),
                         display: true)
        }
        for window in content.windows {
            guard let app = window.owningApplication, app.processID != pid, window.windowLayer == 0,
                  window.frame.width > 64, window.frame.height > 64 else { continue }
            sources.append(SourceChoice(id: "w\(window.windowID)",
                title: app.applicationName + " · " + (window.title ?? ""),
                filter: SCContentFilter(desktopIndependentWindow: window), display: false))
        }
        return sources
    }
}

struct VideoPicker: View {
    @ObservedObject var store: Store
    @State private var sources: [SourceChoice] = []
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ui("选择录屏范围", "Choose Screen or Window")).font(.title2.bold())
            Text(ui("视频仅采集所选画面，系统声音仍来自所有应用。", "Only the selected screen or window is recorded. System audio includes all apps.")).foregroundStyle(.secondary)
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            List(sources) { source in
                Button {
                    store.picking = false
                    store.startVideo(source)
                } label: {
                    Label(source.title, systemImage: source.display ? "display" : "macwindow")
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Button(ui("取消", "Cancel")) { store.picking = false }.keyboardShortcut(.cancelAction)
        }.padding(20).frame(width: 500, height: 430)
            .task {
                do { sources = try await SourceChoice.available() }
                catch { self.error = error.localizedDescription }
            }
    }
}

// Only publish a clip once the MP4 trailer has reached disk. The next writer can
// accept frames while the previous one is closing.
final class ScreenSegments {
    private let folder: URL
    private let failure: (Error) -> Void
    private let pending = DispatchGroup()
    private var current: ScreenSegment?
    private var lastImage: CVPixelBuffer?
    private var lastTime = 0.0

    init(folder: URL, failure: @escaping (Error) -> Void) {
        self.folder = folder
        self.failure = failure
    }

    func append(_ image: CVPixelBuffer?, at time: Double, status: SCFrameStatus = .complete) throws {
        guard time >= lastTime else { return }
        switch status {
        case .blank, .suspended, .stopped:
            // A blank display is a gap, not a static slide. Never checkpoint the old frame again.
            lastTime = time
            lastImage = nil
            close(at: time)
            return
        case .idle: return
        case .started, .complete: break
        @unknown default: return
        }
        guard let image else { return }
        if let current, time - current.start >= 30 { close(at: time) }
        if current == nil { current = try ScreenSegment(folder: folder, image: image, start: time) }
        try current?.append(image, at: time)
        lastImage = image
        lastTime = time
    }

    // ScreenCaptureKit may send no complete frames while a slide is unchanged.
    func checkpoint(at time: Double) throws {
        guard let current, let lastImage, time - current.start >= 30, time - lastTime >= 1 else { return }
        try append(lastImage, at: time)
    }

    private func close(at end: Double) {
        guard let segment = current else { return }
        current = nil
        pending.enter()
        segment.finish(at: end) { [pending, failure] error in
            if let error { failure(error) }
            pending.leave()
        }
    }

    func finish(at time: Double, completion: @escaping () -> Void) {
        close(at: time)
        lastImage = nil
        pending.notify(queue: .global(qos: .userInitiated), execute: completion)
    }
}

private final class ScreenSegment {
    let start: Double
    private let writer: AVAssetWriter
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let destination: URL
    private var lastFrame: CMTime?

    init(folder: URL, image: CVPixelBuffer, start: Double) throws {
        self.start = start
        let ms = Int((start * 1000).rounded())
        destination = folder.appending(path: "screen-\(ms).mp4")
        writer = try AVAssetWriter(outputURL: folder.appending(path: "pending-\(ms).mp4"), fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: CVPixelBufferGetWidth(image),
            AVVideoHeightKey: CVPixelBufferGetHeight(image),
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: 15,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoAllowFrameReorderingKey: false
            ]
        ])
        // Preserve millisecond segment boundaries on both the media and movie clocks.
        writer.movieTimeScale = 60000
        input.mediaTimeScale = 60000
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RecordingError.video }
        writer.startSession(atSourceTime: .zero)
    }

    func append(_ image: CVPixelBuffer, at time: Double) throws {
        if let error = writer.error { throw error }
        guard adaptor.assetWriterInput.isReadyForMoreMediaData else { return }
        let pts = CMTime(seconds: time - start, preferredTimescale: 60000)
        if let lastFrame, pts <= lastFrame { return }
        guard adaptor.append(image, withPresentationTime: pts) else {
            throw writer.error ?? RecordingError.video
        }
        lastFrame = pts
    }

    func finish(at end: Double, completion: @escaping (Error?) -> Void) {
        guard let lastFrame, writer.status == .writing else {
            let error = writer.error
            writer.cancelWriting()
            completion(error)
            return
        }
        // Static desktops may have no new frames for several seconds.
        let ms = Int64((end * 1000).rounded()) - Int64((start * 1000).rounded())
        let duration = max(lastFrame + CMTime(value: 1, timescale: 600), CMTime(value: ms, timescale: 1000))
        writer.endSession(atSourceTime: duration)
        adaptor.assetWriterInput.markAsFinished()
        writer.finishWriting { [self] in
            do {
                guard writer.status == .completed else { throw writer.error ?? RecordingError.video }
                try FileManager.default.moveItem(at: writer.outputURL, to: destination)
                completion(nil)
            } catch { completion(error) }
        }
    }
}

final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "agent.screen", qos: .userInitiated)
    private var segments: ScreenSegments?
    private var checkpointTimer: DispatchSourceTimer?
    private var origin = 0.0
    private let failure: @MainActor (ScreenRecorder, Error) -> Void
    @MainActor private(set) var failed = false

    init(failure: @escaping @MainActor (ScreenRecorder, Error) -> Void) { self.failure = failure }

    func report(_ reason: Error) {
        DispatchQueue.main.async { [self] in
            failed = true
            failure(self, reason)
        }
    }

    static func dimensions(_ size: CGSize, pixelsPerPoint: CGFloat) -> (Int, Int) {
        let scale = min(pixelsPerPoint, 1920 / max(1, size.width), 1080 / max(1, size.height))
        return (max(2, Int(size.width * scale / 2) * 2), max(2, Int(size.height * scale / 2) * 2))
    }

    func start(_ source: SourceChoice, folder: URL, origin: Double) async throws {
        self.origin = origin
        let settings = SCStreamConfiguration()
        (settings.width, settings.height) = Self.dimensions(source.filter.contentRect.size,
                                                            pixelsPerPoint: CGFloat(source.filter.pointPixelScale))
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        settings.pixelFormat = kCVPixelFormatType_32BGRA
        settings.capturesAudio = false
        settings.captureMicrophone = false
        let stream = SCStream(filter: source.filter, configuration: settings, delegate: self)
        segments = ScreenSegments(folder: folder) { [weak self] error in self?.report(error) }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        try await stream.startCapture()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            do { try self.segments?.checkpoint(at: CaptureClock.now - self.origin) }
            catch { self.segments = nil; self.report(error) }
        }
        checkpointTimer = timer
        timer.resume()
    }

    func stop(at time: Double) async {
        checkpointTimer?.cancel()
        checkpointTimer = nil
        let end = time - origin
        let last = queue.sync {
            defer { segments = nil }
            return segments
        }
        try? await stream?.stopCapture()
        stream = nil
        if let last {
            await withCheckedContinuation { continuation in
                last.finish(at: end) { continuation.resume() }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let segments, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        guard let timestamp = CaptureClock.hostTime(sample.presentationTimeStamp, clock: stream.synchronizationClock),
              timestamp >= origin else { return }
        let time = timestamp - origin
        do { try segments.append(sample.imageBuffer, at: time, status: status) }
        catch { self.segments = nil; report(error) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { report(error) }
}
