import SwiftUI
import Combine
import Carbon.HIToolbox

@MainActor
final class Windows {
    static let shared = Windows()
    weak var main: NSWindow?
    var reopen: (() -> Void)?
    private var visibility: AnyCancellable?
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
        panel.contentView = NSHostingView(rootView: CaptionPanel(store: store))
        if let screen = NSScreen.main {
            panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 360, y: screen.visibleFrame.minY + 65))
        }
        panel.setFrameAutosaveName("Captions")
        self.panel = panel
        register()
        visibility = store.$liveID.combineLatest(store.$captionVisible)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        update()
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
            store?.error = "快捷键注册失败"
            return
        }
        for (index, shortcut) in shortcuts.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x50414754, id: UInt32(index))
            if RegisterEventHotKey(UInt32(shortcut.1), UInt32(cmdKey | optionKey | controlKey), id,
                                   GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
                keys.append(ref)
                if index == 0 { registered = true }
            } else { unavailable.append(shortcut.0) }
        }
        if !unavailable.isEmpty { store?.error = "无法注册 ⌃⌥⌘ 加 " + unavailable.joined(separator: "、") }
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

struct CaptionPanel: View {
    @ObservedObject var store: Store
    @AppStorage("captionMode") var mode = "both"
    @AppStorage("opacity") var opacity = 0.82
    @AppStorage("size") var size = 20.0

    var body: some View {
        let latest = store.latest
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle().fill(store.paused ? .orange : .red).frame(width: 7, height: 7)
                Text(store.paused ? "已暂停" : clock(store.elapsed)).monospacedDigit()
                if store.muted { Image(systemName: "mic.slash.fill") }
                Spacer()
                Text("Personal Agent").foregroundStyle(.secondary)
            }.font(.caption)
            if latest.isEmpty {
                Text("等待语音…").foregroundStyle(.secondary)
            }
            ForEach(latest.suffix(mode == "both" && latest.last?.translation != nil ? 1 : 2)) { cue in
                HStack(alignment: .firstTextBaseline) {
                    Text(cue.label).font(.caption).foregroundStyle(.mint)
                    VStack(alignment: .leading) {
                        if mode != "target" || cue.translation == nil { Text(cue.text) }
                        if mode != "source", let translation = cue.translation {
                            Text(translation).foregroundStyle(.mint)
                        }
                    }.font(.system(size: size)).lineLimit(2)
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white).background(.black.opacity(opacity), in: RoundedRectangle(cornerRadius: 16))
        .preferredColorScheme(.dark)
    }
}
