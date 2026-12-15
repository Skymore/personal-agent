import SwiftUI

// Jump directly to a row in long recordings. Resolving a distant SwiftUI scroll
// target can lay out every preceding subtitle on the main thread.
struct TranscriptTable<Row: View>: NSViewRepresentable {
    let rows: TranscriptRows
    let width: CGFloat
    let language: InterfaceLanguage
    let summary: String
    let expanded: Bool
    let live: Bool
    let playable: Bool
    let active: String?
    let focused: String?
    let follow: Bool
    let target: String?
    let onScroll: () -> Void
    @ViewBuilder let content: (Cue?) -> Row

    private var offset: Int { summary.isEmpty ? 0 : 1 }
    private var count: Int { offset + rows.count }
    private func cue(_ row: Int) -> Cue? { row >= offset && row < count ? rows[row - offset] : nil }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let table = NSTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.usesAutomaticRowHeights = true
        table.rowHeight = 75
        table.intercellSpacing = NSSize(width: 0, height: 8)
        let column = NSTableColumn(identifier: .init("transcript"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        scroll.documentView = table
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.userScrolled),
                                               name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let table = scroll.documentView as! NSTableView
        let coordinator = context.coordinator
        let old = coordinator.parent
        coordinator.parent = self
        if table.numberOfRows != count { table.noteNumberOfRowsChanged() }

        var resize = width != old.width || language != old.language || summary != old.summary ||
            expanded != old.expanded || (expanded && count != old.count)
        var changed = IndexSet()
        for row in Range(table.rows(in: table.visibleRect)) ?? 0..<0 where row < count {
            guard let current = cue(row) else { continue }
            let id = current.id
            if current != old.cue(row) || playable != old.playable || live != old.live ||
                (active != old.active && (id == active || id == old.active)) ||
                (focused != old.focused && (id == focused || id == old.focused)) {
                changed.insert(row)
            }
        }
        if !resize && !changed.isEmpty {
            table.reloadData(forRowIndexes: changed, columnIndexes: [0])
            // A partial reload preserves cached heights, including for a growing preview.
            resize = changed.contains { row in
                guard let view = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return false }
                return abs(view.intrinsicContentSize.height - table.frameOfCell(atColumn: 0, row: row).height) > 1
            }
        }
        if resize {
            table.reloadData()
            table.layoutSubtreeIfNeeded()
        }

        let destination: Int
        var followingLive = false
        if let id = target ?? (focused != old.focused ? focused : nil),
           let index = rows.firstIndex(where: { $0.id == id }) {
            destination = index + offset
        } else if follow, live, count > 0 {
            destination = count - 1
            followingLive = true
        } else if follow, !live, let active, !old.follow || active != old.active,
                  let index = rows.firstIndex(where: { $0.id == active }) {
            destination = index + offset
        } else { return }

        func reveal() {
            let frame = table.rect(ofRow: destination)
            if followingLive && frame.height > table.visibleRect.height {
                // AppKit aligns an oversized row at the top, hiding newly arriving words.
                table.scrollToVisible(NSRect(x: frame.minX, y: frame.maxY - 1, width: 1, height: 1))
            } else {
                table.scrollRowToVisible(destination)
            }
        }

        // The first jump uses estimated heights. Finish after wrapping bilingual text.
        reveal()
        table.layoutSubtreeIfNeeded()
        if !table.visibleRect.contains(table.rect(ofRow: destination)) { reveal() }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: TranscriptTable
        init(_ parent: TranscriptTable) { self.parent = parent }
        @objc func userScrolled() { parent.onScroll() }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.count }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let content = parent.content(parent.cue(row))
            let view = NSHostingView(rootView: content.padding(.horizontal, 10)
                .frame(width: parent.width, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .environment(\.locale, Locale(identifier: parent.language.rawValue)))
            view.sizingOptions = [.intrinsicContentSize]
            return view
        }
    }
}
