import SwiftUI

struct RecallView: View {
    let meetings: [Meeting]
    let open: (Evidence) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var sources: [Evidence] = []
    @State private var answer = ""
    @State private var project: String?
    @State private var scope = 0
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
                Label("跨会议问答", systemImage: "text.bubble").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("项目", selection: $project) {
                    Text("全部项目").tag(nil as String?)
                    ForEach(Set(meetings.map(\.project)).sorted(), id: \.self) { name in
                        Text(name.isEmpty ? "未分类" : name).tag(Optional(name))
                    }
                }
                Picker("时间", selection: $scope) {
                    Text("全部时间").tag(0)
                    Text("今天").tag(1)
                    Text("近 7 天").tag(7)
                    Text("近 30 天").tag(30)
                }
            }.disabled(working)
            HStack {
                TextField("例如：为什么决定使用 SQLite？", text: $question)
                    .textFieldStyle(.roundedBorder).onSubmit { search() }
                Button("本地查找") { search() }.disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                        ContentUnavailableView(searched ? "未找到匹配的字幕或笔记" : "先在本地查找资料",
                            systemImage: "text.magnifyingglass",
                            description: Text(searched ? "试试项目中的具体人名或关键词。" : "可以直接回放原话，也可以将检索到的片段发送给 Bedrock。"))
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
                Text("只发送问题与上方列出的会议片段。按 AWS 用量计费。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("发送给 Bedrock 回答") { ask() }.buttonStyle(.borderedProminent)
                    .disabled(sources.isEmpty || working)
            }
        }.frame(width: 630, height: 520).padding(24)
            .onChange(of: question) { clear() }
            .onChange(of: project) { clear() }
            .onChange(of: scope) { clear() }
    }

    private func clear() {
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
        Task {
            defer { working = false }
            do {
                sources = try await Task.detached(priority: .userInitiated) {
                    try Recall.retrieve(query, meetings: records, root: root)
                }.value
                searched = true
            } catch { self.error = error.localizedDescription }
        }
    }

    private func ask() {
        working = true
        error = ""
        Task {
            defer { working = false }
            do { answer = try await CloudOptions().converse(Recall.prompt(question: question, sources: sources)) }
            catch { self.error = error.localizedDescription }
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
