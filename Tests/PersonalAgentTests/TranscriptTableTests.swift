import SwiftUI

@MainActor
func transcriptTableChecks() async throws {
    _ = NSApplication.shared
    let cues = (0..<20_000).map { i in
        Cue(id: String(i), time: Double(i), end: Double(i + 1), track: .mic, text: "会议记录 \(i)")
    }
    var scrolled = false
    func transcript(live: Bool = false, active: Int? = nil, follow: Bool = true,
                    focused: Int? = nil, preview: String? = nil) -> some View {
        let drafts = preview.map { [Cue(id: "draft", time: 20_000, end: 20_001, track: .system, text: $0)] } ?? []
        return TranscriptTable(rows: cues.withPreviews(drafts), width: 420, language: .english,
                               summary: "Summary", expanded: false, live: live, playable: true,
                               active: active.map(String.init), focused: focused.map(String.init),
                               follow: follow, target: nil, onScroll: { scrolled = true }) { item in
            Text(item?.text ?? "Summary").padding(10)
        }
    }
    let frame = NSRect(x: 0, y: 0, width: 420, height: 300)
    let host = NSHostingView(rootView: transcript())
    host.sizingOptions = []
    host.frame = frame
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    try await Task.sleep(for: .milliseconds(40))
    host.layoutSubtreeIfNeeded()
    func findTable(_ view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.compactMap(findTable).first
    }
    let table = findTable(host)!
    func visible(_ row: Int) -> Bool {
        host.layoutSubtreeIfNeeded()
        return table.visibleRect.insetBy(dx: -1, dy: -1).contains(table.rect(ofRow: row))
    }
    precondition(table.numberOfRows == 20_001 && visible(0))
    host.rootView = transcript(active: 19_980)
    precondition(visible(19_981))
    host.rootView = transcript(active: 19_981, follow: false, focused: 123)
    precondition(visible(124))
    host.rootView = transcript(active: 19_990, follow: false, focused: 123)
    precondition(visible(124) && !visible(19_991))
    host.rootView = transcript(live: true, preview: "Draft")
    precondition(visible(20_001))
    let height = table.rect(ofRow: 20_001).height
    host.rootView = transcript(live: true, preview: String(repeating: "会议 meeting ", count: 26))
    precondition(visible(20_001) && table.rect(ofRow: 20_001).height > height)
    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: table.enclosingScrollView)
    precondition(scrolled)
    let long = String(repeating: "会议 meeting ", count: 120)
    host.rootView = transcript(live: true, follow: false, focused: 100, preview: "Draft")
    precondition(visible(101))
    host.rootView = transcript(live: true, follow: false, focused: 100, preview: long)
    precondition(visible(101))
    for preview in [long, long + long] {
        host.rootView = transcript(live: true, preview: preview)
        host.layoutSubtreeIfNeeded()
        let last = table.rect(ofRow: 20_001)
        precondition(last.height > table.visibleRect.height && abs(last.maxY - table.visibleRect.maxY) <= 1,
                     "latest words hidden below the visible transcript")
    }
    host.rootView = transcript(live: true, preview: "Final")
    precondition(visible(20_001))
    print("PASS native transcript follows 20000 cues, search, manual scroll and oversized live previews")
}
