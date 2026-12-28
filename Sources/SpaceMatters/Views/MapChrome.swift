import SwiftUI
import AppKit

// Chrome shared by the two GPU map views — treemap (SPEC-10) and sunburst
// (SPEC-13): hover pill, Metal-unavailable state, context menu and the spoken
// summary. The view they are both built on is in `MapSurface`. Both observe the
// *same* `ScanController` and walk the same `FSNode` tree — the two modes are two
// projections of one scan, so switching between them never re-scans and keeps
// zoom/selection/search.

/// The map pane's projection. Both modes render the same scan through the same
/// controller — switching is instant, no re-scan, navigation state carries over.
enum MapMode: String, CaseIterable {
    case treemap
    case sunburst
}

/// The hover pill's payload — computed in the NSViews, rendered by SwiftUI.
struct HoverInfo: Equatable {
    let title: String
    let isDirectory: Bool
    let sizeText: String
    /// The type the tile's hue stands for, spelled out: 16 hues cannot tell every
    /// extension apart, and not everyone can tell the hues apart.
    var typeName: String?
    /// An assistant's verdict on this folder (SPEC-14 §3.5). Carried here so the
    /// reason travels with the colour: a tint alone is not an argument for
    /// deleting something.
    var verdict: VerdictNote?
    /// On its way out: said in words, the tile being only darker.
    var isBeingRemoved = false
}

/// Isolates the hover state so a mouse move only re-evaluates the pill
/// overlay — not the host view's whole body (which would re-diff the
/// representable's inputs and recompute the a11y summary per event).
@MainActor @Observable
final class HoverModel {
    var info: HoverInfo?
}

/// The only view that observes `HoverModel.info` — mouse moves invalidate it alone.
struct HoverPill: View {
    let model: HoverModel
    var body: some View {
        if let hover = model.info {
            HoverLabel(hover: hover)
                .padding(8).allowsHitTesting(false)
        }
    }
}

private struct HoverLabel: View {
    let hover: HoverInfo
    @Environment(\.theme) private var theme

    /// "4.2 GB · .mov · being removed…"
    private var details: String {
        [hover.sizeText, hover.typeName, hover.isBeingRemoved ? "being removed…" : nil]
            .compactMap(\.self).joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: hover.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundStyle(theme.accent)
                Text(hover.title)
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Text(details)
                    .foregroundStyle(theme.textSecondary)
            }
            if let verdict = hover.verdict {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: verdict.verdict.symbol)
                        .font(theme.font(9))
                        .foregroundStyle(theme.verdictColor(verdict.verdict))
                    Text(verdict.verdict.label)
                        .foregroundStyle(theme.textPrimary)
                    // The model's sentence, not just its colour — the reason is
                    // what the user is actually deciding on.
                    Text(verdict.reason)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
                .frame(maxWidth: theme.scaled(380), alignment: .leading)
            }
        }
        .font(theme.font(11, .medium))
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(theme.panelBackground.opacity(0.95))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(theme.separator))
        )
    }
}

extension Verdict {
    /// The verdict as a shape, wherever the chrome shows its colour: the two hues
    /// that matter most here, green and orange, are the ones most often confused.
    var symbol: String {
        switch self {
        case .safe: return "checkmark.circle.fill"
        case .review: return "questionmark.circle.fill"
        case .keep: return "lock.fill"
        }
    }
}

/// What a tile's hue means, in words, for the hover pill. A folder is coloured
/// by the files directly in it, not by everything underneath, and says so.
func mapTypeName(file: FileTileInfo?, node: FSNode, isFileBlock: Bool) -> String? {
    if let file { return file.extName }
    guard node.directFileCount > 0 else { return nil }
    let ext = node.dominantExt.displayName
    return isFileBlock ? "mostly \(ext)" : "own files mostly \(ext)"
}

/// The system's Reduce Motion setting, read each time an animation would start,
/// so that changing it takes effect at once.
@MainActor var prefersReducedMotion: Bool {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
}

/// Shown when a Metal renderer can't initialise — no GPU device (a VM without
/// paravirtualisation) or a broken runtime shader compile. Every Mac that runs
/// macOS 15 has a Metal GPU, so this is an error state, not a supported mode.
struct MapUnavailableView: View {
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(theme.font(26))
                .foregroundStyle(theme.textSecondary)
            Text("GPU rendering unavailable")
                .font(theme.font(13, .semibold))
                .foregroundStyle(theme.textPrimary)
            Text("SpaceMatters draws its maps with Metal, which this machine doesn't provide.")
                .font(theme.font(11))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: theme.scaled(320))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// A spoken summary of a (drawing-opaque) map: the zoomed folder plus its
