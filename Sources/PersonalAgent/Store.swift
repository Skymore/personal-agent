import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class Store: ObservableObject {
    @Published var meetings: [Meeting] = []
    @Published var selected: UUID? { didSet { if oldValue != selected { resetPlayer() } } }
    @Published var liveID: UUID?
    @Published var busy = false
    @Published var paused = false
    @Published var muted = false
    @Published var elapsed = 0.0
    @Published var error = ""
    @Published var previews: [String: Cue] = [:]
    @Published var position = 0.0
    @Published var playing = false
    @Published var note = ""
    @Published var captionVisible = true
    let player = AVPlayer()
    private var observer: Any?
    private var recorder: AudioCapture?
    private var captions: CaptionQueue?
    private let library = Library.local
    private var timer: Timer?
    private var loading = false
    var current: Meeting? { meetings.first { $0.id == selected } }
    var live: Meeting? { meetings.first { $0.id == liveID } }
    var latest: [Cue] {
        (Array((live?.cues ?? []).suffix(6)) + previews.values).sorted { $0.time < $1.time }
    }

    init() {
        do {
            meetings = try library.load()
            selected = meetings.first?.id
        } catch { self.error = error.localizedDescription }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 5), queue: .main) {
            [weak self] time in
            Task { @MainActor in
                guard let self, time.isNumeric else { return }
                self.position = time.seconds
                self.playing = self.player.timeControlStatus == .playing
            }
        }
    }

    private func edit(_ id: UUID, _ body: (inout Meeting) -> Void) {
        guard let index = meetings.firstIndex(where: { $0.id == id }) else { return }
        body(&meetings[index])
        do { try library.save(meetings[index]) } catch { self.error = error.localizedDescription }
    }

    func rename(_ id: UUID, title: String, project: String) {
        edit(id) { $0.title = title; $0.project = project }
    }

    func toggleRecording() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            if liveID == nil { await start() } else { await finish() }
        }
    }

    private func start() async {
        error = ""
        resetPlayer()
        let meeting = Meeting()
        let id = meeting.id
        let queue = CaptionQueue { [weak self] result, final in
            DispatchQueue.main.async { self?.receive(result, final: final, id: id) }
        }
        let device = AudioCapture(folder: library.folder(id), emit: queue.submit) { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.liveID == id else { return }
                self.error = reason.localizedDescription
                self.toggleRecording()
            }
        }
        do {
            try library.save(meeting)
            try await device.start()
            meetings.insert(meeting, at: 0)
            selected = id
            liveID = id
            recorder = device
            captions = queue
            elapsed = 0
            paused = false
            muted = false
            note = ""
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.elapsed = self?.recorder?.elapsed ?? 0 }
            }
            if !Whisper.bundled.available { error = "未安装 Whisper，本次仅录音。" }
        } catch {
            self.error = error.localizedDescription
            try? FileManager.default.removeItem(at: library.folder(id))
        }
    }

    private func receive(_ result: Result<Cue, Error>, final: Bool, id: UUID) {
        switch result {
        case .failure(let reason): error = reason.localizedDescription
        case .success(let cue):
            if final {
                previews[cue.id] = nil
                if !cue.text.isEmpty { edit(id) { $0.upsert(cue) } }
            } else if liveID == id {
                previews[cue.id] = cue.text.isEmpty ? nil : cue
            }
        }
    }

    private func finish() async {
        guard let device = recorder, let id = liveID else { return }
        timer?.invalidate()
        do {
            elapsed = try await device.stop()
            edit(id) { $0.duration = elapsed; $0.finished = true }
        } catch { self.error = error.localizedDescription }
        liveID = nil
        previews = [:]
        recorder = nil
        captions = nil
    }

    func pause() {
        guard let recorder, !busy else { return }
        do { try recorder.togglePause(); paused.toggle() }
        catch { self.error = error.localizedDescription; toggleRecording() }
    }

    func mic() {
        guard let recorder, !busy else { return }
        do { try recorder.toggleMic(); muted.toggle() }
        catch { self.error = error.localizedDescription; toggleRecording() }
    }

    func mark(_ text: String = "重点") {
        guard let id = liveID, let time = recorder?.elapsed else { return }
        edit(id) { $0.upsert(Cue(id: UUID().uuidString, time: time, end: time, track: nil, text: text)) }
    }

    private func resetPlayer() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        position = 0
        playing = false
    }

    func play(at time: Double? = nil) {
        guard let id = selected, id != liveID, !loading else { return }
        if time == nil && playing { player.pause(); playing = false; return }
        loading = true
        Task {
            defer { loading = false }
            do {
                if player.currentItem == nil {
                    let mix = try await Playback.mix(library.clips(id))
                    guard id == selected, id != liveID else { return }
                    player.replaceCurrentItem(with: AVPlayerItem(asset: mix))
                }
                if let time {
                    await player.seek(to: CMTime(seconds: time, preferredTimescale: 16000))
                } else if let item = player.currentItem, item.currentTime() >= item.duration {
                    await player.seek(to: .zero)
                }
                if id == selected { player.play(); playing = true }
            } catch { self.error = error.localizedDescription }
        }
    }

    func reveal() {
        if let selected { NSWorkspace.shared.open(library.folder(selected)) }
    }

    func export(_ ext: String) {
        guard let meeting = current else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
        panel.nameFieldStringValue = meeting.title.replacingOccurrences(of: "/", with: "-") + "." + ext
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                if ext == "m4a" {
                    try await Playback.export(library.clips(meeting.id), to: url)
                } else {
                    let content = ext == "md" ? meeting.markdown() : meeting.subtitles(vtt: ext == "vtt")
                    try content.write(to: url, atomically: true, encoding: .utf8)
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
