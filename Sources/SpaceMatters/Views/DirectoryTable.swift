import SwiftUI
import AppKit

/// The directory outline, backed by a native `NSTableView`.
///
/// Why AppKit and not SwiftUI's `List`: keyboard navigation (arrows, ←/→ to
/// fold, ⏎ to open, ⌘⌫ to trash, type-select), multi-selection and reliable
/// first-responder focus are *deterministic* on `NSTableView` and were found not
/// to be a bolt-on onto a `List` with custom-content rows (see SPEC-01). The row
/// visuals are still the existing SwiftUI `OutlineRowView`, hosted per row, so
/// there's zero visual regression — only the container changed.
struct DirectoryTable: NSViewRepresentable {
    let controller: ScanController
    let rows: [ScanController.OutlineRow]
    let theme: Theme
    /// Bumps whenever the controller refreshes, so live sizes repaint.
    let version: UInt64
    /// Ask before a permanent delete, or before a big move to the Trash.
    let requestDelete: (ScanController.DeletionTarget) -> Void
    let requestTrash: ([ScanController.DeletionTarget]) -> Void
    let reportError: (String) -> Void
    let quickLook: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller, theme: theme,
                    requestDelete: requestDelete, requestTrash: requestTrash,
                    reportError: reportError, quickLook: quickLook)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coord = context.coordinator

        let table = MacDirTableView()
        table.coord = coord
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = false
        table.selectionHighlightStyle = .none // OutlineRowView draws its own selection
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.rowHeight = OutlineRowView.rowHeight(theme)
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.gridStyleMask = []
        table.dataSource = coord
        table.delegate = coord
        table.target = coord
        table.doubleAction = #selector(Coordinator.tableDoubleClicked)

        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        coord.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false

        coord.update(rows: rows) // initial fill
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.controller = controller
        coord.theme = theme
        coord.requestDelete = requestDelete
        coord.requestTrash = requestTrash
        coord.reportError = reportError
        coord.quickLook = quickLook
        coord.applyRowHeight()
        coord.update(rows: rows)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var controller: ScanController
        var theme: Theme
        var requestDelete: (ScanController.DeletionTarget) -> Void
        var requestTrash: ([ScanController.DeletionTarget]) -> Void
        var reportError: (String) -> Void
        var quickLook: (URL) -> Void

        weak var table: MacDirTableView?
        private(set) var rows: [ScanController.OutlineRow] = []
        private var rowIDs: [ScanController.RowID] = []
        private var rowIndexByID: [ScanController.RowID: Int] = [:]
        /// Suppress delegate → controller pushes while *we* mutate the selection.
        private var applyingSelection = false
        private var hoveredRow = -1

        init(controller: ScanController, theme: Theme,
             requestDelete: @escaping (ScanController.DeletionTarget) -> Void,
             requestTrash: @escaping ([ScanController.DeletionTarget]) -> Void,
             reportError: @escaping (String) -> Void,
             quickLook: @escaping (URL) -> Void) {
            self.controller = controller
            self.theme = theme
            self.requestDelete = requestDelete
            self.requestTrash = requestTrash
            self.reportError = reportError
            self.quickLook = quickLook
        }

        // MARK: Refresh

        func update(rows newRows: [ScanController.OutlineRow]) {
            guard let table else { return }
            let newIDs = newRows.map(\.id)
            let structureChanged = newIDs != rowIDs
            rows = newRows
            rowIDs = newIDs
            if structureChanged {
                // O(1) id→row projection for selection sync and reveal-scroll: a
                // linear firstIndex per selected id turns ⌘A on a big list into
                // O(N²) per update.
                rowIndexByID = Dictionary(newIDs.enumerated().map { ($1, $0) },
                                          uniquingKeysWith: { first, _ in first })
            }

            applyingSelection = true
            if structureChanged {
                table.reloadData()
            } else {
                refreshVisibleCells()
            }
            applySelectionFromController()
            applyingSelection = false

            scrollToRevealTargetIfNeeded()
        }

        /// Follow the interface size, keeping the row at the top of the list there.
        func applyRowHeight() {
            let height = OutlineRowView.rowHeight(theme)
            guard let table, table.rowHeight != height else { return }
            let visible = table.rows(in: table.visibleRect)
            table.rowHeight = height
            // Rows prepared just outside the visible ones keep the old text
            // otherwise; `update` puts the selection back.
            applyingSelection = true
            table.reloadData()
            applyingSelection = false
            guard visible.length > 0, visible.location > 0 else { return }
            table.scroll(NSPoint(x: 0, y: table.rect(ofRow: visible.location).minY))
        }

        private func refreshVisibleCells() {
            guard let table else { return }
            let visible = table.rows(in: table.visibleRect)
            guard visible.length > 0 else { return }
            for r in visible.location..<(visible.location + visible.length) where r >= 0 && r < rows.count {
                if let cell = table.view(atColumn: 0, row: r, makeIfNecessary: false) as? DirectoryRowCell {
                    cell.configure(makeRowView(r))
                }
            }
        }

        private func applySelectionFromController() {
            guard let table else { return }
            let want = IndexSet(controller.selectedRowIDs.compactMap { rowIndexByID[$0] })
            if table.selectedRowIndexes != want {
                table.selectRowIndexes(want, byExtendingSelection: false)
            }
        }

        private func scrollToRevealTargetIfNeeded() {
            guard let target = controller.revealTarget, let table else { return }
            if let idx = rowIndexByID[.dir(ObjectIdentifier(target))] {
                table.scrollRowToVisible(idx)
            }
            // Clear async to avoid mutating observable state during a view update.
            DispatchQueue.main.async { [weak controller] in controller?.revealTarget = nil }
        }

        func makeRowView(_ index: Int) -> OutlineRowView {
            let row = rows[index]
            let isDirty: Bool
            if case .directory(let node) = row.kind { isDirty = controller.isDirty(node) } else { isDirty = false }
            // Resolved here, at row-build time, so it becomes part of the
            // value SwiftUI diffs (inherited from the nearest annotated
            // ancestor, the same rule the maps use).
            var verdict: VerdictNote?
            if case .directory(let node) = row.kind { verdict = controller.verdict(for: node) }
            return OutlineRowView(
                row: row,
                isSelected: controller.selectedRowIDs.contains(row.id),
                isHovered: index == hoveredRow,
                isDirty: isDirty,
                verdict: verdict,
                controller: controller,
                theme: theme
            )
        }

        // MARK: Hover

        func setHovered(_ row: Int) {
            guard row != hoveredRow else { return }
            let old = hoveredRow
            hoveredRow = row
            reconfigure(old)
            reconfigure(row)
        }

        private func reconfigure(_ index: Int) {
            guard let table, index >= 0, index < rows.count,
                  let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? DirectoryRowCell
            else { return }
            cell.configure(makeRowView(index))
        }

        // MARK: NSTableViewDataSource / Delegate

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("DirectoryRowCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? DirectoryRowCell)
                ?? { let c = DirectoryRowCell(); c.identifier = id; return c }()
            cell.configure(makeRowView(row))
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, let table else { return }
            let idxs = table.selectedRowIndexes.filter { $0 >= 0 && $0 < rows.count }
            let ids = Set(idxs.map { rowIDs[$0] })
            let primaryIdx = (table.selectedRow >= 0 && table.selectedRow < rows.count)
                ? table.selectedRow : idxs.first
            controller.setListSelection(ids, primary: primaryIdx.map { rows[$0] })
        }

        /// The rows that say what isn't listed aren't items: the arrow keys step
        /// over one, and a click on it leaves the selection where it was.
        func tableView(_ tableView: NSTableView,
                       selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
            let items = proposed.filteredIndexSet { $0 < rows.count && !Self.isNote(rows[$0]) }
            guard items.isEmpty, let note = proposed.first else { return items }
            let next = note > tableView.selectedRow ? note + 1 : note - 1
            guard NSApp.currentEvent?.type == .keyDown, rows.indices.contains(next), !Self.isNote(rows[next]) else {
                return tableView.selectedRowIndexes
            }
            return IndexSet(integer: next)
        }

        private static func isNote(_ row: ScanController.OutlineRow) -> Bool {
            if case .note = row.kind { return true }
            return false
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard row >= 0 && row < rows.count, !Self.isNote(rows[row]) else { return nil }
            return Self.displayName(rows[row])
        }

        // MARK: Actions

        @objc func tableDoubleClicked() { activatePrimary() }

        func activatePrimary() {
            guard let row = primaryRow() else { return }
            switch row.kind {
            case .directory(let node):
                controller.zoom(into: node)
            case .file(let file, let parent):
                if let path = controller.path(forFile: file, parent: parent) { controller.openItem(path) }
            case .note: break
            }
        }

        /// ⌘⌫ → move the whole selection to the Trash. Reversible, so it acts at
        /// once up to `BulkDeletion`'s threshold and asks beyond it.
        /// Gated while scanning (J4.4): deleting mid-scan would corrupt totals.
        func trashSelection() {
            guard controller.isHostScan else { return }
            // Those already on their way out were asked for by the previous press.
            let selected = selectedRows().filter { !controller.isDeleting($0.id) }
            guard !selected.isEmpty else { return }
            guard !controller.isScanning else { reportError(BulkDeletion.refusalDuringScan); return }
            trash(BulkDeletion.topLevel(selected.compactMap { controller.deletionTarget(for: $0) }))
        }

        private func trash(_ targets: [ScanController.DeletionTarget]) {
            guard !targets.isEmpty else { NSSound.beep(); return }
            if BulkDeletion.needsConfirmation(targets) {
                requestTrash(targets)
            } else {
                TrashAction.run(targets, controller: controller, report: reportError)
            }
        }

        func quickLookSelection() {
            guard controller.isHostScan, let row = primaryRow() else { return }
            let path: String?
            switch row.kind {
            case .directory(let node): path = controller.path(for: node)
            case .file(let file, let parent): path = controller.path(forFile: file, parent: parent)
            case .note: path = nil
            }
            if let path { quickLook(URL(fileURLWithPath: path)) }
        }

        /// Left arrow: collapse if expanded, else jump to parent row.
        func handleLeftArrow() -> Bool {
            guard let idx = primaryIndex() else { return false }
            let r = rows[idx]
            if case .directory(let node) = r.kind, r.isExpandable, controller.isExpanded(node) {
                controller.toggleExpanded(node)
                return true
            }
            let depth = r.depth
            var j = idx - 1
            while j >= 0 {
                if rows[j].depth < depth { select(index: j); return true }
                j -= 1
            }
            return true
        }

        /// Right arrow: expand if collapsed, else step into the first child.
        func handleRightArrow() -> Bool {
            guard let idx = primaryIndex() else { return false }
            let r = rows[idx]
            if case .directory(let node) = r.kind, r.isExpandable {
                if !controller.isExpanded(node) { controller.toggleExpanded(node); return true }
            }
            if idx + 1 < rows.count { select(index: idx + 1) }
            return true
        }

        /// Click landed on a disclosure chevron → toggle instead of just selecting.
        /// Mirrors `OutlineRowView`'s leading padding + chevron geometry.
        func handleChevronClick(row: Int, pointX: CGFloat) -> Bool {
            guard row >= 0, row < rows.count else { return false }
            let r = rows[row]
            guard r.isExpandable, case .directory(let node) = r.kind else { return false }
            let leading = OutlineRowView.indent(depth: r.depth, theme: theme)
            guard pointX >= leading && pointX <= leading + OutlineRowView.chevronWidth(theme) else { return false }
            controller.toggleExpanded(node)
            return true
        }

        // MARK: Context menu

        func contextMenu(forRow row: Int) -> NSMenu? {
            guard row >= 0, row < rows.count else { return nil }
            let item = rows[row]
            guard let path = itemPath(item) else { return nil }
            let menu = NSMenu()
            // AppKit would otherwise re-enable every item that has a target, and
            // offer to delete in the middle of a scan.
            menu.autoenablesItems = false

            if controller.isHostScan {
                menu.addItem(action("Quick Look", { [weak self] in self?.quickLook(URL(fileURLWithPath: path)) }))
                menu.addItem(action("Open", { [weak self] in self?.controller.openItem(path) }))
                menu.addItem(action("Reveal in Finder", { [weak self] in self?.controller.revealInFinder(path) }))
                menu.addItem(action("Copy Path", { [weak self] in self?.controller.copyPath(path) }))
                menu.addItem(.separator())
                // Resolved now, not on click: rows can be rebuilt under the open menu.
                let target = controller.deletionTarget(for: item)
                let trash = action("Move to Trash", { [weak self] in
                    if let target { self?.trash([target]) }
                })
                trash.isEnabled = target != nil && !controller.isScanning
                menu.addItem(trash)
                let del = action("Delete Permanently…", { [weak self] in
                    if let target { self?.requestDelete(target) }
                })
                del.isEnabled = target != nil && !controller.isScanning
                menu.addItem(del)
            } else {
                menu.addItem(action("Copy Path (in VM)", { [weak self] in self?.controller.copyPath(path) }))
            }
            return menu
        }

        private func action(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(MenuActionBox.fire), keyEquivalent: "")
            let box = MenuActionBox(handler)
            item.target = box
            item.representedObject = box // retain the box for the menu item's lifetime
            return item
        }

        // MARK: Helpers

        private func select(index: Int) {
            guard let table, index >= 0, index < rows.count else { return }
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
            // selectionDidChange pushes to the controller (not suppressed here).
        }

        func primaryIndex() -> Int? {
            if let id = controller.selectedRowID, let idx = rowIndexByID[id] { return idx }
            if let table, table.selectedRow >= 0, table.selectedRow < rows.count { return table.selectedRow }
            return nil
        }

        func primaryRow() -> ScanController.OutlineRow? { primaryIndex().map { rows[$0] } }

        func selectedRows() -> [ScanController.OutlineRow] {
            guard let table else { return [] }
            return table.selectedRowIndexes.filter { $0 >= 0 && $0 < rows.count }.map { rows[$0] }
        }

        private func itemPath(_ row: ScanController.OutlineRow) -> String? {
            switch row.kind {
            case .directory(let node): return controller.path(for: node)
            case .file(let file, let parent): return controller.path(forFile: file, parent: parent)
            case .note: return nil
            }
        }

        static func displayName(_ row: ScanController.OutlineRow) -> String {
            switch row.kind {
            case .directory(let node): return node.name
            case .file(let file, _): return file.name
            case .note(let text, _): return text
            }
        }
    }
}

