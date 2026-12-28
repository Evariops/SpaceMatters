import SwiftUI
import QuickLook

/// Live directory outline: folders plus the files inside each opened folder
/// (listed on demand). Rendered by a native `NSTableView` (`DirectoryTable`) for
/// deterministic keyboard navigation, multi-selection and focus; this wrapper
/// owns the SwiftUI-level chrome (delete confirmation, error alert, Quick Look).
struct DirectoryListView: View {
    let controller: ScanController
    @Environment(\.theme) private var theme

    @State private var pendingDelete: ScanController.DeletionTarget?
    @State private var pendingTrash: [ScanController.DeletionTarget]?
    @State private var deleteError: String?
    @State private var quickLookURL: URL?

    var body: some View {
        // Reading these keeps the representable in sync: the versions at refresh
        // rate, and the selection / reveal / structure inputs on demand.
        let _ = controller.version
        let _ = controller.listVersion
        let _ = controller.selectedRowIDs
        let _ = controller.revealTarget
        let _ = controller.expanded
        // `verdictsByNode` is observation-ignored (it is read per row, per
        // frame), so the rows would keep their old colours without this: the
        // version is what tells SwiftUI a mark landed.
        let _ = controller.verdictVersion
        let rows = controller.visibleRows()

        DirectoryTable(
            controller: controller,
            rows: rows,
            theme: theme,
            version: controller.version,
            requestDelete: { pendingDelete = $0 },
            requestTrash: { pendingTrash = $0 },
            reportError: { deleteError = $0 },
            quickLook: { quickLookURL = $0 }
        )
        .overlay {
            if controller.searchFoundNothing { NothingFound(query: controller.searchQuery) }
        }
        .background(theme.panelBackground)
        .quickLookPreview($quickLookURL)
        .alert("Delete permanently?", isPresented: deleteAlert, presenting: pendingDelete) { target in
            Button("Delete", role: .destructive) { performDelete(target) }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { target in
            Text(verbatim: "\(target.path)\n\n\(Format.bytes(target.bytes)) will be deleted immediately. This can't be undone.")
        }
        .alert("Move to the Trash?", isPresented: trashAlert, presenting: pendingTrash) { targets in
            Button("Move to Trash", role: .destructive) {
                pendingTrash = nil
                TrashAction.run(targets, controller: controller, report: { deleteError = $0 })
            }
            Button("Cancel", role: .cancel) { pendingTrash = nil }
        } message: { targets in
            Text(verbatim: "\(BulkDeletion.summary(targets)) will be moved to the Trash. The space is freed once you empty it.")
        }
        .alert("Couldn't delete", isPresented: errorAlert, presenting: deleteError) { _ in
            Button("OK", role: .cancel) { deleteError = nil }
        } message: { msg in
            Text(msg)
        }
    }

    private var errorAlert: Binding<Bool> {
        Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
    }

    private var deleteAlert: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    private var trashAlert: Binding<Bool> {
        Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } })
    }

    private func performDelete(_ target: ScanController.DeletionTarget) {
        pendingDelete = nil
        Task { deleteError = await controller.remove(target, permanently: true).problem }
    }
}

/// In place of the list when no folder has the searched name: an empty list alone
/// looks like one that is still loading.
private struct NothingFound: View {
    let query: String
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 4) {
            Text(verbatim: "No folder matches “\(query)”")
                .font(theme.font(12, .medium))
                .foregroundStyle(theme.textPrimary)
            Text("The search looks at folder names, not at files.")
                .font(theme.font(11))
                .foregroundStyle(theme.textSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .accessibilityElement(children: .combine)
    }
}

/// Presentation-only row. All interaction (selection, activation, chevron,
/// context menu, keyboard) is owned by `DirectoryTable`/`MacDirTableView`, so
/// this view carries no gestures — it just draws, keyed off the passed-in state.
struct OutlineRowView: View {
    let row: ScanController.OutlineRow
    let isSelected: Bool
    let isHovered: Bool
    let isDirty: Bool
    /// Passed in rather than read from the controller inside the view: the row's
    /// other inputs do not change when a mark lands, so SwiftUI would diff the
    /// view as identical and skip the redraw — the treemap would recolour and
    /// the outline would not.
    let verdict: VerdictNote?
    let controller: ScanController
    let theme: Theme