/// largest children by share — so VoiceOver conveys the shape of either view.
@MainActor
func mapAccessibilitySummary(_ controller: ScanController) -> String {
    guard let zoom = controller.zoomRoot else { return "" }
    let head = "Showing \(zoom.name), \(Format.bytes(zoom.sizeOnDisk))."
    let total = max(zoom.sizeOnDisk, 1)
    let kids = controller.sortedChildren(zoom).prefix(5).map {
        "\($0.name) \(Int((Double($0.sizeOnDisk) / Double(total) * 100).rounded())) percent"
    }
    return kids.isEmpty ? head : head + " Largest: " + kids.joined(separator: ", ")
}

/// The context menu of both maps — same items, same wording, whatever the
/// projection.
@MainActor
enum MapContextMenu {
    static func fill(_ menu: NSMenu, for target: MapTarget, controller: ScanController, isBeingRemoved: Bool,
                     window: NSWindow?, reportError: @escaping (String) -> Void) {
        let node = target.node
        guard let base = controller.path(for: node) else { return }
        let path = target.file.map { (base == "/" ? "/" : base + "/") + $0.name } ?? base
        if target.file != nil {
            menu.addItem(ClosureMenuItem(title: "Open", symbol: "arrow.up.forward.app") { controller.openItem(path) })
        } else {
            if node.isDirectory {
                menu.addItem(ClosureMenuItem(title: "Zoom In", symbol: "plus.magnifyingglass") {
                    controller.zoom(into: node)
                })
            }
            if controller.canZoomOut {
                menu.addItem(ClosureMenuItem(title: "Zoom Out", symbol: "minus.magnifyingglass") {
                    controller.zoomOut()
                })
            }
            menu.addItem(.separator())
        }
        guard controller.isHostScan else {
            menu.addItem(ClosureMenuItem(title: "Copy Path (in VM)", symbol: "doc.on.doc") { controller.copyPath(path) })
            return
        }
        menu.addItem(ClosureMenuItem(title: "Reveal in Finder", symbol: "folder") { controller.revealInFinder(path) })
        menu.addItem(ClosureMenuItem(title: "Copy Path", symbol: "doc.on.doc") { controller.copyPath(path) })
        menu.addItem(.separator())
        // Resolved now, not on click: the item says what it will delete, and
        // the tree may have been refreshed under the open menu.
        let victim = isBeingRemoved ? nil : deletionTarget(for: target, controller: controller)
        let title = victim.map { "Move “\($0.name)” to Trash (\(Format.bytes($0.bytes)))" } ?? "Move to Trash"
        let trash = ClosureMenuItem(title: title, symbol: "trash") {
            guard let victim else { return }
            guard !controller.isScanning else { return reportError(BulkDeletion.refusalDuringScan) }
            confirm(victim, in: window) { TrashAction.run([victim], controller: controller, report: reportError) }
        }
        trash.isEnabled = victim != nil
        menu.addItem(trash)
    }

    /// `nil` where the shape under the pointer is only a part of its folder (its
    /// loose files, the merged tail of a ring, the hub of the wheel): deleting from
    /// there would take far more than what was clicked, so it is not offered.
    private static func deletionTarget(for target: MapTarget,
                                       controller: ScanController) -> ScanController.DeletionTarget? {
        guard target.part == .whole else { return nil }
        guard let file = target.file else { return controller.deletionTarget(directory: target.node) }
        return controller.filesIn(target.node).first { $0.name == file.name }
            .flatMap { controller.deletionTarget(file: $0, parent: target.node) }
    }

    /// Ask first when it is big, by the same rule and in the same words as the list
    /// (SPEC-16 §3).
    private static func confirm(_ target: ScanController.DeletionTarget, in window: NSWindow?,
                                then remove: @escaping () -> Void) {
        guard BulkDeletion.needsConfirmation([target]) else { return remove() }
        let alert = NSAlert()
        alert.messageText = "Move to the Trash?"
        alert.informativeText = "\(BulkDeletion.summary([target])) will be moved to the Trash. "
            + "The space is freed once you empty it."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        if let window {
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { remove() } }
        } else if alert.runModal() == .alertFirstButtonReturn {
            remove()
        }
    }
}

/// An `NSMenuItem` that runs a closure when chosen.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }
    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    @objc private func fire() { handler() }
}
