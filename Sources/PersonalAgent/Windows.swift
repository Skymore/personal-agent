import SwiftUI
import Combine
import Carbon.HIToolbox

@MainActor
final class Windows {
    static let shared = Windows()
    weak var main: NSWindow?
    var reopen: (() -> Void)?
    private var visibility: AnyCancellable?
    private var displays: AnyCancellable?
    private var panel: NSPanel?
    private var keys: [EventHotKeyRef] = []
    private weak var store: Store?
    private(set) var registered = false
    private(set) var unavailable: [String] = []

    func install(_ store: Store) {
        guard panel == nil else { return }
        self.store = store
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 150),
                            styleMask: [.borderless, .nonactivatingPanel, .resizable],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .none
        let captions = NSHostingView(rootView: CaptionPanel(store: store))
        captions.sizingOptions = []
        panel.contentView = captions
        panel.contentMinSize = NSSize(width: 360, height: 150)
        if let screen = NSScreen.main {
            panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 360, y: screen.visibleFrame.minY + 65))
        }
        panel.setFrameAutosaveName("Captions")
        self.panel = panel
        fitCaptions()
        displays = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fitCaptions() }
        register()
        visibility = store.$liveID.combineLatest(store.$captionVisible)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        update()
    }

    private func fitCaptions() {
        guard let panel else { return }
        let frame = Self.visibleFrame(panel.frame, on: NSScreen.screens.map(\.visibleFrame))
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    static func visibleFrame(_ frame: CGRect, on displays: [CGRect]) -> CGRect {
        func area(_ display: CGRect) -> CGFloat {
            let overlap = frame.intersection(display)
            return overlap.isNull ? 0 : overlap.width * overlap.height
        }
        guard let screen = displays.max(by: { area($0) < area($1) }) else { return frame }
        let width = min(frame.width, screen.width)
        let height = min(frame.height, screen.height)
        let detached = area(screen) == 0
        let x = detached ? screen.midX - width / 2 : frame.minX
        let y = detached ? screen.minY + 65 : frame.minY
        return CGRect(x: min(max(x, screen.minX), screen.maxX - width),
                      y: min(max(y, screen.minY), screen.maxY - height), width: width, height: height)
    }

    func update() {
        let settings = UserDefaults.standard
        panel?.ignoresMouseEvents = settings.bool(forKey: "clickThrough")
        if !NSApp.isHidden, store?.liveID != nil, store?.captionVisible == true {
            panel?.orderFrontRegardless()
        } else { panel?.orderOut(nil) }
        let policy: NSApplication.ActivationPolicy = registered && settings.bool(forKey: "noDock") ? .accessory : .regular
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func show() {
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate()
        if let main, NSApp.windows.contains(main) {
            main.deminiaturize(nil)
            main.makeKeyAndOrderFront(nil)
        } else {
            reopen?()
        }
        update()
    }

    func toggle() {
        if NSApp.isHidden {
            // AppKit restores settings windows, sheets and their ordering as one group.
            NSApp.unhideWithoutActivation()
            update()
            if !NSApp.windows.contains(where: { $0.isVisible && !$0.isMiniaturized && $0.canBecomeKey }),
               panel?.isVisible != true { show() }
        } else if panel?.isVisible == true || NSApp.windows.contains(where: {
            $0.isVisible && !$0.isMiniaturized && $0.canBecomeKey
        }) {
            panel?.orderOut(nil)
            NSApp.hide(nil)
        } else {
            show()
        }
    }

    func shortcutHint(_ key: String, _ action: String) -> String {
        unavailable.contains(key) ? action : action + "  ⌃⇧" + key
    }

    private func register() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            let id = key.id
            Task { @MainActor in Windows.shared.press(id) }
            return noErr
        }, 1, &event, nil, nil)
        let shortcuts = [("H", kVK_ANSI_H), ("R", kVK_ANSI_R), ("P", kVK_ANSI_P), ("M", kVK_ANSI_M),
                         ("B", kVK_ANSI_B), ("L", kVK_ANSI_L), ("V", kVK_ANSI_V), ("N", kVK_ANSI_N)]
        guard status == noErr else {
            unavailable = shortcuts.map { $0.0 }
            store?.error = ui("快捷键注册失败", "Shortcut unavailable")
            return
        }
        for (index, shortcut) in shortcuts.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x50414754, id: UInt32(index))
            if RegisterEventHotKey(UInt32(shortcut.1), UInt32(controlKey | shiftKey), id,
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                keys.append(ref)
                if index == 0 { registered = true }
            } else { unavailable.append(shortcut.0) }
        }
        if !unavailable.isEmpty { store?.error = ui("无法注册 ⌃⇧ 加 ", "Couldn’t register ⌃⇧ with ") + unavailable.joined(separator: ui("、", ", ")) }
    }

    private func press(_ id: UInt32) {
        switch id {
        case 0: toggle()
        case 1: store?.toggleRecording()
        case 2: store?.pause()
        case 3: store?.mic()
        case 4: store?.mark()
        case 5: store?.captionVisible.toggle()
        case 6: store?.toggleVideo()
        case 7:
            guard let store, store.liveID != nil else { return }
            show()
            store.focusNote = true
        default: break
        }
    }
}

