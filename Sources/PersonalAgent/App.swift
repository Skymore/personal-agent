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
            Button("打开记录库") { Windows.shared.show() }
            Button(store.liveID == nil ? "开始录音" : "停止录音") { store.toggleRecording() }.disabled(store.busy || store.videoBusy)
            if store.liveID != nil {
                Button(store.paused ? "继续" : "暂停") { store.pause() }
                    .disabled(store.busy || store.videoBusy)
                Button(store.muted ? "打开麦克风" : "关闭麦克风") { store.mic() }
                    .disabled(store.busy)
                Button(store.videoSource == nil ? "选择录屏范围…" : "停止录屏") { store.toggleVideo() }
                    .disabled(store.busy || store.videoBusy || store.paused || store.picking)
                Button("标记重点") { store.mark() }.disabled(store.busy)
                Toggle("显示字幕", isOn: $store.captionVisible)
                if !store.reconnectableTracks.isEmpty {
                    Button("重连异常字幕音轨") { store.reconnectCaptions() }
                }
            }
            Divider()
            SettingsLink { Text("设置…") }
            Button("退出") { NSApp.terminate(nil) }.disabled(store.liveID != nil)
        } label: {
            Image(systemName: store.liveID == nil ? "waveform" : "record.circle.fill")
        }

        Settings {
            TabView {
                Preferences().tabItem { Label("通用", systemImage: "gear") }
                StoragePreferences().tabItem { Label("存储", systemImage: "internaldrive") }
                CloudPreferences().tabItem { Label("云服务", systemImage: "cloud") }
            }.padding()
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
        Picker("麦克风", selection: $selected) {
            Text("系统默认").tag("")
            ForEach(devices, id: \.uniqueID) { device in
                Text(device.localizedName).tag(device.uniqueID)
            }
            if !selected.isEmpty && !devices.contains(where: { $0.uniqueID == selected }) {
                Text("所选设备未连接").tag(selected)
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
        Label("已允许", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
    }

    var body: some View {
        Section("录制权限") {
            LabeledContent("麦克风") {
                switch microphone {
                case .authorized: allowed
                case .notDetermined:
                    Button("请求麦克风权限") {
                        Task {
                            _ = await AVCaptureDevice.requestAccess(for: .audio)
                            refresh()
                        }
                    }
                case .restricted: Text("系统限制访问").foregroundStyle(.orange)
                default: Text("未允许").foregroundStyle(.orange)
                }
            }
            LabeledContent("屏幕与系统音频录制") {
                if screen { allowed }
                else if requestedScreen { Text("未允许").foregroundStyle(.orange) }
                else {
                    Button("请求录制权限") {
                        requestedScreen = true
                        screen = CGRequestScreenCaptureAccess()
                    }
                }
            }
            Text("录制系统声音需要第二项权限。只有手动选择录屏范围后才保存画面。请求权限不会开始录制。")
                .font(.callout).foregroundStyle(.secondary)
            if microphone == .denied || (requestedScreen && !screen) {
                Text("在「系统设置 → 隐私与安全性」中允许 Personal Agent 访问对应项目。请按系统提示重新打开应用。")
                    .font(.callout)
                Button("打开系统设置") {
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
            Section("音频 · 下次录制生效") {
                MicrophonePicker()
                Picker("识别语言", selection: $language) {
                    Text("自动检测").tag("auto")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
            }
            RecordingPermissions()
            Section("字幕") {
                Slider(value: $size, in: 14...32, step: 1) { Text("字号  \(Int(size))") }
                Slider(value: $opacity, in: 0.1...1) { Text("背景透明度") }
                Toggle("鼠标穿透", isOn: $clickThrough)
            }
            Section("窗口") {
                Toggle("隐藏 Dock 图标", isOn: Binding(
                    get: { Windows.shared.registered && noDock }, set: { noDock = $0 }))
                    .disabled(!Windows.shared.registered)
                Toggle("隐藏菜单栏图标", isOn: $noMenu)
                if Windows.shared.registered {
                    Text("屏幕共享可能显示浮窗。共享敏感内容前请用 ⌃⌥⌘H 隐藏窗口。")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("隐藏与恢复快捷键不可用，已保留 Dock 入口。共享前请手动关闭浮窗。")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            Section("系统日历") {
                Toggle("结束录音时关联唯一重叠的日程", isOn: Binding(
                    get: { calendarEnabled && SystemCalendar.allowed },
                    set: { enabled in
                        calendarError = ""
                        if !enabled { calendarEnabled = false; return }
                        Task {
                            do {
                                calendarEnabled = try await SystemCalendar.request()
                                if !calendarEnabled { calendarError = "请在系统设置中允许访问日历。" }
                            } catch { calendarError = error.localizedDescription }
                        }
                    }))
                if !calendarError.isEmpty { Text(calendarError).foregroundStyle(.orange) }
            }
            Section("全局快捷键 · ⌃⌥⌘") {
                if !Windows.shared.unavailable.isEmpty {
                    Text("无法注册 " + Windows.shared.unavailable.joined(separator: "、")).foregroundStyle(.orange)
                }
                Text("R 录音／停止　P 暂停／继续　M 麦克风\nV 录屏　B 标记　N 笔记　L 字幕　H 隐藏／恢复")
            }
        }.formStyle(.grouped).frame(width: 460, height: 540)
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
                        ProgressView("导出中").controlSize(.small)
                        Button("取消导出") { store.cancelExport() }
                    }
                }
            }
            ToolbarItem {
                Button { store.toggleRecording() } label: {
                    Label(store.liveID == nil ? "开始录音" : "结束录音",
                          systemImage: store.liveID == nil ? "record.circle" : "stop.fill")
                }.disabled(store.busy || store.videoBusy).tint(.red).buttonStyle(.borderedProminent)
            }
        }
        .alert("删除这场会议？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }),
            presenting: removal) { record in
            Button("取消", role: .cancel) {}
            Button("删除会议", role: .destructive) { store.discard(record.id) }
        } message: { record in
            Text("「" + record.title + "」的媒体目录将移入废纸篓。逐字稿、笔记、纪要及引用本场会议的日报和历史问答将从记录库永久删除。")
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
            Section("记录库") {
                Label("全部会议", systemImage: "waveform").tag("all")
                Label("含重点和笔记", systemImage: "bookmark").tag("notes")
            }
            Section("回顾") {
                Button { recall = true } label: {
                    Label("跨会议问答", systemImage: "text.bubble")
                }.buttonStyle(.plain)
                Button { daily = true } label: {
                    Label("每日总结", systemImage: "calendar")
                }.buttonStyle(.plain)
            }
            Section("项目") {
                ForEach(Set(store.meetings.map(\.project)).sorted(), id: \.self) { name in
                    Label(name.isEmpty ? "未分类" : name, systemImage: "folder").tag("p:" + name)
                }
            }
        }.navigationSplitViewColumnWidth(min: 145, ideal: 175)
            .safeAreaInset(edge: .bottom) {
                SettingsLink { Label("设置", systemImage: "gearshape") }
                    .buttonStyle(.plain).padding().frame(maxWidth: .infinity, alignment: .leading)
            }
    }

    private var records: some View {
        List(results, selection: $store.selected) { meeting in
            VStack(alignment: .leading, spacing: 6) {
                Text(meeting.title).font(.headline).lineLimit(1)
                HStack {
                    Text(meeting.created, style: .date)
                    Spacer()
                    if store.liveID == meeting.id { Text("录制中").foregroundStyle(.red) }
                    else { Text(clock(meeting.duration)).monospacedDigit() }
                }.font(.caption).foregroundStyle(.secondary)
                if let match = hits[meeting.id]?.first {
                    Text(clock(match.time) + " · " + (match.text.localizedCaseInsensitiveContains(term)
                        ? match.text : match.translation ?? match.text))
                        .lineLimit(2).foregroundStyle(.secondary)
                } else {
                    Text(meeting.preview ?? (meeting.finished ? "音频" : "录制片段"))
                        .lineLimit(2).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 6).tag(meeting.id)
        }.navigationSplitViewColumnWidth(min: 210, ideal: 255)
            .searchable(text: $query, prompt: "搜索标题、项目或逐字稿")
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if !store.error.isEmpty {
                HStack {
                    Text(store.error).foregroundStyle(.orange).textSelection(.enabled)
                    Spacer()
                    Button("关闭") { store.error = "" }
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
                    ProgressView("正在读取逐字稿…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Transcript(store: store, meeting: meeting, results: TranscriptMatches(term: term, ids: hits[meeting.id]?.ids ?? []))
                        .id(meeting.id)
                }
            } else {
                ContentUnavailableView {
                    Label("开始一场会议", systemImage: "waveform")
                } description: {
                    Text("按 ⌃⌥⌘R 记录系统声音和麦克风。\n录制前请先征得与会者同意。")
                } actions: {
                    SettingsLink { Label("检查录制权限和麦克风", systemImage: "gearshape") }
                }
            }
        }
    }

    private func header(_ meeting: Meeting) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(meeting.title).font(.title2.bold()).lineLimit(2)
                Button { editing = meeting } label: {
                    Image(systemName: "pencil")
                }.buttonStyle(.plain)
                Spacer()
                Menu {
                    Button("在 Finder 中打开") { store.reveal() }
                    if meeting.id != store.liveID {
                        if store.media?.clips.isEmpty == false && meeting.mediaRemovedAt == nil {
                            Button("用本地 Whisper 补全缺失字幕") { store.fillCaptions(meeting.id) }
                                .disabled(store.liveID != nil || store.busy || store.repairing != nil ||
                                          store.finalizing.contains(meeting.id) || store.pruning == meeting.id)
                        }
                        Button("用 \(provider.rawValue) 生成纪要并发送逐字稿与笔记") { store.summarize(meeting.id) }
                            .disabled(meeting.cues.isEmpty || store.summaryTasks[meeting.id] != nil || store.repairing == meeting.id || store.finalizing.contains(meeting.id))
                        ForEach(store.media?.formats ?? PlaybackFiles.textFormats, id: \.self) { ext in
                            Button("导出 " + ext.uppercased()) { store.export(ext) }
                                .disabled(store.exporting != nil || store.pruning == meeting.id ||
                                          (["md", "srt", "vtt"].contains(ext) && (store.readingTranscript || store.finalizing.contains(meeting.id)
                                           || store.repairing == meeting.id || store.translations[meeting.id] != nil)))
                        }
                        Divider()
                        Button("删除会议…", role: .destructive) { removal = meeting }
                            .disabled(store.exporting == meeting.id || store.pruning == meeting.id || store.repairing == meeting.id || store.finalizing.contains(meeting.id))
                    }
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize()
            }
            Text(meeting.created.formatted() + "   ·   " + (meeting.project.isEmpty ? "未分类" : meeting.project))
                .foregroundStyle(.secondary)
            if let event = meeting.calendarLink {
                Label(event.title, systemImage: "calendar").font(.callout)
                if !event.attendees.isEmpty {
                    Text(event.attendees.joined(separator: "、")).lineLimit(2).foregroundStyle(.secondary)
                }
            }
            if let task = store.summaryTasks[meeting.id] {
                HStack {
                    ProgressView("正在生成纪要…").controlSize(.small)
                    Button("停止生成") { task.cancel() }
                }
            }
            if store.finalizing.contains(meeting.id) {
                ProgressView("正在保存剩余字幕…").controlSize(.small)
            } else if meeting.id != store.liveID && store.translations[meeting.id] != nil {
                HStack {
                    ProgressView("正在翻译剩余字幕…").controlSize(.small)
                    Button("停止翻译") { store.stopTranslation(meeting.id) }
                }
            } else if store.repairing == meeting.id {
                HStack {
                    ProgressView("本地补全字幕", value: store.repairProgress)
                    Button("停止") { store.cancelRepair() }
                }
            }
            if meeting.mediaRemovedAt != nil || meeting.id == store.pruning {
                Label("已按存储设置清理媒体，文字记录仍可使用。", systemImage: "doc.text")
                    .font(.callout).foregroundStyle(.secondary)
            } else if meeting.id != store.liveID && store.media?.playable == false {
                Label("未找到可播放的音视频，仍可查看和导出文字。", systemImage: "doc.text")
                    .font(.callout).foregroundStyle(.secondary)
            } else if meeting.id != store.liveID {
                HStack {
                    Button { store.play() } label: {
                        if store.loading { ProgressView().controlSize(.small).frame(width: 20) }
                        else { Image(systemName: store.playing ? "pause.fill" : "play.fill").frame(width: 20) }
                    }
                    .help(store.loading ? "取消加载" : store.playing ? "暂停播放" : "开始播放")
                    SeekBar(store: store, duration: meeting.duration).id(meeting.id)
                    if store.dualAudio {
                        Picker("回放音轨", selection: $store.solo) {
                            Text("混合").tag(nil as Track?)
                            Text("麦克风").tag(Track.mic as Track?)
                            Text("系统声音").tag(Track.system as Track?)
                        }
                        .pickerStyle(.menu).labelsHidden().fixedSize()
                        .help("仅切换回放音轨，导出仍为混合声音")
                    }
                }
            }
        }.padding(22)
    }

    var controls: some View {
        VStack {
            HStack {
                if let live = store.liveID, store.selected != live {
                    Button { showMeeting(live) } label: { Image(systemName: "arrow.uturn.backward") }
                        .help("返回正在录制的会议").accessibilityLabel("返回正在录制的会议")
                }
                Text(clock(store.elapsed)).monospacedDigit().foregroundStyle(store.paused ? Color.orange : .red)
                Button(store.paused ? "继续" : "暂停") { store.pause() }
                    .disabled(store.busy || store.videoBusy)
                Button { store.mic() } label: { Image(systemName: store.muted ? "mic.slash" : "mic") }
                    .help(store.muted ? "打开麦克风" : "关闭麦克风")
                    .accessibilityLabel(store.muted ? "打开麦克风" : "关闭麦克风")
                Button { store.toggleVideo() } label: {
                    Image(systemName: store.videoSource == nil ? "video" : "video.fill")
                }.disabled(store.paused || store.videoBusy || store.busy)
                    .help(store.videoSource == nil ? "选择录屏范围" : "停止录屏")
                    .accessibilityLabel(store.videoSource == nil ? "选择录屏范围" : "停止录屏")
                Button { store.mark() } label: { Image(systemName: "bookmark") }
                    .help("在当前录制中标记重点").accessibilityLabel("标记重点")
                Toggle("字幕", isOn: $store.captionVisible).toggleStyle(.switch)
                if !store.reconnectableTracks.isEmpty {
                    Button("重连字幕") { store.reconnectCaptions() }
                        .help("仅为异常音轨重新连接云端，从下一包音频继续识别")
                }
                Spacer()
            }
            HStack(spacing: 12) {
                TextField("输入笔记，回车保存到当前录制", text: $store.note)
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
    @State private var summary = AttributedString()
    @State private var editingCue: Cue?
    @State private var focused: String?
    @State private var follow = true

    var live: Bool { store.liveID == meeting.id }
    var body: some View {
        let rows = meeting.cues.withPreviews(live ? Array(store.previews.values) : [])
        let matches = results.ids
        let current = live ? rows.last : meeting.cues.active(at: store.position)
        let active = current?.id
        ScrollViewReader { proxy in
            if !matches.isEmpty {
                let hitIndex = matches.firstIndex { $0 == focused } ?? 0
                HStack {
                    Text("匹配 \(hitIndex + 1) / \(matches.count)").monospacedDigit()
                    Spacer()
                    Button { focused = matches[(hitIndex + matches.count - 1) % matches.count] } label: {
                        Image(systemName: "chevron.up")
                    }.help("上一个匹配")
                    Button { focused = matches[(hitIndex + 1) % matches.count] } label: {
                        Image(systemName: "chevron.down")
                    }.help("下一个匹配")
                }.padding(.horizontal).padding(.vertical, 6).background(.bar)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if !meeting.summary.isEmpty {
                        DisclosureGroup("会议纪要") {
                            ReferenceText(text: summary) { index in
                                guard meeting.cues.indices.contains(index) else { return }
                                let cue = meeting.cues[index]
                                store.focusCue = cue.id
                                if meeting.mediaRemovedAt == nil { store.play(at: cue.time) }
                            }
                            .padding(.vertical)
                            .onChange(of: meeting.summary, initial: true) {
                                summary = References.summary(meeting.summary, cues: meeting.cues)
                            }
                            .onChange(of: meeting.cues.count) {
                                summary = References.summary(meeting.summary, cues: meeting.cues)
                            }
                        }.padding(10)
                    }
                    ForEach(rows) { cue in
                        Button { if !live && meeting.mediaRemovedAt == nil { follow = true; store.play(at: cue.time) } } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(cue.label).bold()
                                    Text(clock(cue.time)).monospacedDigit()
                                }.font(.caption).foregroundStyle(cue.track == nil ? Color.orange : Color.secondary)
                                Text(cue.text).font(.body).lineSpacing(4)
                                if let translation = cue.translation { Text(translation).foregroundStyle(.secondary) }
                            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(focused == cue.id ? Color.yellow.opacity(0.18) :
                                            (active == cue.id ? Color.accentColor.opacity(0.12) : .clear),
                                            in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain).id(cue.id)
                        .contextMenu {
                            if !live {
                                Button(cue.track == nil ? "编辑笔记…" : "校正逐字稿…") { editingCue = cue }
                            }
                            Button("复制文字") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(cue.text, forType: .string)
                            }
                        }
                    }
                }.padding(12)
            }
            .sheet(item: $editingCue) { cue in
                CueEditor(store: store, meeting: meeting.id, original: cue)
            }
            .onChange(of: results, initial: true) { previous, updated in
                focused = updated.selection(after: previous, focused: focused)
                if focused == nil {
                    follow = true
                    if live, let active { proxy.scrollTo(active, anchor: .bottom) }
                }
            }
            .onChange(of: store.focusCue, initial: true) {
                guard let id = store.focusCue, meeting.cues.contains(where: { $0.id == id }) else { return }
                store.focusCue = nil
                follow = meeting.mediaRemovedAt == nil
                proxy.scrollTo(id, anchor: .center)
            }
            .onChange(of: focused) {
                if let focused { follow = false; proxy.scrollTo(focused, anchor: .center) }
            }
            .onScrollPhaseChange { _, phase in if phase == .interacting { follow = false } }
            .onChange(of: current) {
                if follow, let active { proxy.scrollTo(active, anchor: live ? .bottom : .center) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !follow {
                    Button(live ? "回到实时" : "跟随播放") {
                        follow = true
                        if let active { proxy.scrollTo(active) }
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
            Section("实时字幕 · 从下一场录音起生效") {
                Toggle("云端语音识别", isOn: $speech)
                if speech {
                    Picker("识别服务", selection: $speechProvider) {
                        Text("Amazon Transcribe").tag(SpeechProvider.transcribe)
                        Text("AssemblyAI").tag(SpeechProvider.assemblyAI)
                    }.pickerStyle(.segmented)
                    if speechProvider == .assemblyAI { ServiceKeyEditor(service: .assemblyAI) }
                    Text("麦克风与系统声音分两条流发送到 \(speechProvider.rawValue)，分别计费。自动检测支持普通话和英语切换。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("使用本机 Whisper，音频保留在本机。").font(.caption).foregroundStyle(.secondary)
                }
            }
            if (speech && speechProvider == .transcribe) || provider == .bedrock {
                Section("AWS") {
                    TextField("区域", text: $region)
                    TextField("AWS Profile", text: $profile, prompt: Text("default"))
                }
            }
            Section("文字服务") {
                Picker("服务", selection: $provider) {
                    Text("Amazon Bedrock").tag(TextProvider.bedrock)
                    Text("OpenAI").tag(TextProvider.openAI)
                }.pickerStyle(.segmented)
                    .onChange(of: provider) {
                        translate = false
                        summarize = false
                    }
                if provider == .bedrock {
                    TextField("Bedrock 模型 ID", text: $model)
                    Text("凭据来自本机 AWS 配置。").font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("OpenAI 模型 ID", text: $openAIModel)
                    ServiceKeyEditor(service: .openAI)
                }
                Text("切换服务后需重新开启自动翻译和纪要。录制中的会议继续使用原服务。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("翻译定稿字幕", isOn: $translate)
                TextField("目标语言", text: $target)
                Picker("悬浮字幕", selection: $captionMode) {
                    Text("原文").tag("source")
                    Text("双语").tag("both")
                    Text("译文").tag("target")
                }
                Toggle("结束后生成纪要、标题和项目", isOn: $summarize)
                Text("翻译向 \(provider.rawValue) 发送定稿文字，纪要发送逐字稿和笔记。按用量计费。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).frame(width: 490, height: 580)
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
            SecureField("\(service.rawValue) 密钥", text: $key, prompt: Text("输入新密钥以更新"))
            Button("存入钥匙串") { update(remove: false) }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("删除…") { removing = true }
        }
        .disabled(updating)
        .alert("从钥匙串删除 \(service.rawValue) 密钥？", isPresented: $removing) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { update(remove: true) }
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
                message = remove ? "密钥已删除。" : "密钥已存入本机钥匙串。"
            } catch { message = error.localizedDescription }
        }
    }
}

@MainActor
final class Lifecycle: NSObject, NSApplicationDelegate {
    weak var store: Store?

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
            alert.messageText = "还有任务未完成，确定退出吗？"
            alert.informativeText = "正在" + work.joined(separator: "、")
                + "。退出时会停止录制并保存录音和剩余字幕。其他未完成的任务将取消，已有结果会保留。"
            alert.addButton(withTitle: "继续使用")
            alert.addButton(withTitle: "停止并退出")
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
                Label("从录屏开始播放 · " + clock(part.time), systemImage: "play.fill")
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
        .accessibilityLabel("播放进度")
        .disabled(duration <= 0)
        Text(clock(duration)).monospacedDigit().foregroundStyle(.secondary)
    }
}
