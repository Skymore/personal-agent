import SwiftUI

struct StoragePreferences: View {
    @AppStorage("mediaLimitGB") private var limit = 0
    @State private var requested = 20
    @State private var confirming = false
    @State private var usage = ""
    var body: some View {
        Form {
            Section("录音与录屏") {
                LabeledContent("已完成会议的媒体", value: usage)
                LabeledContent("保存方式", value: limit == 0 ? "永久保存" : "最多约 \(limit) GB")
                Stepper("媒体上限  \(requested) GB", value: $requested, in: 1...2000)
                HStack {
                    if limit > 0 {
                        Button("恢复永久保存") { limit = 0 }
                    }
                    Spacer()
                    Button(limit == 0 ? "启用上限…" : "修改上限…") { confirming = true }
                        .disabled(limit == requested)
                }
                Text("默认不清理。启用后，每次录制结束时，依次永久删除最旧的已完成会议的音视频，直到低于上限。不会删除逐字稿、笔记和纪要。播放或导出中的会议会延后处理。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).frame(width: 460, height: 330)
            .task {
                if limit > 0 { requested = limit }
                do {
                    let batches = try await MediaBatch.scan(Library.local.catalog.meetings(), library: .local)
                    usage = ByteCountFormatter.string(fromByteCount: batches.reduce(0) { $0 + $1.bytes }, countStyle: .file)
                } catch { usage = error.localizedDescription }
            }
            .alert("启用自动清理？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("启用并允许永久删除媒体", role: .destructive) { limit = requested }
            } message: {
                Text("下次录制结束时，如果媒体超过 \(requested) GB，最旧会议的音视频将被永久删除，不会进入废纸篓。文字记录保留。")
            }
    }
}
