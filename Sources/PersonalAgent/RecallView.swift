import SwiftUI

struct RecallView: View {
    let meetings: [Meeting]
    let open: (Evidence) -> Void
    @AppStorage("textProvider") private var provider = TextProvider.bedrock
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var sources: [Evidence] = []
    @State private var answer = ""
    @State private var project: String?
    @State private var scope = 0
    @State private var history: [SavedAnswer] = []
    @State private var selectedAnswer: UUID?
    @State private var deleting = false
    @State private var job: Task<Void, Never>?
    @State private var working = false
    @State private var searched = false
    @State private var error = ""

    private var filtered: [Meeting] {
        let start = Calendar.current.date(byAdding: .day, value: 1 - scope,
                                          to: Calendar.current.startOfDay(for: Date()))!
        return meetings.filter {
            (project == nil || $0.project == project) && (scope == 0 || $0.created >= start)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(ui("跨会议问答", "Ask Meetings"), systemImage: "text.bubble").font(.title2.bold())
                Spacer()
                if !history.isEmpty {
                    Menu(ui("历史问答", "Previous Questions")) {
                        ForEach(history) { saved in
                            Button(saved.created.formatted(date: .numeric, time: .shortened) + " · " +
                                   String(saved.question.prefix(40))) { restore(saved) }
                        }
                    }.fixedSize().disabled(working)
                }
                if selectedAnswer != nil {
                    Button(role: .destructive) { deleting = true } label: {
                        Image(systemName: "trash")
                    }.help(ui("删除这条问答", "Delete this answer"))
                }
                Button(ui("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker(ui("项目", "Projects"), selection: $project) {
                    Text(ui("全部项目", "All Projects")).tag(nil as String?)
                    ForEach(Set(meetings.map(\.project)).sorted(), id: \.self) { name in
                        Text(name.isEmpty ? ui("未分类", "Unassigned") : name).tag(Optional(name))
                    }
                }
                Picker(ui("时间", "Date Range"), selection: $scope) {
                    Text(ui("全部时间", "All Time")).tag(0)
                    Text(ui("今天", "Today")).tag(1)
                    Text(ui("近 7 天", "Last 7 Days")).tag(7)
                    Text(ui("近 30 天", "Last 30 Days")).tag(30)
                }
            }.disabled(working)
            HStack {
                TextField(ui("例如，为什么决定使用 SQLite？", "Why did we choose SQLite?"), text: Binding(
                    get: { question }, set: { question = $0; clear() }))
                    .textFieldStyle(.roundedBorder).onSubmit { search() }
                Button(ui("本地查找", "Search Locally")) { search() }.disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.disabled(working)
            if !error.isEmpty { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !answer.isEmpty {
                        ReferenceText(text: References.answer(answer, count: sources.count)) { index in
                            if sources.indices.contains(index) { open(sources[index]) }
                        }
                        Divider()
                    }
                    if sources.isEmpty && !working {
                        ContentUnavailableView(searched ? ui("未找到匹配的字幕或笔记", "No matching captions or notes") : ui("先在本地查找资料", "Search your meetings first"),
                            systemImage: "text.magnifyingglass",
                            description: Text(searched ? ui("试试项目中的具体人名或关键词。", "Try a name or a specific keyword from the project.") : ui("可以直接回放原话，也可以将检索到的片段发送给 \(provider.rawValue)。", "Replay the original audio or send selected excerpts to \(provider.rawValue).")))
                    }
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                        Button { open(source) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Label("[\(index + 1)] " + source.heading, systemImage: "play.circle")
                                    .font(.callout).foregroundStyle(Color.accentColor)
                                Text(source.cue.text)
                                if let translation = source.cue.translation { Text(translation).foregroundStyle(.secondary) }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text(selectedAnswer == nil ? ui("只发送问题与所列片段。按用量计费。回答与来源索引保存在本机。", "Only the question and listed excerpts are sent. Usage charges apply. Answers and source links are saved locally.") :
                     ui("显示已保存的回答。来源展示当前逐字稿，校正后可能与原回答有出入。", "Saved answer. Sources show the latest transcript and may reflect later edits."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(ui("发送给 \(provider.rawValue) 回答", "Ask \(provider.rawValue)")) { ask() }.buttonStyle(.borderedProminent)
                    .disabled(sources.isEmpty || working || selectedAnswer != nil)
            }
        }.frame(width: 630, height: 520).padding(24)
            .onAppear {
                do { history = try Library.local.catalog.answers() }
                catch { self.error = error.localizedDescription }
            }
            .onDisappear { job?.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in job?.cancel() }
            .alert(ui("删除这条问答？", "Delete this question and answer?"), isPresented: $deleting) {
                Button(ui("取消", "Cancel"), role: .cancel) {}
                Button(ui("删除", "Remove"), role: .destructive) { removeAnswer() }
            } message: { Text(ui("将永久删除问题和回答。来源会议及逐字稿会保留。", "The question and answer will be permanently deleted. Source meetings and transcripts will be kept.")) }
            .onChange(of: project) { clear() }
            .onChange(of: scope) { clear() }
    }

    private func restore(_ entry: SavedAnswer) {
        clear()
        do {
            sources = try entry.resolve(in: Library.local.catalog, meetings: meetings)
            question = entry.question
            answer = entry.text
            selectedAnswer = entry.id
        } catch { self.error = ui("无法读取这条回答的来源会议。", "Couldn’t load the source meetings for this answer.") }
    }

    private func removeAnswer() {
        guard let selectedAnswer else { return }
        do {
            try Library.local.catalog.removeAnswer(selectedAnswer)
            history.removeAll { $0.id == selectedAnswer }
            question = ""
            clear()
        } catch { self.error = error.localizedDescription }
    }

    private func clear() {
        selectedAnswer = nil
        searched = false
        sources = []
        answer = ""
        error = ""
    }

    private func search() {
        let query = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !working else { return }
        clear()
        working = true
        let records = filtered
        let root = Library.local.root
        job = Task {
            defer { working = false }
            do {
                let matches = try await Recall.retrieve(query, meetings: records, root: root)
                try Task.checkCancellation()
                sources = matches
                searched = true
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    private func ask() {
        let options = CloudOptions()
        working = true
        error = ""
        job = Task {
            defer { working = false }
            do {
                let response = try await options.converse(Recall.prompt(question: question, sources: sources))
                try Task.checkCancellation()
                answer = response
                let entry = SavedAnswer(question: question, text: response, evidence: sources)
                try Library.local.catalog.save(entry)
                history.insert(entry, at: 0)
                selectedAnswer = entry.id
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct ReferenceText: View {
    let text: AttributedString
    let jump: (Int) -> Void

    var body: some View {
        Text(text)
            .lineSpacing(4)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "personal-agent", url.host == "source",
                      let index = Int(url.lastPathComponent) else { return .discarded }
                jump(index)
                return .handled
            })
    }
}
