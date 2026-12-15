import AVFoundation
import ScreenCaptureKit
import SwiftUI

struct VideoPart: Identifiable {
    let url: URL
    let time: Double
    var id: String { url.lastPathComponent }
    init?(url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "mp4", name.hasPrefix("screen-"),
              let ms = Int(name.dropFirst(7)) else { return nil }
        self.url = url
        time = Double(ms) / 1000
    }
}

extension Library {
    func videos(_ id: UUID) throws -> [VideoPart] {
        try FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)
            .compactMap(VideoPart.init(url:)).sorted { $0.time < $1.time }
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
            SourceChoice(id: "d\(screen.displayID)", title: "显示器 \(index + 1) · \(screen.width) × \(screen.height)",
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
            Text("选择录屏范围").font(.title2.bold())
            Text("视频仅采集所选画面，系统声音仍来自所有应用。").foregroundStyle(.secondary)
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
            Button("取消") { store.picking = false }.keyboardShortcut(.cancelAction)
        }.padding(20).frame(width: 500, height: 430)
            .task {
                do { sources = try await SourceChoice.available() }
                catch { self.error = error.localizedDescription }
            }
    }
}

final class ScreenRecorder: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private let failure: (Error) -> Void
    init(failure: @escaping (Error) -> Void) { self.failure = failure }

    static func dimensions(_ size: CGSize) -> (Int, Int) {
        let scale = min(1920 / max(1, size.width), 1080 / max(1, size.height))
        return (max(2, Int(size.width * scale / 2) * 2), max(2, Int(size.height * scale / 2) * 2))
    }

    func start(_ source: SourceChoice, folder: URL, at time: Double) async throws {
        let settings = SCStreamConfiguration()
        (settings.width, settings.height) = Self.dimensions(source.filter.contentRect.size)
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        settings.capturesAudio = false
        settings.captureMicrophone = false
        let stream = SCStream(filter: source.filter, configuration: settings, delegate: self)
        let config = SCRecordingOutputConfiguration()
        config.outputURL = folder.appendingPathComponent("screen-\(Int(time * 1000)).mp4")
        config.videoCodecType = .h264
        config.outputFileType = .mp4
        let output = SCRecordingOutput(configuration: config, delegate: self)
        try stream.addRecordingOutput(output)
        self.output = output
        self.stream = stream
        try await stream.startCapture()
    }

    func stop() async throws {
        try await stream?.stopCapture()
        stream = nil
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) { failure(error) }
    func stream(_ stream: SCStream, didStopWithError error: Error) { failure(error) }
}
