import SwiftUI

struct ReportView: View {
    @ObservedObject var store: Store
    let open: (UUID) -> Void
    @AppStorage("textProvider") private var provider = TextProvider.bedrock
    @Environment(\.dismiss) private var dismiss
    @State private var date = Date()
    @State private var report: DailyReport?
    @State private var generating = false
    @State private var error = ""
    @State private var job: Task<Void, Never>?

    var body: some View {
        let sources = DailyReport.sources(on: date, meetings: store.meetings, excluding: store.liveID)
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("每日总结", systemImage: "calendar").font(.title2.bold())
                Spacer()
                DatePicker("日期", selection: $date, displayedComponents: .date).labelsHidden().disabled(generating)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if !error.isEmpty { Text(error).foregroundStyle(.orange) }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let report {
                        Text("生成于 " + report.created.formatted()).font(.caption).foregroundStyle(.secondary)
                        ForEach(report.projects) { group in
                            Text(group.name).font(.title3.bold())
                            Text(group.text).lineSpacing(4).textSelection(.enabled)
                            ForEach(group.meetings, id: \.self) { id in
                                if let meeting = store.meetings.first(where: { $0.id == id }) {
                                    Button { open(id) } label: {
                                        Label(meeting.title, systemImage: "waveform")
                                    }.buttonStyle(.link)
                                }
                            }
                            Divider()
                        }
                    } else if sources.isEmpty {
                        ContentUnavailableView("当天没有可总结的记录", systemImage: "calendar",
                            description: Text("选择有逐字稿、笔记或会议纪要的日期。"))
                    } else {
                        ForEach(sources) { meeting in
                            HStack {
                                Text(meeting.created, style: .time).foregroundStyle(.secondary)
                                Text(meeting.title)
                                Spacer()
                                Text(meeting.project.isEmpty ? "未分类" : meeting.project).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("生成时会将当天 \(sources.count) 场会议的标题、项目和纪要发送给 \(provider.rawValue)。没有纪要时发送逐字稿与笔记。每个项目单独请求，按用量计费。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if let report {
                    Button("复制 Markdown") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report.markdown, forType: .string)
                    }
                }
                Spacer()
                if generating {
                    ProgressView().controlSize(.small)
                    Text("正在按项目整理…")
                }
                Button(report == nil ? "生成工作总结" : "重新生成") { generate(sources) }
                    .buttonStyle(.borderedProminent).disabled(generating || sources.isEmpty)
            }
        }.frame(width: 580, height: 490).padding(24)
            .onChange(of: date, initial: true) {
                error = ""
                report = nil
                do { report = try Library.local.catalog.report(day: DailyReport.key(date)) }
                catch { self.error = error.localizedDescription }
            }
            .onDisappear { job?.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in job?.cancel() }
    }

    private func generate(_ sources: [Meeting]) {
        let day = DailyReport.key(date)
        let options = CloudOptions()
        generating = true
        error = ""
        job = Task {
            defer { generating = false }
            do {
                let result = try await DailyReport.make(day: day, meetings: sources,
                    root: Library.local.root, complete: options.converse)
                try Task.checkCancellation()
                try Library.local.catalog.save(result)
                report = result
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }
}
