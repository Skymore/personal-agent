import SwiftUI
import AVKit

@main
struct PersonalAgent: App {
    // A cloud worker can exit while a pipe write is pending. Handle EPIPE in Swift.
    init() { signal(SIGPIPE, SIG_IGN) }
    @NSApplicationDelegateAdaptor(Lifecycle.self) private var lifecycle
    @StateObject private var store = Store()
    @AppStorage("noMenu") private var noMenu = false

    var body: some Scene {
        Window("Personal Agent", id: "library") {
            LibraryView(store: store)
                .environment(\.locale, Interface.shared.locale)
                .frame(minWidth: 890, minHeight: 540)
                .background(WindowReader())
                .onAppear { lifecycle.store = store; Windows.shared.install(store) }
        }
        .defaultSize(width: 1120, height: 720)
        .commands { CommandGroup(replacing: .newItem) {} }

        MenuBarExtra(isInserted: Binding(get: { !noMenu }, set: { noMenu = !$0 })) {
            if store.liveID != nil {
                Text(store.recordingStatus)
                Divider()
            }
            Button(ui("打开记录库", "Open Library")) { Windows.shared.show() }
            Button(store.liveID == nil ? ui("开始录音", "Start Recording") : ui("停止录音", "Stop Recording")) { store.toggleRecording() }.disabled(store.busy || store.videoBusy)
            if store.liveID != nil {
                Button(store.paused ? ui("继续", "Resume") : ui("暂停", "Pause")) { store.pause() }
                    .disabled(store.busy || store.videoBusy)
                Button(store.muted ? ui("打开麦克风", "Unmute Microphone") : ui("关闭麦克风", "Mute Microphone")) { store.mic() }
                    .disabled(store.busy)
                Button(store.videoSource == nil ? ui("选择录屏范围…", "Choose Screen or Window…") : ui("停止录屏", "Stop Screen Recording")) { store.toggleVideo() }
                    .disabled(store.busy || store.videoBusy || store.paused || store.picking)
                Button(ui("标记重点", "Add Bookmark")) { store.mark() }.disabled(store.busy)
                Toggle(ui("显示字幕", "Show Captions"), isOn: $store.captionVisible)
                if !store.reconnectableTracks.isEmpty {
                    Button(ui("重连异常字幕音轨", "Reconnect Failed Caption Tracks")) { store.reconnectCaptions() }
                }
            }
            Divider()
            SettingsLink { Text(ui("设置…", "Settings…")) }
            Button(ui("退出", "Quit")) { NSApp.terminate(nil) }.disabled(store.liveID != nil)
        } label: {
            Image(systemName: store.liveID == nil ? "waveform" : "record.circle.fill")
        }

        Settings {
            TabView {
                Preferences().tabItem { Label(ui("通用", "General"), systemImage: "gear") }
                StoragePreferences().tabItem { Label(ui("存储", "Storage"), systemImage: "internaldrive") }
                CloudPreferences().tabItem { Label(ui("云服务", "Cloud"), systemImage: "cloud") }
            }.padding()
                .environment(\.locale, Interface.shared.locale)
        }
    }
}

struct WindowReader: NSViewRepresentable {
    @Environment(\.openWindow) private var openWindow
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            Windows.shared.main = v.window
            Windows.shared.reopen = { openWindow(id: "library") }
            v.window?.sharingType = .none
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct MicrophonePicker: View {
    @AppStorage("microphoneID") private var selected = ""
    @State private var devices: [AVCaptureDevice] = []

    private func refresh() {
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                                  mediaType: .audio, position: .unspecified).devices
    }

    var body: some View {
        Picker(ui("麦克风", "Microphone"), selection: $selected) {
            Text(ui("系统默认", "System Default")).tag("")
            ForEach(devices, id: \.uniqueID) { device in
                Text(device.localizedName).tag(device.uniqueID)
            }
            if !selected.isEmpty && !devices.contains(where: { $0.uniqueID == selected }) {
                Text(ui("所选设备未连接", "Selected device disconnected")).tag(selected)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refresh() }
    }
}

struct RecordingPermissions: View {
    @State private var microphone = AVAuthorizationStatus.notDetermined
    @State private var screen = false
    @State private var requestedScreen = false

    private func refresh() {
        microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        screen = CGPreflightScreenCaptureAccess()
    }

