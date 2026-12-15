import SwiftUI

struct StoragePreferences: View {
    @AppStorage("mediaLimitGB") private var limit = 0
    @State private var requested = 20
    @State private var confirming = false
    @State private var usage = ""
    var body: some View {
        Form {
            Section(ui("录音与录屏", "Audio and Video")) {
                LabeledContent(ui("已完成会议的媒体", "Media in completed meetings"), value: usage)
                LabeledContent(ui("保存方式", "Retention"), value: limit == 0 ? ui("永久保存", "Keep forever") : ui("最多约 \(limit) GB", "Up to about \(limit) GB"))
                Stepper(ui("媒体上限  \(requested) GB", "Media limit  \(requested) GB"), value: $requested, in: 1...2000)
                HStack {
                    if limit > 0 {
                        Button(ui("恢复永久保存", "Keep Forever")) { limit = 0 }
                    }
                    Spacer()
                    Button(limit == 0 ? ui("启用上限…", "Set Limit…") : ui("修改上限…", "Change Limit…")) { confirming = true }
                        .disabled(limit == requested)
                }
                Text(ui("默认不清理。启用后，每次录制结束时，依次永久删除最旧的已完成会议的音视频，直到低于上限。不会删除逐字稿、笔记和纪要。播放或导出中的会议会延后处理。", "By default, all media is kept. With a limit, each recording ends with permanent removal of the oldest completed media until usage is below the limit. Transcripts, notes and summaries are kept. Meetings in playback or export are skipped until later."))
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
            .alert(ui("启用自动清理？", "Enable automatic cleanup?"), isPresented: $confirming) {
                Button(ui("取消", "Cancel"), role: .cancel) {}
                Button(ui("启用并允许永久删除媒体", "Allow Permanent Media Deletion"), role: .destructive) { limit = requested }
            } message: {
                Text(ui("下次录制结束时，如果媒体超过 \(requested) GB，最旧会议的音视频将被永久删除，不会进入废纸篓。文字记录保留。", "At the end of the next recording, media over \(requested) GB will be permanently deleted, oldest first. Files will bypass Trash. Text will be kept."))
            }
    }
}