    // The table hit-tests the chevron and sizes its rows itself, from these.
    /// The name's line, the 3 pt above and below it, and one between rows. Asked
    /// from the font: line heights do not grow in proportion, and a taller row
    /// would leave the selection short of filling it.
    static func rowHeight(_ theme: Theme) -> CGFloat {
        NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: theme.scaled(12))).rounded(.up) + 7
    }
    static func chevronWidth(_ theme: Theme) -> CGFloat { theme.scaled(12) }
    static func indent(depth: Int, theme: Theme) -> CGFloat { theme.scaled(CGFloat(depth) * 14 + 8) }

    private var isDirectory: Bool {
        if case .directory = row.kind { return true }
        return false
    }

    private var isNote: Bool {
        if case .note = row.kind { return true }
        return false
    }

    private var displayName: String {
        switch row.kind {
        case .directory(let node): return node.name
        case .file(let file, _): return file.name
        case .note(let text, _): return text
        }
    }

    private var size: Int64 {
        switch row.kind {
        case .directory(let node): return node.sizeOnDisk
        case .file(let file, _): return file.physical
        case .note(_, let bytes): return bytes ?? 0
        }
    }

    /// Notable apparent-vs-on-disk gap (sparse image, compressed content) —
    /// shown as a dashed badge; the tooltip carries both figures and the cause.
    private var divergence: SizeDivergence? {
        switch row.kind {
        case .directory(let node): return node.divergence
        case .file(let file, _): return file.divergence
        case .note: return nil
        }
    }

    private var colorKey: String {
        switch row.kind {
        case .directory(let node): return node.dominantExt.displayName
        case .file(let file, _): return Self.extDisplay(file.name)
        case .note: return ""
        }
    }

    private var fraction: Double {
        row.siblingMax > 0 ? min(1, Double(size) / Double(row.siblingMax)) : 0
    }

    var body: some View {
        if isNote { note } else { item }
    }

    /// What the list leaves out, set apart from what it holds: no icon, no bar.
    private var note: some View {
        HStack(spacing: 6) {
            Text(displayName).italic().lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if case .note(_, .some) = row.kind { Text(Format.bytes(size)).monospacedDigit() }
        }
        .font(theme.font(11))
        .foregroundStyle(theme.textSecondary)
        .padding(.leading, Self.indent(depth: row.depth, theme: theme) + Self.chevronWidth(theme) + 6)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var item: some View {
        HStack(spacing: 6) {
            Group {
                if row.isExpandable {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .foregroundStyle(theme.textSecondary)
                        .font(theme.font(9, .bold))
                        .frame(width: Self.chevronWidth(theme))
                } else {
                    Color.clear.frame(width: Self.chevronWidth(theme))
                }
            }

            // A verdict recolours the folder itself rather than adding a badge:
            // the outline is scanned vertically, and a tinted icon reads down a
            // long list where a trailing chip does not.
            Image(systemName: isDirectory ? "folder.fill" : "doc.fill")
                .foregroundStyle(verdict.map { theme.verdictColor($0.verdict) }
                                 ?? (isDirectory ? theme.accent : theme.color(forHashable: colorKey)))
                .font(theme.font(11))
                .frame(width: theme.scaled(14))

            Text(displayName)
                .font(theme.font(12))
                .foregroundStyle(isDirectory ? theme.textPrimary : theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            // The same verdict as a shape, for whoever the tint says nothing to.
            if let verdict {
                Image(systemName: verdict.verdict.symbol)
                    .font(theme.font(9))
                    .foregroundStyle(theme.verdictColor(verdict.verdict))
            }

            if isDirty {
                Circle()
                    .fill(theme.accent)
                    .frame(width: theme.scaled(5), height: theme.scaled(5))
                    .help("Changed on disk — Refresh to re-scan")
            }

            Spacer(minLength: 8)

            if let d = divergence {
                Image(systemName: "circle.dashed")
                    .font(theme.font(9, .semibold))
                    .foregroundStyle(theme.textSecondary)
                    .help(d.summary)
                    .accessibilityLabel("Apparent size \(Format.bytes(d.apparent)), \(d.label)")
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule()
                        .fill(theme.color(forHashable: colorKey))
                        .frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(width: theme.scaled(70), height: theme.scaled(5))

            Text(Format.bytes(size))
                .font(theme.font(11, .medium).monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(66), alignment: .trailing)
                .help(divergence?.summary ?? "")
        }
        // The verdict's reason, where the colour alone would be an assertion
        // without an argument.
        .help(verdict.map { "\($0.verdict.label) — \($0.reason)" } ?? "")
        .padding(.leading, Self.indent(depth: row.depth, theme: theme))
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(controller.isDeleting(row.id) ? 0.4 : 1)
        .background(rowBackground)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(isDirectory ? "Folder" : "File") \(displayName), \(Format.bytes(size))")
        .accessibilityValue(spokenState)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    /// Everything the row only draws: fold state, verdict, pending change.
    private var spokenState: String {
        var parts: [String] = []
        if row.isExpandable { parts.append(row.isExpanded ? "expanded" : "collapsed") }
        if let verdict { parts.append("\(verdict.verdict.label), \(verdict.reason)") }
        if isDirty { parts.append("changed on disk") }
        return parts.joined(separator: ", ")
    }

    private var rowBackground: Color {
        if isSelected { return theme.rowSelected }
        if isHovered { return theme.rowHover }
        return .clear
    }

    /// Extension label matching the File-types legend (e.g. ".png", "[no extension]").
    static func extDisplay(_ name: String) -> String {
        if let dot = name.lastIndex(of: "."),
           dot != name.startIndex,
           dot != name.index(before: name.endIndex) {
            return "." + name[name.index(after: dot)...].lowercased()
        }
        return "[no extension]"
    }
}