    private var allowed: some View {
        Label(ui("已允许", "Allowed"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
    }

    var body: some View {
        Section(ui("录制权限", "Recording Permissions")) {
            LabeledContent(ui("麦克风", "Microphone")) {
                switch microphone {
                case .authorized: allowed
                case .notDetermined:
                    Button(ui("请求麦克风权限", "Request Microphone Access")) {
                        Task {
                            _ = await AVCaptureDevice.requestAccess(for: .audio)
                            refresh()
                        }
                    }
                case .restricted: Text(ui("系统限制访问", "Restricted")).foregroundStyle(.orange)
                default: Text(ui("未允许", "Not allowed")).foregroundStyle(.orange)
                }
            }
            LabeledContent(ui("屏幕与系统音频录制", "Screen & System Audio Recording")) {
                if screen { allowed }
                else if requestedScreen { Text(ui("未允许", "Not allowed")).foregroundStyle(.orange) }
                else {
                    Button(ui("请求录制权限", "Request Recording Access")) {
                        requestedScreen = true
                        screen = CGRequestScreenCaptureAccess()
                    }
                }
            }
            Text(ui("录制系统声音需要第二项权限。只有手动选择录屏范围后才保存画面。请求权限不会开始录制。", "System audio requires screen recording access. Video is saved only after you choose a screen or window. Requesting access won’t start recording."))
                .font(.callout).foregroundStyle(.secondary)
            if microphone == .denied || (requestedScreen && !screen) {
                Text(ui("在「系统设置 → 隐私与安全性」中允许 Personal Agent 访问对应项目。请按系统提示重新打开应用。", "Allow Personal Agent in System Settings → Privacy & Security. Reopen the app if prompted."))
                    .font(.callout)
                Button(ui("打开系统设置", "Open System Settings")) {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }
}

struct Preferences: View {
    @AppStorage("clickThrough") var clickThrough = false
    @AppStorage("noDock") var noDock = false
    @AppStorage("noMenu") var noMenu = false
    @AppStorage("opacity") var opacity = 0.82
    @AppStorage("size") var size = 20.0
    @AppStorage("language") var language = "auto"
    @AppStorage("calendarEnabled") var calendarEnabled = false
    @State private var calendarError = ""

    var body: some View {
        Form {
            InterfacePreferences()
            Section(ui("音频 · 下次录制生效", "Audio · Next recording")) {
                MicrophonePicker()
                Picker(ui("识别语言", "Spoken Language"), selection: $language) {
                    Text(ui("自动检测", "Auto-Detect")).tag("auto")
                    Text(ui("中文", "Chinese")).tag("zh")
                    Text("English").tag("en")
                }
            }
            RecordingPermissions()
            Section(ui("字幕", "Captions")) {
                Slider(value: $size, in: 14...32, step: 1) { Text(ui("字号  \(Int(size))", "Text Size  \(Int(size))")) }
                Slider(value: $opacity, in: 0.1...1) { Text(ui("背景透明度", "Background Opacity")) }
                Toggle(ui("鼠标穿透", "Click through captions"), isOn: $clickThrough)
            }
            Section(ui("窗口", "Windows")) {
                Toggle(ui("隐藏 Dock 图标", "Hide Dock icon"), isOn: Binding(
                    get: { Windows.shared.registered && noDock }, set: { noDock = $0 }))
                    .disabled(!Windows.shared.registered)
                Toggle(ui("隐藏菜单栏图标", "Hide menu bar icon"), isOn: $noMenu)
                if Windows.shared.registered {
                    Text(ui("屏幕共享可能显示浮窗。共享敏感内容前请用 ⌃⇧H 隐藏窗口。", "Screen sharing may include floating captions. Press ⌃⇧H to hide windows before sharing sensitive content."))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(ui("隐藏与恢复快捷键不可用，已保留 Dock 入口。共享前请手动关闭浮窗。", "The hide shortcut is unavailable. The Dock icon will stay visible. Close captions before sharing."))
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            Section(ui("系统日历", "Calendar")) {
                Toggle(ui("结束录音时关联唯一重叠的日程", "Link a calendar event when exactly one overlaps the recording"), isOn: Binding(
                    get: { calendarEnabled && SystemCalendar.allowed },
                    set: { enabled in
                        calendarError = ""
                        if !enabled { calendarEnabled = false; return }
                        Task {
                            do {
                                calendarEnabled = try await SystemCalendar.request()
                                if !calendarEnabled { calendarError = ui("请在系统设置中允许访问日历。", "Allow calendar access in System Settings.") }
                            } catch { calendarError = error.localizedDescription }
                        }
                    }))
                if !calendarError.isEmpty { Text(calendarError).foregroundStyle(.orange) }
            }
            Section(ui("全局快捷键 · Control + Shift (⌃⇧)", "Global Shortcuts · Control + Shift (⌃⇧)")) {
                if !Windows.shared.unavailable.isEmpty {
                    Text(ui("无法注册 ", "Unavailable ") + Windows.shared.unavailable.joined(separator: ui("、", ", "))).foregroundStyle(.orange)
                }
                Text(ui("R 录音／停止　P 暂停／继续　M 麦克风\nV 录屏　B 标记　N 笔记　L 字幕　H 隐藏／恢复", "R Record/stop   P Pause/resume   M Microphone\nV Screen   B Bookmark   N Note   L Captions   H Hide/show"))
            }
        }.formStyle(.grouped).frame(width: 510, height: 580)
            .onChange(of: noDock) { Windows.shared.update() }
            .onChange(of: clickThrough) { Windows.shared.update() }
    }
}

struct LibraryView: View {
    @ObservedObject var store: Store
    @AppStorage("textProvider") private var provider = TextProvider.bedrock
    @State private var category: String? = "all"
    @State private var query = ""
    @State private var hits: [UUID: MeetingHits] = [:]
    @State private var term = ""
    @FocusState private var noteFocused: Bool
    @State private var editing: Meeting?
    @State private var removal: Meeting?
    @State private var daily = false
    @State private var recall = false

    var results: [Meeting] {
        store.meetings.filter { meeting in
            (hits[meeting.id] != nil || meeting.matchesMetadata(term)) &&
                (category == "all" || category == nil || category == "p:" + meeting.project ||
                 (category == "notes" && meeting.hasNotes))
        }
    }

    private func showMeeting(_ id: UUID) {
        category = "all"
        query = ""
        term = ""
        hits = [:]
        store.selected = id
    }

    var body: some View {
        NavigationSplitView { sidebar } content: { records } detail: { detail }
        .onChange(of: store.liveID) {
            if let id = store.liveID { showMeeting(id) }
        }
        .task(id: query + "-" + String(store.transcriptRevision)) {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                if !term.isEmpty {
                    term = ""
                    hits = [:]
                    if store.selected == nil { store.selected = results.first?.id }
                }
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let found = try await store.search(text)
                try Task.checkCancellation()
                hits = found
                term = text
                if !results.contains(where: { $0.id == store.selected }) {
                    store.selected = results.first?.id
                }
            } catch is CancellationError {
            } catch { store.error = error.localizedDescription }
        }
        .onChange(of: category) {
            if !results.contains(where: { $0.id == store.selected }) { store.selected = results.first?.id }
        }
        .toolbar {
            if store.exporting != nil {
                ToolbarItem {
                    HStack {
                        ProgressView(ui("导出中", "Exporting")).controlSize(.small)
                        Button(ui("取消导出", "Cancel Export")) { store.cancelExport() }
                    }
                }
            }
            ToolbarItem {
                Button { store.toggleRecording() } label: {
                    Label(store.liveID == nil ? ui("开始录音", "Start Recording") : ui("结束录音", "Stop Recording"),
                          systemImage: store.liveID == nil ? "record.circle" : "stop.fill")
                }.disabled(store.busy || store.videoBusy).tint(.red).buttonStyle(.borderedProminent)
                    .help(Windows.shared.shortcutHint("R", store.liveID == nil ? ui("开始录音", "Start Recording") : ui("结束录音", "Stop Recording")))
            }
        }
        .alert(ui("删除这场会议？", "Delete this meeting?"), isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }),
            presenting: removal) { record in
            Button(ui("取消", "Cancel"), role: .cancel) {}
            Button(ui("删除会议", "Delete Meeting"), role: .destructive) { store.discard(record.id) }
        } message: { record in
            Text(ui("「\(record.title)」的媒体目录将移入废纸篓。逐字稿、笔记、纪要及引用本场会议的日报和历史问答将从记录库永久删除。",
                    "Media for “\(record.title)” will move to Trash. The transcript, notes, summary and any reports and answers citing this meeting will be permanently deleted."))
        }
        .sheet(isPresented: $recall) {
            RecallView(meetings: store.meetings.filter { $0.id != store.liveID }) { source in
                showMeeting(source.meetingID)
                store.focusCue = source.cue.id
                recall = false
                store.play(at: source.cue.time)
            }
        }
        .sheet(isPresented: $daily) {
            ReportView(store: store) { id in
                showMeeting(id)
                daily = false
            }
        }
        .sheet(isPresented: $store.picking) { VideoPicker(store: store) }
        .sheet(item: $editing) { meeting in
            MeetingEditor(store: store, meeting: meeting)
        }
    }

    private var sidebar: some View {
        List(selection: $category) {
            Section(ui("记录库", "Library")) {
                Label(ui("全部会议", "All Meetings"), systemImage: "waveform").badge(store.meetings.count).tag("all")
                Label(ui("重点与笔记", "Bookmarks & Notes"), systemImage: "bookmark").tag("notes")
            }
            Section(ui("回顾", "Review")) {
                Button { recall = true } label: {
                    Label(ui("跨会议问答", "Ask Meetings"), systemImage: "text.bubble")
                }.buttonStyle(.plain)
                Button { daily = true } label: {
                    Label(ui("每日总结", "Daily Report"), systemImage: "calendar")
                }.buttonStyle(.plain)
            }
            Section(ui("项目", "Projects")) {
                ForEach(Set(store.meetings.map(\.project)).sorted(), id: \.self) { name in
                    Label(name.isEmpty ? ui("未分类", "Unassigned") : name, systemImage: "folder").tag("p:" + name)
                }
            }
        }.navigationSplitViewColumnWidth(min: 160, ideal: 185)
            .safeAreaInset(edge: .bottom) {
                SettingsLink { Label(ui("设置", "Settings"), systemImage: "gearshape") }
                    .buttonStyle(.plain).padding().frame(maxWidth: .infinity, alignment: .leading)
            }
    }

    private var records: some View {
        List(results, selection: $store.selected) { meeting in
            VStack(alignment: .leading, spacing: 6) {
                Text(meeting.title).font(.headline).lineLimit(1)
                HStack {
                    Text(meeting.created, format: .dateTime.year().month(.abbreviated).day()).lineLimit(1)
                    Spacer()
                    if store.liveID == meeting.id {
                        Label(store.paused ? ui("已暂停", "Paused") : ui("录制中", "Recording"),
                              systemImage: store.paused ? "pause.circle.fill" : "record.circle.fill")
                            .foregroundStyle(store.paused ? Color.orange : .red)
                    } else { Text(clock(meeting.duration)).monospacedDigit() }
                }.font(.caption).foregroundStyle(.secondary)
                if let match = hits[meeting.id]?.first {
                    Text(clock(match.time) + " · " + (match.text.localizedCaseInsensitiveContains(term)
                        ? match.text : match.translation ?? match.text))
                        .lineLimit(2).foregroundStyle(.secondary)
                } else {
                    Text(meeting.preview ?? (meeting.finished ? ui("音频", "Audio") : ui("录制片段", "Partial recording")))
                        .lineLimit(2).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 6).tag(meeting.id)
        }.navigationSplitViewColumnWidth(min: 210, ideal: 260)
            .searchable(text: $query, prompt: Text(ui("搜索标题、项目或逐字稿", "Search meetings, projects, transcripts")))
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if !store.error.isEmpty {
                HStack {
                    Text(store.error).foregroundStyle(.orange).textSelection(.enabled)
                    Spacer()
                    Button(ui("关闭", "Dismiss")) { store.error = "" }
                }.padding()
            }
            if store.liveID != nil { controls }
            if let meeting = store.current {
                header(meeting)
                if store.hasVideo {
                    VideoPlayer(player: store.player).frame(minHeight: 140, maxHeight: 260)
                } else if store.player.currentItem == nil, let first = store.media?.videos.first,
                          meeting.mediaRemovedAt == nil && meeting.id != store.pruning {
                    VideoPoster(part: first) { store.play(at: first.time) }.id(first.url)
                }
                Divider()
                if store.readingTranscript {
                    ProgressView(ui("正在读取逐字稿…", "Loading transcript…")).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Transcript(store: store, meeting: meeting, results: TranscriptMatches(term: term, ids: hits[meeting.id]?.ids ?? []))
                        .id(meeting.id)
                }
            } else if !term.isEmpty || (category != nil && category != "all" && results.isEmpty) {
                ContentUnavailableView {
                    Label(ui("没有匹配的会议", "No matching meetings"), systemImage: "magnifyingglass")
                } description: {
                    Text(ui("试试其他关键词，或清除筛选查看全部会议。", "Try another keyword or clear filters to see all meetings."))
                } actions: {
                    Button(ui("清除筛选", "Clear Filters")) {
                        if let id = store.liveID ?? store.meetings.first?.id { showMeeting(id) }
                        else { category = "all"; query = ""; term = ""; hits = [:] }
                    }
                }
            } else if !store.meetings.isEmpty {
                ContentUnavailableView(ui("选择一场会议", "Select a meeting"), systemImage: "sidebar.left")
            } else {
                ContentUnavailableView {
                    Label(ui("开始一场会议", "Start a meeting"), systemImage: "waveform")
                } description: {
                    Text(ui("分别记录系统声音和麦克风，实时生成字幕。\n录制前请先征得与会者同意。",
                            "Record system audio and your microphone on separate tracks with live captions.\nAsk everyone for permission before recording."))
                } actions: {
                    Button { store.toggleRecording() } label: {
                        Label(ui("开始录音", "Start Recording"), systemImage: "record.circle")
                    }.buttonStyle(.borderedProminent).disabled(store.busy || store.videoBusy || store.liveID != nil)
                    SettingsLink { Label(ui("检查录制权限和麦克风", "Check Permissions and Microphone"), systemImage: "gearshape") }
                }
            }
        }
    }

    private func header(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(meeting.title).font(.title2.bold()).lineLimit(2)
                Button { editing = meeting } label: {
                    Label(ui("编辑会议信息", "Edit Meeting"), systemImage: "pencil").labelStyle(.iconOnly)
                }.buttonStyle(.plain)
                Spacer()
                Menu {
                    Button(ui("在 Finder 中打开", "Show in Finder")) { store.reveal() }
                    if meeting.id != store.liveID {
                        if store.media?.clips.isEmpty == false && meeting.mediaRemovedAt == nil {
                            Button(ui("用本地 Whisper 补全缺失字幕", "Fill Missing Captions with Local Whisper")) { store.fillCaptions(meeting.id) }
                                .disabled(store.liveID != nil || store.busy || store.repairing != nil ||
                                          store.finalizing.contains(meeting.id) || store.pruning == meeting.id)
                        }
                        Button(ui("用 \(provider.rawValue) 生成纪要并发送逐字稿与笔记", "Send Transcript and Notes to \(provider.rawValue) for a Summary")) { store.summarize(meeting.id) }
                            .disabled(meeting.cues.isEmpty || store.summaryTasks[meeting.id] != nil || store.repairing == meeting.id || store.finalizing.contains(meeting.id))
                        ForEach(store.media?.formats ?? PlaybackFiles.textFormats, id: \.self) { ext in
                            Button(ui("导出 ", "Export ") + ext.uppercased()) { store.export(ext) }
                                .disabled(store.exporting != nil || store.pruning == meeting.id ||
                                          (["md", "srt", "vtt"].contains(ext) && (store.readingTranscript || store.finalizing.contains(meeting.id)
                                           || store.repairing == meeting.id || store.translations[meeting.id] != nil)))
                        }
                        Divider()
                        Button(ui("删除会议…", "Delete Meeting…"), role: .destructive) { removal = meeting }
                            .disabled(store.exporting == meeting.id || store.pruning == meeting.id || store.repairing == meeting.id || store.finalizing.contains(meeting.id))
                    }
                } label: {
                    Label(ui("会议操作", "Meeting Actions"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }.fixedSize()
            }
            HStack(spacing: 14) {
                Label {
                    Text(meeting.created, format: .dateTime.year().month().day().hour().minute())
                } icon: { Image(systemName: "calendar") }
                Label(meeting.project.isEmpty ? ui("未分类", "Unassigned") : meeting.project, systemImage: "folder")
            }.font(.callout).lineLimit(1).foregroundStyle(.secondary)
            if let event = meeting.calendarLink {
                Label(event.title, systemImage: "calendar").font(.callout)
                if !event.attendees.isEmpty {
                    Text(event.attendees.joined(separator: ui("、", ", "))).lineLimit(2).foregroundStyle(.secondary)
                }
            }
            if let task = store.summaryTasks[meeting.id] {
                HStack {
                    ProgressView(ui("正在生成纪要…", "Generating summary…")).controlSize(.small)
                    Button(ui("停止生成", "Stop Generating")) { task.cancel() }
                }
            }
            if store.finalizing.contains(meeting.id) {
                ProgressView(ui("正在保存剩余字幕…", "Saving final captions…")).controlSize(.small)
            } else if meeting.id != store.liveID && store.translations[meeting.id] != nil {
                HStack {
                    ProgressView(ui("正在翻译剩余字幕…", "Translating final captions…")).controlSize(.small)
                    Button(ui("停止翻译", "Stop Translating")) { store.stopTranslation(meeting.id) }
                }
            } else if store.repairing == meeting.id {
                HStack {
                    ProgressView(ui("本地补全字幕", "Filling captions locally"), value: store.repairProgress)
                    Button(ui("停止", "Stop")) { store.cancelRepair() }
                }
            }
            if meeting.mediaRemovedAt != nil || meeting.id == store.pruning {
                Label(ui("已按存储设置清理媒体，文字记录仍可使用。", "Storage settings removed the media. Text is still available."), systemImage: "doc.text")
                    .font(.callout).foregroundStyle(.secondary)
            } else if meeting.id != store.liveID && store.media?.playable == false {
                Label(ui("未找到可播放的音视频，仍可查看和导出文字。", "Media unavailable. You can still read and export text."), systemImage: "doc.text")
                    .font(.callout).foregroundStyle(.secondary)
            } else if meeting.id != store.liveID {
                HStack {
                    Button { store.play() } label: {
                        if store.loading { ProgressView().controlSize(.small).frame(width: 20) }
                        else { Image(systemName: store.playing ? "pause.fill" : "play.fill").frame(width: 20) }
                    }
                    .help(store.loading ? ui("取消加载", "Cancel Loading") : store.playing ? ui("暂停播放", "Pause Playback") : ui("开始播放", "Play"))
                    SeekBar(store: store, duration: meeting.duration).id(meeting.id)
                    if store.dualAudio {
                        Picker(ui("回放音轨", "Playback Track"), selection: $store.solo) {
                            Text(ui("混合", "Mix")).tag(nil as Track?)
                            Text(ui("麦克风", "Microphone")).tag(Track.mic as Track?)
                            Text(ui("系统声音", "System Audio")).tag(Track.system as Track?)
                        }
                        .pickerStyle(.menu).labelsHidden().fixedSize()
                        .help(ui("仅切换回放音轨，导出仍为混合声音", "Choose what to hear during playback. Exports always include both tracks."))
                    }
                }
            }
        }.padding(22)
    }

    var controls: some View {
        VStack {
            HStack(spacing: 6) {
                if let live = store.liveID, store.selected != live {
                    Button { showMeeting(live) } label: { Image(systemName: "arrow.uturn.backward") }
                        .help(ui("返回正在录制的会议", "Return to Recording")).accessibilityLabel(ui("返回正在录制的会议", "Return to Recording"))
                }
                Text(clock(store.elapsed)).monospacedDigit().fixedSize().foregroundStyle(store.paused ? Color.orange : .red)
                let pauseTitle = store.paused ? ui("继续", "Resume") : ui("暂停", "Pause")
                Button { store.pause() } label: {
                    ViewThatFits(in: .horizontal) {
                        Text(pauseTitle).fixedSize()
                        Image(systemName: store.paused ? "play.fill" : "pause.fill").frame(width: 16)
                    }
                }.disabled(store.busy || store.videoBusy)
                    .accessibilityLabel(pauseTitle)
                    .help(Windows.shared.shortcutHint("P", pauseTitle))
                Button { store.mic() } label: { Image(systemName: store.muted ? "mic.slash" : "mic") }
                    .help(Windows.shared.shortcutHint("M", store.muted ? ui("打开麦克风", "Unmute Microphone") : ui("关闭麦克风", "Mute Microphone")))
                    .accessibilityLabel(store.muted ? ui("打开麦克风", "Unmute Microphone") : ui("关闭麦克风", "Mute Microphone"))
                Button { store.toggleVideo() } label: {
                    Image(systemName: store.videoSource == nil ? "video" : "video.fill")
                }.disabled(store.paused || store.videoBusy || store.busy)
                    .help(Windows.shared.shortcutHint("V", store.videoSource == nil ? ui("选择录屏范围", "Choose Screen or Window") : ui("停止录屏", "Stop Screen Recording")))
                    .accessibilityLabel(store.videoSource == nil ? ui("选择录屏范围", "Choose Screen or Window") : ui("停止录屏", "Stop Screen Recording"))
                Button { store.mark() } label: { Image(systemName: "bookmark") }
                    .help(Windows.shared.shortcutHint("B", ui("在当前录制中标记重点", "Bookmark the current recording"))).accessibilityLabel(ui("标记重点", "Add Bookmark"))
                ViewThatFits(in: .horizontal) {
                    Toggle(ui("字幕", "Captions"), isOn: $store.captionVisible).toggleStyle(.switch).fixedSize()
                    Toggle(isOn: $store.captionVisible) {
                        Label(ui("字幕", "Captions"), systemImage: "captions.bubble").labelStyle(.iconOnly)
                    }.toggleStyle(.button)
                }
                .help(Windows.shared.shortcutHint("L", ui("显示或隐藏字幕", "Show or Hide Captions")))
                if !store.reconnectableTracks.isEmpty {
                    Button { store.reconnectCaptions() } label: {
                        Label(ui("重连字幕", "Reconnect"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                        .help(ui("仅为异常音轨重新连接云端，从下一包音频继续识别", "Resume cloud captions for failed tracks with the next audio packet"))
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                TextField(ui("输入笔记，回车保存到当前录制", "Add a note and press Return"), text: $store.note)
                    .help(Windows.shared.shortcutHint("N", ui("输入笔记", "Add a Note")))
                    .focused($noteFocused)
                    .onChange(of: store.focusNote, initial: true) {
                        if store.focusNote, let live = store.liveID {
                            showMeeting(live)
                            noteFocused = true
                            store.focusNote = false
                        }
                    }
                    .onSubmit {
                        let value = store.note.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty { store.mark(value); store.note = "" }
                    }
                if let meters = store.meters {
                    LiveMeters(meters: meters, paused: store.paused, muted: store.muted)
                }
            }
        }.padding().background(.bar)
    }
}

struct Transcript: View {
    @ObservedObject var store: Store
    let meeting: Meeting
    let results: TranscriptMatches
    @State private var expanded = false
    @State private var editingCue: Cue?
    @State private var focused: String?
    @State private var follow = true

    var live: Bool { store.liveID == meeting.id }
    var body: some View {
        let rows = meeting.cues.withPreviews(live ? Array(store.previews.values) : [])
        let matches = results.ids
        let current = live ? rows.last : meeting.cues.active(at: store.position)
        let active = current?.id
        VStack(spacing: 0) {
            if !matches.isEmpty {
                let hitIndex = matches.firstIndex { $0 == focused } ?? 0
                HStack {
                    Text(ui("匹配 \(hitIndex + 1) / \(matches.count)", "Match \(hitIndex + 1) of \(matches.count)")).monospacedDigit()
                    Spacer()
                    Button { focused = matches[(hitIndex + matches.count - 1) % matches.count] } label: {
                        Image(systemName: "chevron.up")
                    }.help(ui("上一个匹配", "Previous Match"))
                    Button { focused = matches[(hitIndex + 1) % matches.count] } label: {
                        Image(systemName: "chevron.down")
                    }.help(ui("下一个匹配", "Next Match"))
                }.padding(.horizontal).padding(.vertical, 6).background(.bar)
            }
            GeometryReader { geometry in
                TranscriptTable(rows: rows, width: geometry.size.width, language: Interface.shared.language,
                                summary: meeting.summary, expanded: expanded, live: live,
                                playable: meeting.mediaRemovedAt == nil, active: active, focused: focused,
                                follow: follow, target: store.focusCue, onScroll: { follow = false }) { item in
                    if let cue = item {
                        Button { if !live && meeting.mediaRemovedAt == nil { follow = true; store.play(at: cue.time) } } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: cue.track == .mic ? "mic.fill" : cue.track == .system ? "speaker.wave.2.fill" : "bookmark.fill")
                                        .foregroundStyle(cue.track == nil ? Color.orange : Color.accentColor)
                                        .accessibilityHidden(true)
                                    Text(cue.label).fontWeight(.semibold).lineLimit(1)
                                    Text(clock(cue.time)).monospacedDigit().foregroundStyle(.secondary)
                                }.font(.callout)
                                Text(cue.text).font(.body).lineSpacing(4)
                                if let translation = cue.translation { Text(translation).foregroundStyle(.secondary) }
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(focused == cue.id ? Color.yellow.opacity(0.18) :
                                            (active == cue.id ? Color.accentColor.opacity(0.12) : .clear),
                                            in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                        .contextMenu {
                            if !live {
                                Button(cue.track == nil ? ui("编辑笔记…", "Edit Note…") : ui("校正逐字稿…", "Edit Transcript…")) { editingCue = cue }
                            }
                            Button(ui("复制文字", "Copy Text")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(cue.text, forType: .string)
                            }
                        }
                    } else {
                        DisclosureGroup(ui("会议纪要", "Meeting Summary"), isExpanded: $expanded) {
                            ReferenceText(text: References.summary(meeting.summary, cues: meeting.cues)) { index in
                                guard meeting.cues.indices.contains(index) else { return }
                                let cue = meeting.cues[index]
                                store.focusCue = cue.id
                                if meeting.mediaRemovedAt == nil { store.play(at: cue.time) }
                            }
                            .padding(.vertical)
                        }.padding(10)
                    }
                }
            }
            .overlay {
                if rows.isEmpty && meeting.summary.isEmpty {
                    ContentUnavailableView {
                        Label(live ? ui("等待语音…", "Waiting for speech…") : ui("暂无逐字稿", "No transcript"),
                              systemImage: "captions.bubble")
                    } description: {
                        if live {
                            Text(ui("说话时字幕会显示在这里，也可以随时添加笔记。", "Captions appear here as people speak. Add a note at any time."))
                        }
                    }
                }
            }
            .sheet(item: $editingCue) { cue in
                CueEditor(store: store, meeting: meeting.id, original: cue)
            }
            .onChange(of: results, initial: true) { previous, updated in
                focused = updated.selection(after: previous, focused: focused)
                if focused == nil { follow = true }
            }
            .onChange(of: store.focusCue, initial: true) {
                guard let id = store.focusCue, meeting.cues.contains(where: { $0.id == id }) else { return }
                store.focusCue = nil
                follow = meeting.mediaRemovedAt == nil
            }
            .onChange(of: focused) {
                if focused != nil { follow = false }
            }
            .overlay(alignment: .bottomTrailing) {
                if !follow {
                    Button(live ? ui("回到实时", "Jump to Live") : ui("跟随播放", "Follow Playback")) {
                        follow = true
                    }.padding()
                }
            }
        }
    }
}

struct CloudPreferences: View {
    @AppStorage("awsSpeech") var speech = false
    @AppStorage("speechProvider") var speechProvider = SpeechProvider.transcribe
    @AppStorage("region") var region = "us-west-2"
    @AppStorage("profile") var profile = ""
    @AppStorage("model") var model = ""
    @AppStorage("textProvider") var provider = TextProvider.bedrock
    @AppStorage("openAIModel") var openAIModel = ""
    @AppStorage("translate") var translate = false
    @AppStorage("target") var target = "简体中文"
    @AppStorage("summarize") var summarize = false
    @AppStorage("captionMode") var captionMode = "both"

    var body: some View {
        Form {
            Section(ui("实时字幕 · 从下一场录音起生效", "Live Captions · Next recording")) {
                Toggle(ui("云端语音识别", "Use cloud speech recognition"), isOn: $speech)
                if speech {
                    Picker(ui("识别服务", "Speech Service"), selection: $speechProvider) {
                        Text("Amazon Transcribe").tag(SpeechProvider.transcribe)
                        Text("AssemblyAI").tag(SpeechProvider.assemblyAI)
                    }.pickerStyle(.segmented)
                    if speechProvider == .assemblyAI { ServiceKeyEditor(service: .assemblyAI) }
                    Text(ui("麦克风与系统声音分两条流发送到 \(speechProvider.rawValue)，分别计费。自动检测支持普通话和英语切换。", "\(speechProvider.rawValue) receives two separately billed streams for microphone and system audio. Auto-detect supports Mandarin and English."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(ui("使用本机 Whisper，音频保留在本机。", "Whisper processes audio on this Mac.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if (speech && speechProvider == .transcribe) || provider == .bedrock {
                Section("AWS") {
                    TextField(ui("区域", "Region"), text: $region)
                    TextField("AWS Profile", text: $profile, prompt: Text("default"))
                }
            }
            Section(ui("文字服务", "Text Services")) {
                Picker(ui("服务", "Service"), selection: $provider) {
                    Text("Amazon Bedrock").tag(TextProvider.bedrock)
                    Text("OpenAI").tag(TextProvider.openAI)
                }.pickerStyle(.segmented)
                    .onChange(of: provider) {
                        translate = false
                        summarize = false
                    }
                if provider == .bedrock {
                    TextField(ui("Bedrock 模型 ID", "Bedrock Model ID"), text: $model)
                    Text(ui("凭据来自本机 AWS 配置。", "Credentials come from your local AWS configuration.")).font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField(ui("OpenAI 模型 ID", "OpenAI Model ID"), text: $openAIModel)
                    ServiceKeyEditor(service: .openAI)
                }
                Text(ui("切换服务后需重新开启自动翻译和纪要。录制中的会议继续使用原服务。", "After switching services, turn translation and summaries back on as needed. The current recording keeps its original service."))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(ui("翻译定稿字幕", "Translate final captions"), isOn: $translate)
                TextField(ui("目标语言", "Target Language"), text: $target)
                Picker(ui("悬浮字幕", "Floating Captions"), selection: $captionMode) {
                    Text(ui("原文", "Original")).tag("source")
                    Text(ui("双语", "Both")).tag("both")
                    Text(ui("译文", "Translation")).tag("target")
                }
                Toggle(ui("结束后生成纪要、标题和项目", "Generate summary, title and project after recording"), isOn: $summarize)
                Text(ui("翻译向 \(provider.rawValue) 发送定稿文字，纪要发送逐字稿和笔记。按用量计费。", "\(provider.rawValue) receives final captions for translation and transcripts and notes for summaries. Usage charges apply."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).frame(width: 510, height: 580)
    }
}

private struct ServiceKeyEditor: View {
    let service: ServiceKey
    @State private var key = ""
    @State private var message = ""
    @State private var updating = false
    @State private var removing = false

    var body: some View {
        HStack {
            SecureField(ui("\(service.rawValue) 密钥", "\(service.rawValue) Key"), text: $key, prompt: Text(ui("输入新密钥以更新", "Enter a new key")))
            Button(ui("存入钥匙串", "Save to Keychain")) { update(remove: false) }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button(ui("删除…", "Remove…")) { removing = true }
        }
        .disabled(updating)
        .alert(ui("从钥匙串删除 \(service.rawValue) 密钥？", "Remove the \(service.rawValue) key from Keychain?"), isPresented: $removing) {
            Button(ui("取消", "Cancel"), role: .cancel) {}
            Button(ui("删除", "Remove"), role: .destructive) { update(remove: true) }
        }
        if !message.isEmpty { Text(message).font(.caption) }
    }

    private func update(remove: Bool) {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        updating = true
        Task {
            defer { updating = false }
            do {
                if remove { try await service.remove() }
                else { try await service.save(value) }
                key = ""
                message = remove ? ui("密钥已删除。", "Key removed.") : ui("密钥已存入本机钥匙串。", "Key saved to Keychain on this Mac.")
            } catch { message = error.localizedDescription }
        }
    }
}

@MainActor
final class Lifecycle: NSObject, NSApplicationDelegate {
    weak var store: Store?

    func applicationWillFinishLaunching(_ notification: Notification) {
        let mode = UserDefaults.standard.string(forKey: "appearance") ?? ""
        NSApp.appearance = Appearance(rawValue: mode)?.native
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !UserDefaults.standard.bool(forKey: "awsSpeech") else { return }
        // Let Metal compile the local kernels before the first meeting. No audio is sent.
        DispatchQueue.global(qos: .utility).async {
            let whisper = Whisper.bundled
            if whisper.available { try? WhisperSession(whisper).close() }
        }
    }

    func applicationDidUnhide(_ notification: Notification) { Windows.shared.update() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Windows.shared.show()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store else { return .terminateNow }
        let work = store.unfinishedWork
        guard !work.isEmpty || store.pruning != nil || store.correcting != nil else { return .terminateNow }
        if !work.isEmpty {
            let alert = NSAlert()
            alert.window.sharingType = .none
            alert.messageText = ui("还有任务未完成，确定退出吗？", "Quit while tasks are running?")
            alert.informativeText = ui("正在", "In progress — ") + work.joined(separator: ui("、", ", "))
                + ui("。退出时会停止录制并保存录音和剩余字幕。其他未完成的任务将取消，已有结果会保留。", ". Quitting stops recording and saves audio and remaining captions. Other tasks are canceled. Saved results are kept.")
            alert.addButton(withTitle: ui("继续使用", "Keep Working"))
            alert.addButton(withTitle: ui("停止并退出", "Stop and Quit"))
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        Task {
            await store.prepareForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct VideoPoster: View {
    let part: VideoPart
    let play: () -> Void
    @State private var frame: CGImage?

    var body: some View {
        Button(action: play) {
            ZStack {
                Color.black
                if let frame {
                    Image(decorative: frame, scale: 1).resizable().scaledToFit()
                }
                Label(ui("从录屏开始播放 · ", "Play from screen recording · ") + clock(part.time), systemImage: "play.fill")
                    .monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.black.opacity(0.72), in: Capsule())
            }
            .frame(minHeight: 140, maxHeight: 230)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task {
            let preview = try? await part.poster()
            if !Task.isCancelled { frame = preview }
        }
    }
}

struct SeekBar: View {
    @ObservedObject var store: Store
    let duration: Double
    @State private var target: Double?

    var body: some View {
        Text(clock(target ?? store.position)).monospacedDigit()
        Slider(value: Binding(get: { target ?? min(duration, store.position) }, set: { target = $0 }),
               in: 0...max(0.01, duration), onEditingChanged: { editing in
            if !editing, let value = target {
                store.scrub(to: value)
                target = nil
            }
        })
        .accessibilityLabel(ui("播放进度", "Playback Position"))
        .disabled(duration <= 0)
        Text(clock(duration)).monospacedDigit().foregroundStyle(.secondary)
    }
}