/// Boxes a closure so it can be an `NSMenuItem` target (retained via
/// `representedObject`).
private final class MenuActionBox: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func fire() { handler() }
}

/// One outline row: hosts the SwiftUI `OutlineRowView`. Non-interactive so the
/// table owns every mouse event (deterministic selection); the chevron and
/// context menu are handled by the table via geometry / `menu(for:)`.
final class DirectoryRowCell: NSTableCellView {
    private var hosting: NSHostingView<OutlineRowView>?

    func configure(_ view: OutlineRowView) {
        if let hosting {
            hosting.rootView = view
        } else {
            let h = NSHostingView(rootView: view)
            h.translatesAutoresizingMaskIntoConstraints = false
            addSubview(h)
            NSLayoutConstraint.activate([
                h.leadingAnchor.constraint(equalTo: leadingAnchor),
                h.trailingAnchor.constraint(equalTo: trailingAnchor),
                h.topAnchor.constraint(equalTo: topAnchor),
                h.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            hosting = h
        }
    }

    // The table (not the hosted SwiftUI) owns all clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// `NSTableView` subclass routing keyboard + mouse to the coordinator.
final class MacDirTableView: NSTableView {
    weak var coord: DirectoryTable.Coordinator?

    override var acceptsFirstResponder: Bool { true }

    /// Route every in-bounds click straight to the table (not the hosted SwiftUI
    /// cells, which are purely visual). This is what makes selection deterministic
    /// — `NSTableView.mouseDown` selects via `row(at:)`, independent of the cells —
    /// instead of depending on responder-chain forwarding through the row views.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : super.hitTest(point)
    }

    // Sizes move by themselves, and rows are put in order after them. Not under
    // the pointer of someone about to click, nor between two arrow keys.
    override func scrollWheel(with event: NSEvent) {
        coord?.controller.noteListUse()
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let coord else { super.keyDown(with: event); return }
        coord.controller.noteListUse()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch Int(event.keyCode) {
        case 51, 117: // delete / forward-delete
            // Held down, it would take one row after the other.
            if flags.contains(.command) { if !event.isARepeat { coord.trashSelection() }; return }
        case 49: // space → Quick Look
            coord.quickLookSelection(); return
        case 36, 76: // return / enter → activate
            coord.activatePrimary(); return
        case 123: // ←
            if coord.handleLeftArrow() { return }
        case 124: // →
            if coord.handleRightArrow() { return }
        default: break
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        coord?.controller.noteListUse()
        let p = convert(event.locationInWindow, from: nil)
        let clicked = row(at: p)
        if clicked >= 0, let coord, coord.handleChevronClick(row: clicked, pointX: p.x) {
            selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        coord?.controller.noteListUse()
        let p = convert(event.locationInWindow, from: nil)
        let clicked = row(at: p)
        guard clicked >= 0, let coord, let menu = coord.contextMenu(forRow: clicked) else { return nil }
        if !selectedRowIndexes.contains(clicked) {
            selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        }
        return menu
    }

    // MARK: Hover tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        coord?.controller.noteListUse()
        let p = convert(event.locationInWindow, from: nil)
        coord?.setHovered(row(at: p))
    }

    override func mouseExited(with event: NSEvent) { coord?.setHovered(-1) }
}