struct InputGauge: View {
    let track: Track
    let level: InputLevel

    var body: some View {
        let title = (track == .mic ? ui("麦克风", "Microphone") : ui("系统声音", "System Audio")) + " · " + level.label
        HStack(spacing: 4) {
            Image(systemName: track == .mic ? (level == .muted ? "mic.slash.fill" : "mic.fill") : "speaker.wave.2.fill")
                .frame(width: 15)
            Group {
                switch level {
                case .waiting: Image(systemName: "ellipsis")
                case .paused: Image(systemName: "pause.fill")
                case .muted: Image(systemName: "minus")
                case .signal(let bars):
                    HStack(spacing: 2) {
                        ForEach(0..<6, id: \.self) { i in
                            Capsule().fill(i < bars ? Color.mint : Color.secondary.opacity(0.35))
                                .frame(width: 3, height: 10)
                        }
                    }
                }
            }.frame(width: 28)
        }
        .font(.caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .help(title)
    }
}

struct LiveMeters: View {
    let meters: AudioMeters
    let paused: Bool
    let muted: Bool

    var body: some View {
        // Only the small meters redraw at this rate, independent of the transcript and playback.
        TimelineView(.animation(minimumInterval: 0.1, paused: paused)) { _ in
            let now = CaptureClock.now
            HStack(spacing: 10) {
                ForEach(Track.allCases, id: \.self) { track in
                    InputGauge(track: track, level: meters.reading(track, at: now, paused: paused, muted: muted))
                }
            }
        }
    }
}

struct CaptionPanel: View {
    @ObservedObject var store: Store
    @Environment(\.colorScheme) private var scheme
    @AppStorage("captionMode") var mode = "both"
    @AppStorage("opacity") var opacity = 0.82
    @AppStorage("size") var size = 20.0

    var body: some View {
        let latest = store.latest
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(store.paused ? .orange : .red).frame(width: 7, height: 7)
                Text(store.paused ? ui("已暂停", "Paused") : clock(store.elapsed)).monospacedDigit()
                if let meters = store.meters {
                    LiveMeters(meters: meters, paused: store.paused, muted: store.muted)
                }
                Spacer()
                if let warning = store.captionWarning {
                    Text(warning).foregroundStyle(.orange)
                } else { Text("Personal Agent").foregroundStyle(.secondary) }
            }.font(.caption)
            if latest.isEmpty {
                Text(store.captionWarning == nil ? ui("等待语音…", "Waiting for speech…") : ui("请在记录库查看详情", "See the library for details")).foregroundStyle(.secondary)
            }
            if !latest.isEmpty {
                CaptionLines(cues: latest, mode: mode, size: size)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.primary)
        .background((scheme == .dark ? Color.black : .white).opacity(opacity), in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.separator) }
    }
}

struct CaptionLines: View {
    @Environment(\.colorScheme) private var scheme
    private var accent: Color { scheme == .dark ? .mint : Color(red: 0, green: 0.31, blue: 0.32) }
    let cues: [Cue]
    let mode: String
    let size: CGFloat

    var body: some View {
        ViewThatFits(in: .vertical) {
            lines(2, limit: 2)
            lines(2, limit: 1)
            lines(1, limit: 2)
            lines(1, limit: 1)
        }
    }

    private func lines(_ count: Int, limit: Int) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
            ForEach(cues.suffix(count)) { cue in
                GridRow(alignment: .firstTextBaseline) {
                    Text(cue.label).font(.caption).foregroundStyle(accent)
                        .lineLimit(1).frame(maxWidth: 92, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) {
                        if mode != "target" || cue.translation == nil { Text(cue.text) }
                        if mode != "source", let translation = cue.translation {
                            Text(translation).foregroundStyle(accent)
                        }
                    }
                    .font(.system(size: size)).lineLimit(limit).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}
