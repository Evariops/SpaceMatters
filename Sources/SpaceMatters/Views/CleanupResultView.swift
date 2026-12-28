import SwiftUI

/// Low-Hanging Fruits mode: the known-safe cleanup targets found on this Mac,
/// sized live, grouped by category. Nothing is pre-selected; cleaning asks for
/// confirmation and reports measured (not assumed) freed bytes.
struct CleanupResultView: View {
    @Bindable var controller: CleanupController
    let app: AppModel
    @Binding var isDark: Bool
    @Environment(\.theme) private var theme

    @State private var confirmClean = false
    /// Tools found running for the selected targets when Clean was pressed —
    /// named in the confirmation so "my build failed" is never a surprise.
    @State private var activeWarnings: [String: Set<String>] = [:]

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().overlay(theme.separator)
            summaryStrip
            Divider().overlay(theme.separator)

            if controller.rows.isEmpty {
                VStack(spacing: 10) {
                    // Empty is an answer only once the disk has given it.
                    if controller.state == .ready {
                        Image(systemName: "sparkles")
                            .font(theme.font(32)).foregroundStyle(theme.textSecondary)
                        Text("Nothing to clean — no known caches found.")
                            .font(theme.font(12)).foregroundStyle(theme.textSecondary)
                    } else {
                        ProgressView()
                        Text("Looking at what is on the disk…")
                            .font(theme.font(12)).foregroundStyle(theme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list
            }

            Divider().overlay(theme.separator)
            if let outcome = controller.outcome {
                CleanupOutcomeView(outcome: outcome, dismiss: { controller.dismissOutcome() })
                Divider().overlay(theme.separator)
            }
            footer
        }
        .background(theme.windowBackground)
        .alert("Clean selected items?", isPresented: $confirmClean) {
            Button("Clean", role: .destructive) {
                Task { await controller.cleanSelected() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmMessage: String {
        let names = controller.selectedRows.map(\.item.name).joined(separator: ", ")
        var message = "\(names) — about \(Format.bytes(controller.totalSelected)) will be reclaimed.\n\n"
            + "This deletes for good: nothing goes through the Trash, and it can't be undone. "
            + "Caches are re-downloaded or rebuilt on demand."
        // Targets that do not fully come back are named one by one rather than
        // covered by a blanket sentence: the warning appears exactly when it
        // applies, so it is never diluted into background noise.
        let permanent = controller.selectedRows.filter { !$0.item.regenerable }
        for row in permanent {
            message += "\n\n⚠️ \(row.item.name) is not only a cache: \(row.item.note)"
        }
        let tools = activeWarnings.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        if !tools.isEmpty {
            message += "\n\n⚠️ Running right now: \(tools.sorted().joined(separator: ", ")) — "
                + "their in-progress builds or installs may fail."
        }
        return message
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button(action: app.showSplash) {
                Label("Home", systemImage: "chevron.backward")
            }
            .buttonStyle(.plain).foregroundStyle(theme.textPrimary)

            Button(action: controller.refresh) {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.plain).foregroundStyle(theme.textPrimary)
            .disabled(controller.progress != nil)
            .help(controller.progress == nil ? "Look again and measure everything (⌘R)"
                  : "Available once the clean is over")

            Divider().frame(height: theme.scaled(22)).overlay(theme.separator)
            Text("Low-Hanging Fruits")
                .font(theme.font(13, .semibold))
                .foregroundStyle(theme.textPrimary)

            Spacer()

            Button { isDark.toggle() } label: {
                Image(systemName: isDark ? "sun.max.fill" : "moon.fill")
            }
            .buttonStyle(.plain).foregroundStyle(theme.textSecondary)
            .accessibilityLabel(isDark ? "Switch to light theme" : "Switch to dark theme")
        }
        .font(theme.font(13)).controlSize(theme.controlSize)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(theme.panelBackground)
    }

    // MARK: Summary

    private var summaryStrip: some View {
        HStack(spacing: 12) {
            summaryCard("Reclaimable found", value: Format.bytes(controller.totalFound),
                        subtitle: foundSubtitle)
            summaryCard("Selected", value: Format.bytes(controller.totalSelected),
                        subtitle: "\(controller.selectedRows.count) of \(controller.locationCount)")
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(theme.panelBackground)
    }

    private var foundSubtitle: String {
        if controller.rows.contains(where: { $0.size == .searching }) { return "still searching…" }
        if controller.state == .sizing { return "still measuring…" }
        return "\(controller.locationCount) locations"
    }

    private func summaryCard(_ title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(theme.font(9, .bold)).foregroundStyle(theme.textSecondary)
            Text(value)
                .font(theme.font(15, .semibold).monospacedDigit())
                .foregroundStyle(theme.textPrimary)
            Text(subtitle)
                .font(theme.font(9)).foregroundStyle(theme.textSecondary)
        }
        .frame(width: theme.scaled(170), alignment: .leading)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(theme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.separator))
    }

    // MARK: List

    /// One table-like panel: a header row carrying the select-all checkbox
    /// (same container and paddings as the rows, so the checkbox column lines
    /// up exactly), category bands inside it, hairlines between rows. Full
    /// width, aligned with the summary strip.
    private var list: some View {
        // The bars are relative to the heaviest row, so the largest finding
        // always spans the whole track and the rest read against it.
        let heaviest = controller.rows.map(\.size.bytes).max() ?? 0
        return ScrollView {
            VStack(spacing: 0) {
                selectAllHeader
                ForEach(controller.categories, id: \.self) { category in
                    Divider().overlay(theme.separator)
                    Text(category)
                        .font(theme.font(9, .bold))
                        .foregroundStyle(theme.textSecondary)
                        .textCase(.uppercase)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(theme.windowBackground.opacity(0.6))
                    let rows = controller.rows(in: category)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                        if idx > 0 {
                            Divider().overlay(theme.separator.opacity(0.5)).padding(.leading, theme.scaled(36))
                        }
                        CleanupRowView(row: row, theme: theme,
                                       heaviest: heaviest, total: controller.totalFound,
                                       disabled: controller.progress != nil) {
                            controller.toggle(row.id)
                        }
                    }
                }
            }
            .background(theme.panelBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.separator))
            .padding(14)
        }
    }

    /// Header row of the table: the tri-state select-all checkbox, in the same
    /// column as the row checkboxes below it.
    private var selectAllHeader: some View {
        HStack(spacing: 8) {
            CheckSquare(state: selectAllCheckState, theme: theme,
                        disabled: controller.progress != nil) {
                controller.toggleAll()
            }
            .accessibilityLabel("Select all")
            Text("Select all")
                .font(theme.font(11, .semibold))
                .foregroundStyle(theme.textPrimary)
            Spacer()
            Text(Format.bytes(controller.totalSelected))
                .font(theme.font(11, .medium).monospacedDigit())
                .foregroundStyle(controller.totalSelected > 0 ? theme.textPrimary : theme.textSecondary)
                .frame(width: theme.scaled(80), alignment: .trailing)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { controller.toggleAll() }
    }

    private var selectAllCheckState: CheckSquare.CheckState {
        switch controller.selectAllState {
        case .none: return .off
        case .some: return .mixed
        case .all: return .on
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if let progress = controller.progress {
                ProgressView().controlSize(.small)
                Text("Cleaning \(progress.name) — \(progress.rank) of \(progress.count)")
                    .font(theme.font(12).monospacedDigit()).foregroundStyle(theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Button(progress.isStopping ? "Stopping…" : "Stop", action: controller.stopCleaning)
                    .controlSize(theme.controlSize)
                    .disabled(progress.isStopping)
                    .help("Stop here: what is already gone stays gone, the rest stays in place.")
            } else {
                // Not all of it is a cache any more: build output and orphaned
                // editor state are offered too, and the footer must not promise
                // that everything listed comes back on its own.
                Text(controller.rows.allSatisfy(\.item.regenerable)
                     ? "Everything here is safe to remove: caches and build output are "
                       + "re-downloaded or rebuilt when needed."
                     : "Safe to remove — though the rows marked “not only a cache” hold data "
                       + "that will not come back. Select those one by one.")
                    .font(theme.font(11)).foregroundStyle(theme.textSecondary)
            }
            Spacer()
            Button {
                activeWarnings = ToolActivity.activeTools(
                    for: Set(controller.selectedRows.map(\.id)))
                confirmClean = true
            } label: {
                Text(controller.totalSelected > 0
                     ? "Clean \(Format.bytes(controller.totalSelected))"
                     : "Clean")
                    .font(theme.font(12, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(controller.canClean ? theme.warningFill : Color.gray.opacity(0.4)))
            }
            .buttonStyle(.plain)
            .disabled(!controller.canClean)
            .help(controller.canClean ? "Delete what is ticked — asks first"
                  : controller.cleanWaitsFor ?? "Tick what to clean first")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.panelBackground)
    }
}

/// What a clean came to, one line per target. It stays until dismissed, across a
/// trip to another screen: an alert would be gone with the click that closed it.
private struct CleanupOutcomeView: View {
    let outcome: CleanupController.Outcome
    let dismiss: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: outcome.isComplete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(outcome.isComplete ? theme.verdictColor(.safe) : theme.warning)
                    .accessibilityHidden(true)
                Text(summary)
                    .font(theme.font(12, .semibold)).foregroundStyle(theme.textPrimary)
                Spacer(minLength: 8)
                Button("Show Log") { NSWorkspace.shared.open(CleanupJournal.defaultDirectory) }
                    .help("Every path that was handled, and what became of it")
                Button("Dismiss", action: dismiss)
            }
            .controlSize(theme.controlSize)

            // As tall as what it says, up to a point: a dozen targets must not
            // push the list out of the window.
            if lineCount > 8 {
                ScrollView { lines }.frame(height: theme.scaled(150))
            } else {
                lines
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(theme.panelBackground)
    }

    /// Measured again after the removal, never assumed.
    private var summary: String {
        let freed = "\(Format.bytes(outcome.freed)) freed"
        if !outcome.notReached.isEmpty { return freed + " before you stopped" }
        return outcome.isComplete ? freed : freed + " — some items stayed"
    }

    private var lineCount: Int { outcome.targets.reduce(0) { $0 + max(1, $1.problems.count) } }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(outcome.targets) { target in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: target.name)
                        .foregroundStyle(theme.textPrimary)
                        .frame(width: theme.scaled(190), alignment: .leading)
                        .lineLimit(1).truncationMode(.middle)
                    Text(Format.bytes(target.freed))
                        .font(theme.font(11).monospacedDigit())
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: theme.scaled(70), alignment: .trailing)
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(target.problems, id: \.self) { problem in
                            Text(verbatim: problem)
                                .foregroundStyle(theme.warning)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            if !outcome.notReached.isEmpty {
                Text("Not touched: \(outcome.notReached.joined(separator: ", "))")
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(theme.font(11))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Checkbox drawn from SF Symbols so the select-all checkbox can show a mixed
/// state (SwiftUI's native `.checkbox` toggle is two-state only) and every
/// checkbox in the list shares one look.
private struct CheckSquare: View {
    enum CheckState { case off, on, mixed }
    let state: CheckState
    let theme: Theme
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(theme.font(13, .medium))
                .foregroundStyle(state == .off ? theme.textSecondary : theme.accent)
                .opacity(disabled ? 0.4 : 1)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityValue(state == .on ? "checked" : state == .mixed ? "partially checked" : "unchecked")
    }

    private var symbol: String {
        switch state {
        case .off: return "square"
        case .on: return "checkmark.square.fill"
        case .mixed: return "minus.square.fill"
        }
    }
}

private struct CleanupRowView: View {
    let row: CleanupController.Row
    let theme: Theme
    /// Bytes of the heaviest row — the full length of the weight bar.
    let heaviest: Int64
    /// Bytes of every row — what the bar's tooltip states a share of.
    let total: Int64
    let disabled: Bool
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            CheckSquare(state: row.selected ? .on : .off, theme: theme,
                        disabled: disabled || !row.size.isSelectable, action: toggle)

            Image(systemName: row.item.icon)
                .font(theme.font(12))
                .foregroundStyle(theme.accent)
                .frame(width: theme.scaled(18))

            Text(row.item.name)
                .font(theme.font(12, .semibold))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .layoutPriority(2)

            Text(row.item.note)
                .font(theme.font(10))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
                .help(row.item.note) // cut short in a narrow window

            // The one distinction the row must carry on its face: some or all of
            // these bytes do not come back. It is also why select-all skips the
            // row, so the badge explains an absence the user would otherwise have to notice.
            if !row.item.regenerable {
                Text("not only a cache")
                    .font(theme.font(9, .medium))
                    .foregroundStyle(theme.warning)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(theme.badgeFill(theme.warning)))
                    .layoutPriority(1)
                    .help("Some or all of this is gone for good once deleted, "
                          + "so it is never included in Select all.")
            }

            if let native = row.nativeLabel {
                Text("via \(native)")
                    .font(theme.font(9, .medium))
                    .foregroundStyle(theme.accent)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(theme.badgeFill(theme.accent)))
                    .layoutPriority(1)
            }

            Spacer(minLength: 8)

            // Discovered targets carry hundreds of paths; listing them would be
            // a truncated smear, so they summarise instead. The full list is
            // still in the tooltip and in the journal.
            Text(row.item.locationLabel ?? row.item.paths.map(abbreviate).joined(separator: " · "))
                .font(theme.font(10))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: theme.scaled(260), alignment: .trailing)
                // A summary label is short and says nothing once cut ("3…IR"):
                // it keeps its width and the note gives way instead. A path
                // still truncates in the middle, where it loses least.
                .fixedSize(horizontal: row.item.locationLabel != nil, vertical: false)
                .help(row.item.paths.prefix(40).map(abbreviate).joined(separator: "\n")
                      + (row.item.paths.count > 40 ? "\n… and \(row.item.paths.count - 40) more" : ""))

            weightBar

            sizeLabel
                .frame(width: theme.scaled(80), alignment: .trailing)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        // Still searching, or nothing there: present, but not something to act on.
        .opacity(row.size == .searching || row.size.isEmpty ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture { if !disabled && row.size.isSelectable { toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.item.name), \(sizeAccessibility)"
                            + (share.map { ", \($0) of everything found" } ?? "")
                            + (row.item.regenerable ? "" : ", not only a cache"))
        .accessibilityValue(row.selected ? "checked" : "unchecked")
    }

    /// This row's weight against the heaviest one: length and heat say the
    /// same thing, so the colour is never the only carrier. A row with nothing
    /// measured yet keeps an empty track, so the column never shifts.
    private var weightBar: some View {
        let bytes = row.size.bytes
        let fraction = heaviest > 0 ? Double(bytes) / Double(heaviest) : 0
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.barTrack)
                if bytes > 0 {
                    // A sliver even for a few KiB: present, just negligible.
                    Capsule().fill(Theme.heatColor(fraction))
                        .frame(width: max(3, geo.size.width * fraction))
                }
            }
        }
        .frame(width: theme.scaled(110), height: theme.scaled(5))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: fraction)
        .help(share.map { "\(Format.bytes(bytes)) — \($0) of everything found" } ?? "")
        .accessibilityHidden(true)
    }

    /// Share of the mode's total, as the tooltip and VoiceOver state it.
    private var share: String? {
        let bytes = row.size.bytes
        guard bytes > 0, total > 0 else { return nil }
        let percent = Double(bytes) / Double(total) * 100
        return percent < 1 ? "<1%" : "\(Int(percent.rounded()))%"
    }

    @ViewBuilder
    private var sizeLabel: some View {
        switch row.size {
        case .searching:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Searching")
                    .font(theme.font(10))
                    .foregroundStyle(theme.textSecondary)
            }
        case .pending:
            ProgressView().controlSize(.mini)
        case .sized(0):
            Text("Empty")
                .font(theme.font(10))
                .foregroundStyle(theme.textSecondary)
        case .sized(let bytes):
            Text(Format.bytes(bytes))
                .font(theme.font(12, .medium).monospacedDigit())
                .foregroundStyle(theme.textPrimary)
        case .denied:
            Button(action: FullDiskAccess.openSettings) {
                // Not a Label: its wider gap runs the lock into the weight bar.
                HStack(spacing: 4) {
                    Image(systemName: "lock.fill")
                    Text("Needs access")
                }
                .font(theme.font(10, .medium))
                .foregroundStyle(theme.warning)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help("Grant Full Disk Access to measure and clean this location")
        case .blocked(let reason):
            Label("Protected", systemImage: "exclamationmark.shield.fill")
                .font(theme.font(10, .medium))
                .foregroundStyle(theme.warning)
                .help(reason)
        }
    }

    private var sizeAccessibility: String {
        switch row.size {
        case .searching: return "searching"
        case .pending: return "measuring"
        case .sized(0): return "empty"
        case .sized(let bytes): return Format.bytes(bytes)
        case .denied: return "needs Full Disk Access"
        case .blocked(let reason): return "protected: \(reason)"
        }
    }

    private func abbreviate(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
