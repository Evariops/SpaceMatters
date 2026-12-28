import SwiftUI
import AppKit

struct ContentView: View {
    @Bindable var app: AppModel
    @AppStorage("isDark") private var isDark = true
    @AppStorage("fdaBannerDismissed") private var fdaDismissed = false

    @AppStorage(InterfaceScale.defaultsKey) private var storedScale = InterfaceScale.actualSize

    private var theme: Theme { Theme(isDark: isDark, scale: InterfaceScale.step(for: storedScale)) }

    /// What the analysis toolbar needs. It grows with the text, but never past
    /// the screen: a window that cannot be seen whole is worse than a tight one.
    private var minimumWidth: CGFloat {
        min(theme.scaled(900), max(900, NSScreen.main?.visibleFrame.width ?? .infinity))
    }

    var body: some View {
        VStack(spacing: 0) {
            if !app.filesystem.hasFullDiskAccess && !fdaDismissed {
                FDABanner(onDismiss: { fdaDismissed = true })
                Divider().overlay(theme.separator)
            }

            // On its own screen it has a line there, with a Stop button.
            if app.route == .splash, let underWay = app.deletionUnderWay {
                UnderWayBanner(message: underWay)
                Divider().overlay(theme.separator)
            }

            switch app.route {
            case .splash:
                EmptyState(app: app, isDark: $isDark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.windowBackground)
            case .filesystem:
                FilesystemResultView(controller: app.filesystem, app: app, isDark: $isDark)
            case .containers:
                ContainerResultView(controller: app.containers, app: app, isDark: $isDark)
            case .kubernetes:
                KubernetesResultView(controller: app.kubernetes, app: app, isDark: $isDark)
            case .cleanup:
                CleanupResultView(controller: app.cleanup, app: app, isDark: $isDark)
            }
        }
        .environment(\.theme, theme)
        .preferredColorScheme(isDark ? .dark : .light)
        .background(theme.windowBackground)
        .background(InterfaceScaleKeyAlias())
        .background(WindowKeptOnScreen(scale: theme.scale))
        .frame(minWidth: minimumWidth, minHeight: 560)
        .navigationTitle(windowTitle)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            app.filesystem.refreshFullDiskAccess()
        }
        .task { app.handleLaunchArgumentsOnce() }
    }

    private var windowTitle: String {
        switch app.route {
        case .splash: return "SpaceMatters"
        case .filesystem: return app.filesystem.rootName.isEmpty ? "SpaceMatters" : app.filesystem.rootName
        case .containers: return app.containers.engineName.isEmpty ? "Containers" : app.containers.engineName
        case .kubernetes: return app.kubernetes.contextName.isEmpty ? "Kubernetes" : app.kubernetes.contextName
        case .cleanup: return "Low-Hanging Fruits"
        }
    }
}

/// Something is still being deleted while the user is back on the home screen.
private struct UnderWayBanner: View {
    let message: String
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(message)
                .font(theme.font(11).monospacedDigit())
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.accent.opacity(0.10))
    }
}

private struct FilesystemResultView: View {
    @Bindable var controller: ScanController
    let app: AppModel
    @Binding var isDark: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            ToolbarBar(controller: controller, app: app, isDark: $isDark)
            Divider().overlay(theme.separator)

            if controller.phase == .failed, let msg = controller.failureMessage {
                ErrorBanner(message: msg)
                Divider().overlay(theme.separator)
            }

            if let removal = controller.removal {
                RemovalBanner(removal: removal) { controller.stopRemoval() }
            }

            if controller.diskChanged || controller.isRefreshing {
                DiskChangedBanner(controller: controller)
                Divider().overlay(theme.separator)
            }

            HSplitView {
                VSplitView {
                    DirectoryListView(controller: controller)
                        .frame(minHeight: theme.scaled(160))
                    TypeBreakdownView(controller: controller)
                        .frame(minHeight: theme.scaled(120))
                }
                .frame(minWidth: theme.scaled(280), idealWidth: theme.scaled(360), maxWidth: theme.scaled(560))

                TreemapPane(controller: controller)
                    .frame(minWidth: theme.scaled(360))
            }
        }
    }
}

/// Discreet failure banner shown when a scan couldn't complete (VM command
/// missing, remote find failed, …) — so a broken scan never looks like an empty
/// one.
private struct ErrorBanner: View {
    let message: String
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(theme.font(14))
                .foregroundStyle(theme.warning)
            Text(message)
                .font(theme.font(11))
                .foregroundStyle(theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.badgeFill(theme.warning))
    }
}

/// Last-resort banner (SPEC-11): ordinary disk changes reconcile silently — the
/// map just updates. This appears only when something needs the user: a catch-up
/// too big to run without consent, the watched root gone, or an unexplained
/// used-space drift (no matching events — something escaped the watcher).
private struct DiskChangedBanner: View {
    let controller: ScanController
    @Environment(\.theme) private var theme

    /// Spell out how much moved, and in which direction, so the banner is a
    /// signal worth acting on rather than a permanent fixture (issue #14).
    private static func message(for delta: Int64) -> String {
        let amount = Format.bytes(abs(delta))
        return delta >= 0
            ? "The disk grew by ~\(amount) outside the mapped folders."
            : "The disk freed ~\(amount) outside the mapped folders."
    }

    private var message: String {
        if controller.isRefreshing { return "Refreshing the changed folders…" }
        if controller.watchRootChanged { return "The scanned folder was moved or deleted." }
        let consent = controller.pendingConsentPaths.count
        if consent > 0 {
            let files = Format.count(controller.pendingConsentFiles)
            return consent == 1
                ? "A big change needs a re-scan of ~\(files) files."
                : "Big changes in \(consent) folders need a re-scan of ~\(files) files."
        }
        return Self.message(for: controller.driftBytes)
    }

    var body: some View {
        // Progress lives on the controller: the banner view is recreated when
        // `diskChanged` flips (a local @State would reset mid-refresh), and the
        // refresh itself can take a while on a big dirty subtree.
        let refreshing = controller.isRefreshing
        let rootGone = controller.watchRootChanged
        HStack(spacing: 10) {
            Image(systemName: rootGone ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath")
                .font(theme.font(13))
                .foregroundStyle(theme.accent)
            Text(message)
                .font(theme.font(11))
                .foregroundStyle(theme.textPrimary)
            Spacer(minLength: 8)
            if refreshing {
                ProgressView().controlSize(.small)
                Button(controller.stopRefreshRequested ? "Stopping…" : "Stop") { controller.stopRefreshing() }
                    .disabled(controller.stopRefreshRequested)
                    .help("Keep the previous figures of the folders that haven't been read yet.")
            } else {
                Button(rootGone ? "Rescan" : "Refresh") {
                    if rootGone { controller.rescan() }
                    else { Task { await controller.refreshDirty() } }
                }
                .buttonStyle(PrimaryButtonStyle())
                .help(rootGone
                      ? "The scanned folder is gone — measure again from its current state."
                      : "Re-measure only the folders that changed, instead of the whole disk.")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.accent.opacity(0.10))
    }
}

/// A deletion that takes a while: how far it is, and a way to stop it. Most are
/// over before there is anything to say.
private struct RemovalBanner: View {
    let removal: ScanController.RemovalProgress
    let stop: () -> Void
    @State private var isLong = false
    @Environment(\.theme) private var theme

    private var message: String {
        let rank = removal.count > 1 ? " (\(removal.rank) of \(removal.count))" : ""
        guard removal.permanently else { return "Moving “\(removal.name)” to the Trash\(rank)…" }
        let deleting = "Deleting “\(removal.name)”\(rank)"
        guard removal.total > 0 else { return deleting + "…" }
        return deleting + " — \(Format.count(removal.done)) of \(Format.count(removal.total)) items"
    }

    /// One item on its way to the Trash goes in one step.
    private var canStop: Bool { removal.count > removal.rank || removal.total > 0 }

    var body: some View {
        ZStack {
            Color.clear.frame(height: 0).task {
                try? await Task.sleep(for: .milliseconds(500))
                isLong = !Task.isCancelled
            }
            if isLong {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(verbatim: message)
                            .font(theme.font(11).monospacedDigit())
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        if canStop {
                            Button(removal.isStopping ? "Stopping…" : "Stop", action: stop)
                                .disabled(removal.isStopping)
                                .help("Stop here: what is already gone stays gone, the rest stays in place.")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(theme.accent.opacity(0.10))
                    Divider().overlay(theme.separator)
                }
            }
        }
    }
}

private struct FDABanner: View {
    let onDismiss: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "lock.shield.fill")
                .font(theme.font(16))
                .foregroundStyle(theme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("Grant Full Disk Access once")
                    .font(theme.font(12, .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text("Scan Photos, Mail, Music and other protected folders without repeated permission prompts. After enabling it in Settings, choose Relaunch.")
                    .font(theme.font(11))
                    .foregroundStyle(theme.textSecondary)
            }
            Spacer(minLength: 12)
            Button("Open Settings", action: FullDiskAccess.openSettings)
                .buttonStyle(PrimaryButtonStyle())
                .help("Opens Privacy & Security › Full Disk Access. Tick SpaceMatters there.")
            Button("Relaunch", action: FullDiskAccess.relaunch)
                .buttonStyle(.plain)
                .font(theme.font(12, .medium))
                .foregroundStyle(theme.textSecondary)
                .help("A permission granted while the app runs only applies to the next launch.")
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(theme.font(11, .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textSecondary)
            .help("Hide this. Protected folders stay unreadable, so totals stay lower bounds.")
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(theme.accent.opacity(0.10))
    }
}

private struct TreemapPane: View {
    @Bindable var controller: ScanController
    @Environment(\.theme) private var theme
    /// Persisted map projection. Both modes draw the same scan through the same
    /// controller (tree, zoom, selection, search) — switching never re-scans.
    @AppStorage("mapMode") private var mapMode = MapMode.treemap
    /// Why the last Move to Trash from a map removed nothing.
    @State private var trashError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Breadcrumb(controller: controller)
                MapModePicker(mode: $mapMode)
                    .controlSize(theme.controlSize)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(theme.panelBackground)

            Divider().overlay(theme.separator)
            switch mapMode {
            case .treemap: TreemapView(controller: controller, reportError: { trashError = $0 })
            case .sunburst: SunburstView(controller: controller, reportError: { trashError = $0 })
            }
        }
        .alert("Couldn't move to the Trash", isPresented: Binding(
            get: { trashError != nil }, set: { if !$0 { trashError = nil } }), presenting: trashError) { _ in
            Button("OK", role: .cancel) {}
        } message: { reason in
            Text(reason)
        }
        // The treemap has its own darker canvas; the sunburst floats on the
        // app's panel colour (same as the neighbouring panes).
        .background(mapMode == .treemap ? theme.treemapBackground : theme.panelBackground)
    }
}

/// Treemap ⇄ sunburst switch — two projections of the same scan.
private struct MapModePicker: View {
    @Binding var mode: MapMode

    var body: some View {
        Picker("", selection: $mode) {
            Image(systemName: "rectangle.split.3x3")
                .accessibilityLabel("Treemap")
                .tag(MapMode.treemap)
            Image(systemName: "chart.pie")
                .accessibilityLabel("Sunburst")
                .tag(MapMode.sunburst)
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityLabel("Map style")
        .help("""
            Treemap or sunburst: two maps of the same scan.
            Double-click a folder to dive in; the Go menu has Back and Zoom Out.
            Scroll or drag to move, pinch or turn the wheel to zoom.
            Click to select, click again or press Esc to clear the selection.
            """)
    }
}

/// Clickable path from the scan root to the current zoom. The root stays pinned
/// on the left; deeper segments scroll. Clicking any segment zooms there and
/// updates the selection in both the tree and the treemap.
private struct Breadcrumb: View {
    @Bindable var controller: ScanController
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let path = controller.zoomPath
        HStack(spacing: 4) {
            Button(action: controller.goBack) {
                Image(systemName: "chevron.left").font(theme.font(11, .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(controller.canGoBack ? theme.accent : theme.textSecondary.opacity(0.4))
            .disabled(!controller.canGoBack)
            .help("Back to the previous folder (Go menu)")
            .accessibilityLabel("Back")
            .padding(.trailing, 4)

            Button(action: controller.zoomOut) {
                Image(systemName: "arrow.up.left").font(theme.font(11, .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(controller.canZoomOut ? theme.accent : theme.textSecondary.opacity(0.4))
            .disabled(!controller.canZoomOut)
            .help("Zoom out (⌘↑)")
            .accessibilityLabel("Zoom out")

            if let root = path.first {
                segment(root, isCurrent: path.count == 1)
            }
            if path.count > 1 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(path.dropFirst().enumerated()), id: \.element.id) { idx, node in
                                Image(systemName: "chevron.compact.right")
                                    .font(theme.font(10))
                                    .foregroundStyle(theme.textSecondary)
                                segment(node, isCurrent: idx == path.count - 2)
                                    .id(node.id)
                            }
                        }
                    }
                    .onChange(of: controller.zoomRoot) { _, zoom in
                        if let zoom { withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(zoom.id, anchor: .trailing) } }
                    }
                }
            }

            Spacer(minLength: 8)

            // With nothing selected, what the whole map shows.
            if let sel = controller.selection ?? controller.zoomRoot {
                // On-disk is the number; a notable apparent-size gap (sparse
                // image, compressed content) is spelled out instead of hidden.
                if let d = sel.divergence {
                    Text("\(Format.bytes(d.onDisk)) · \(Format.bytes(d.apparent)) apparent")
                        .font(theme.font(11, .medium).monospacedDigit())
                        .foregroundStyle(theme.textSecondary)
                        .help(d.summary)
                } else {
                    Text(Format.bytes(sel.sizeOnDisk))
                        .font(theme.font(11, .medium).monospacedDigit())
                        .foregroundStyle(theme.textSecondary)
                }
            }
        }
    }

    private func segment(_ node: FSNode, isCurrent: Bool) -> some View {
        Button { controller.navigate(to: node) } label: {
            Text(node.name)
                .font(theme.font(12, isCurrent ? .semibold : .medium))
                .foregroundStyle(isCurrent ? theme.textPrimary : theme.accent)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .help(node.name)
        .accessibilityLabel(node.name)
        .accessibilityValue(Format.bytes(node.sizeOnDisk))
        .accessibilityHint(isCurrent ? "Current folder" : "Zoom to this folder")
        .accessibilityAddTraits(isCurrent ? [.isSelected, .isButton] : .isButton)
    }
}

private struct ToolbarBar: View {
    @Bindable var controller: ScanController
    let app: AppModel
    @Binding var isDark: Bool
    @Environment(\.theme) private var theme
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var searchTask: Task<Void, Never>?
    /// The last query this field applied, to tell its own searches from a change
    /// made elsewhere (a type filter or a rescan clears the search).
    @State private var appliedSearch = ""

    var body: some View {
        HStack(spacing: 12) {
            // Back to the disk-selection splash.
            Button(action: app.showSplash) {
                Label("Home", systemImage: "chevron.backward")
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textPrimary)
            .help("Back to the list of disks, VMs and clusters (⇧⌘H). Discards this analysis.")

            if controller.isScanning {
                Button(action: controller.cancel) {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.textPrimary)
                .help("Stop scanning. What has been measured so far stays on screen.")
                ProgressView().controlSize(.small)
            } else if controller.root != nil {
                Button(action: controller.rescan) {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.textPrimary)
                .help("Measure everything again from scratch (⌘R). Assistant marks are kept.")
            }

            if controller.root != nil {
                Divider().frame(height: theme.scaled(22)).overlay(theme.separator)
                StatsStrip(controller: controller)
            }

            Spacer()

            // Ahead of the search field rather than lost among the trailing
            // glyph buttons: it is a feature to discover, not a preference to
            // adjust. Carries its name because "what does ✦ do" has no answer a
            // pictogram can give.
            if controller.root != nil && !controller.isScanning {
                AssistantButton(app: app)
            }

            if controller.root != nil {
                // Lowest layout priority so a narrowing window shrinks the search
                // field first, before the stats or the segmented pickers give up
                // space (#12).
                searchField
                    .layoutPriority(-1)
                    .help("Filter the outline to folders whose name matches (⌘F).")
                Button("") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0).frame(width: 0)
                    .accessibilityHidden(true)   // a shortcut carrier, not a control
            }

            if controller.root != nil {
                // Counting mode — host scans only (VM scans are always attribution).
                if controller.isHostScan {
                    Picker("", selection: Binding(get: { controller.countingMode }, set: { controller.countingMode = $0 })) {
                        ForEach(CountingMode.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .disabled(controller.isScanning)
                    .accessibilityLabel("Counting mode")
                    .help(
                        """
                        How shared storage is counted (re-scans when changed):

                        • Attribution — every hardlink is charged the full size (“who is responsible for this space”). Matches `du -l`.

                        • Exact — hardlinked files are counted once, so the total matches what the disk actually holds (`du` / `df`).

                        APFS clones (copy-on-write copies) are still counted in full in both modes — they can make the total larger than `df` reports.
                        """
                    )
                }
            }

            // Reconciliation ("why doesn't this match Finder?") — volume scans only.
            if controller.lastVolumes.count == 1 && !controller.isScanning {
                ReconciliationButton(controller: controller)
            }

            // Only once something is marked: a filter that can only ever produce
            // an empty list is worse than no filter.
            if controller.verdictCount > 0 {
                Button { controller.showVerdictsOnly.toggle() } label: {
                    Image(systemName: controller.showVerdictsOnly
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(controller.showVerdictsOnly ? theme.accent : theme.textSecondary)
                .help(controller.showVerdictsOnly
                      ? "Showing only the \(controller.verdictCount) marked folders — click to show everything"
                      : "Show only the \(controller.verdictCount) folders an assistant marked")
                .accessibilityLabel("Filter to marked folders")
            }

            Button { isDark.toggle() } label: {
                Image(systemName: isDark ? "sun.max.fill" : "moon.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textSecondary)
            .help("Toggle theme")
            .accessibilityLabel(isDark ? "Switch to light theme" : "Switch to dark theme")
        }
        // Keep the whole bar on a single row: without this, any text squeezed by
        // a narrow window (button labels, stats) wraps and the bar grows taller
        // instead of the content shrinking (#12).
        .lineLimit(1)
        .font(theme.font(13)).controlSize(theme.controlSize)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(theme.panelBackground)
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            if controller.searchInProgress, !controller.isScanning {
                ProgressView().controlSize(.mini).frame(width: theme.scaled(11))
                    .accessibilityLabel("Searching")
            } else {
                Image(systemName: "magnifyingglass").font(theme.font(11)).foregroundStyle(theme.textSecondary)
            }
            TextField("Search folders…", text: $searchText)
                .textFieldStyle(.plain)
                .font(theme.font(12))
                .frame(minWidth: theme.scaled(60), maxWidth: theme.scaled(150))
                .focused($searchFocused)
                .onSubmit { applySearch(searchText) }
                .onChange(of: searchText) { _, query in debounceSearch(query) }
                .onChange(of: controller.searchQuery, initial: true) { _, query in
                    guard query != appliedSearch else { return }
                    searchTask?.cancel()
                    appliedSearch = query
                    searchText = query
                }
            if !searchText.isEmpty {
                Button { searchText = ""; applySearch("") } label: {
                    Image(systemName: "xmark.circle.fill").font(theme.font(11))
                }
                .buttonStyle(.plain).foregroundStyle(theme.textSecondary)
                .help("Clear the search and show the whole tree again")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(theme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(searchFocused ? theme.accent : theme.separator))
    }

    private func debounceSearch(_ query: String) {
        searchTask?.cancel()
        // Already the applied search: the field was just synced to it. Searching
        // again would drop the type filter that cleared the search.
        guard query != controller.searchQuery else { return }
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            applySearch(query)
        }
    }

    private func applySearch(_ query: String) {
        searchTask?.cancel()
        appliedSearch = query
        controller.setSearch(query)
    }
}

private struct StatsStrip: View {
    @Bindable var controller: ScanController
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 16) {
            Stat(value: Format.bytes(controller.totalSize), label: "total", theme: theme)
            // The apparent (content) total appears only when it notably exceeds
            // what's on disk — sparse disk images, compressed system files. It
            // can legitimately exceed the volume's capacity; the tooltip says why.
            if let d = controller.totalDivergence {
                Stat(value: Format.bytes(d.apparent), label: "apparent", theme: theme)
                    .help(d.summary)
            }
            Stat(value: Format.count(controller.fileCount), label: "files", theme: theme)
            Stat(value: Format.count(controller.dirCount), label: "folders", theme: theme)
            if controller.isScanning {
                Stat(value: Format.rate(controller.filesPerSecond), label: "scan", theme: theme, accent: true)
            } else if controller.phase == .finished {
                Stat(value: Format.seconds(controller.elapsed), label: "done in", theme: theme)
                if let date = controller.scanDate {
                    // J5.2: how stale the result is, refreshed every 30 s.
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Stat(value: Self.ago(date), label: "scanned", theme: theme)
                    }
                }
                // SPEC-11: the map is live — this is the exact sum of the deltas
                // it absorbed since the scan, not a statfs guess.
                if controller.changedBytes != 0 {
                    Stat(value: (controller.changedBytes > 0 ? "+" : "−")
                            + Format.bytes(abs(controller.changedBytes)),
                         label: "live", theme: theme, accent: true)
                }
                if controller.typesDrifted || controller.exactDrifted {
                    Stat(value: "≈", label: "types", theme: theme)
                        .help(controller.exactDrifted
                            ? "Hardlinked files changed — exact dedup can't be re-verified incrementally. File types and counts may drift until the next Rescan."
                            : "Some changes were applied without their old per-type breakdown. File types may drift until the next Rescan.")
                }
            }
            if controller.errorCount > 0 {
                Stat(value: Format.count(controller.errorCount), label: "skipped", theme: theme)
            }
        }
    }

    static func ago(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86400 { return "\(s / 3600)h ago" }
        return "\(s / 86400)d ago"
    }
}

private struct Stat: View {
    let value: String
    let label: String
    let theme: Theme
    var accent: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value)
                .font(theme.font(13, .semibold).monospacedDigit())
                .foregroundStyle(accent ? theme.accent : theme.textPrimary)
            Text(label)
                .font(theme.font(9, .medium))
                .foregroundStyle(theme.textSecondary)
                .textCase(.uppercase)
        }
        // Each stat is the only compressible element in an otherwise fixed-width
        // toolbar, so without this it absorbs all the shrink and wraps its text
        // one glyph per line when the window narrows (#12).
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

private struct EmptyState: View {
    @Bindable var app: AppModel
    @Binding var isDark: Bool
    @Environment(\.theme) private var theme

    @State private var showingRemote = false

    private var sources: SourceList { app.sources }

    /// Cards widen with the text and never narrow with it: their margins don't
    /// shrink, and would take the room from the figures.
    private func cardWidth(_ points: CGFloat) -> CGFloat { max(points, theme.scaled(points)) }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: cardWidth(230), maximum: cardWidth(320)), spacing: 14)]
    }
    /// The disks row uses fixed columns so the cleanup card can be pinned to
    /// the rightmost one whatever the volume count.
    private let diskColumns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 3)

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                VStack(spacing: 8) {
                    Image(systemName: "chart.pie.fill")
                        .font(theme.font(48))
                        .foregroundStyle(theme.accent.opacity(0.9))
                    Text("SpaceMatters")
                        .font(theme.font(24, .bold))
                        .foregroundStyle(theme.textPrimary)
                    Text("Choose what to analyze")
                        .font(theme.font(13))
                        .foregroundStyle(theme.textSecondary)
                }
                .padding(.top, 40)

                disks

                // Always there, so it stays above what is still being looked for:
                // a card must not move while the pointer is on its way to it.
                section("Remote") {
                    LazyVGrid(columns: columns, spacing: 14) {
                        RemoteCard(theme: theme) { showingRemote = true }
                    }
                }

                // In the order they were found, for the same reason.
                ForEach(sources.found.filter { $0 != .volumes }, id: \.self) { kind in
                    cards(for: kind)
                }

                searchStatus

                Color.clear.frame(height: theme.scaled(24))
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 40)
        }
        .sheet(isPresented: $showingRemote) {
            RemoteScanSheet { target in
                showingRemote = false
                app.scanRemote(target)
            } cancel: {
                showingRemote = false
            }
            .environment(\.theme, theme)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 14) {
                Button(action: sources.refresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(theme.font(14))
                }
                .disabled(sources.isSearching)
                .help("Look again for disks, virtual machines, containers and clusters (⌘R)")
                .accessibilityLabel("Refresh")

                Button { isDark.toggle() } label: {
                    Image(systemName: isDark ? "sun.max.fill" : "moon.fill")
                        .font(theme.font(14))
                }
                .help("Toggle theme")
                .accessibilityLabel(isDark ? "Switch to light theme" : "Switch to dark theme")
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.textSecondary)
            .padding(18)
        }
        // What was found last time is on screen already; this only brings it up to
        // date.
        .onAppear { sources.refresh() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            disksChanged()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            disksChanged()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in
            disksChanged()
        }
    }

    private func disksChanged() {
        VolumeIcon.forget()
        sources.refreshVolumes()
    }

    private var disks: some View {
        LazyVGrid(columns: diskColumns, spacing: 14) {
            ForEach(sources.volumes) { volume in
                VolumeCard(volume: volume, theme: theme) { app.scan(volumes: [volume]) }
            }
            if sources.volumes.isEmpty {
                ProgressView().controlSize(.small)
                    .opacity(sources.isSearching ? 1 : 0)
                    .frame(maxWidth: .infinity)
                    .frame(height: splashCardHeight(theme))
            }
            // Spacer cells so the cleanup card lands in the right column.
            let pad = (2 - max(1, sources.volumes.count) % 3 + 3) % 3
            ForEach(0..<pad, id: \.self) { _ in Color.clear }
            CleanupCard(theme: theme) { app.analyzeCleanup() }
        }
        .frame(maxWidth: cardWidth(780))
    }

    @ViewBuilder
    private func cards(for kind: SourceList.Kind) -> some View {
        switch kind {
        case .volumes: // in a row of their own, at the top
            EmptyView()
        case .machines:
            section("Virtual machines") {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(sources.machines) { vm in
                        VMCard(machine: vm, scope: .full, theme: theme) { app.scanVMFilesystem(vm) }
                        VMCard(machine: vm, scope: .containers, theme: theme) { app.scanVMContainers(vm) }
                    }
                }
            }
        case .engines:
            section("Containers") {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(sources.engines) { engine in
                        ContainerEngineCard(engine: engine, theme: theme) { app.analyzeContainers(engine) }
                    }
                }
            }
        case .contexts:
            section("Kubernetes") {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(sources.contexts) { context in
                        KubeContextCard(context: context, theme: theme) { app.analyzeKubernetes(context: context.name) }
                    }
                }
            }
        }
    }

    /// What is still being looked for, and what did not answer: a missing card
    /// must not read as "you have none".
    private var searchStatus: some View {
        VStack(spacing: 6) {
            if sources.isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for \(sources.searchedFor)…")
                }
            }
            ForEach(sources.problems, id: \.self) { problem in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(theme.warning)
                    Text(problem).textSelection(.enabled)
                }
            }
        }
        .font(theme.font(11))
        .foregroundStyle(theme.textSecondary)
        .frame(maxWidth: cardWidth(780), minHeight: theme.scaled(20))
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(theme.font(11, .semibold))
                .foregroundStyle(theme.textSecondary)
                .textCase(.uppercase)
            content()
        }
        .frame(maxWidth: cardWidth(780))
    }
}

private struct VolumeCard: View {
    let volume: Volume
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false
    @State private var icon: NSImage?

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
            .task(id: volume) { icon = await VolumeIcon.load(volume.url) }
            .accessibilityLabel("\(volume.name), \(volume.kindLabel)")
            .accessibilityValue("\(percent)% full, \(Format.bytes(volume.used)) used of \(Format.bytes(volume.total))")
            .accessibilityHint("Analyze disk usage")
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Group {
                    if let icon = icon ?? VolumeIcon.cached(volume.url) {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                    } else {
                        Image(systemName: volume.isInternal ? "internaldrive" : "externaldrive")
                            .font(theme.font(22))
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .frame(width: theme.scaled(32), height: theme.scaled(32))
                VStack(alignment: .leading, spacing: 1) {
                    Text(volume.name)
                        .font(theme.font(13, .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Text(volume.kindLabel)
                        .font(theme.font(10, .medium))
                        .foregroundStyle(theme.textSecondary)
                        .textCase(.uppercase)
                }
                Spacer()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule()
                        .fill(usageColor)
                        .frame(width: max(2, geo.size.width * volume.usedFraction))
                }
            }
            .frame(height: theme.scaled(6))

            HStack {
                // Percentage is a redundant, colour-blind-safe channel for the bar (J10.2).
                Text("\(percent)% · \(Format.bytes(volume.used)) used · \(Format.bytes(volume.available)) free")
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Label("Analyze", systemImage: "play.fill")
                    .font(theme.font(10, .semibold))
                    .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
            }
            .font(theme.font(10).monospacedDigit())
        }
        .padding(14)
        .frame(height: splashCardHeight(theme), alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(theme.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(hovering ? theme.accent : theme.separator, lineWidth: hovering ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    private var usageColor: Color { Theme.usageColor(volume.usedFraction) }
    private var percent: Int { Int((volume.usedFraction * 100).rounded()) }
}

/// Shared height of the disk-row splash cards (`VolumeCard`, `CleanupCard`):
/// the volume stats line can wrap to two lines, so a fixed frame is the only
/// way to keep the row's cards strictly the same size. 116 pt at actual size, of
/// which 50 are margins and gaps: scaled along, they would cost small sizes the
/// second line.
private func splashCardHeight(_ theme: Theme) -> CGFloat { 50 + theme.scaled(66) }

/// Splash card for the Low-Hanging Fruits mode: known-safe cleanup (Trash and
/// well-known dev caches). Mirrors `VolumeCard`'s three-row layout so it lines
/// up pixel-for-pixel with the disk cards it sits next to; the bar row is an
/// empty track (nothing measured until the mode opens).
private struct CleanupCard: View {
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
            .accessibilityLabel("Low-Hanging Fruits, safe cleanup")
            .accessibilityHint("Find and empty the Trash and well-known development caches")
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(theme.font(24))
                    .foregroundStyle(theme.accent)
                    .frame(width: theme.scaled(32), height: theme.scaled(32))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Low-Hanging Fruits")
                        .font(theme.font(13, .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Text("Safe cleanup")
                        .font(theme.font(10, .medium))
                        .foregroundStyle(theme.textSecondary)
                        .textCase(.uppercase)
                }
                Spacer()
            }

            Capsule().fill(theme.barTrack)
                .frame(height: theme.scaled(6))

            HStack {
                Text("Trash · DerivedData · npm · NuGet…")
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                Spacer()
                Label("Analyze", systemImage: "play.fill")
                    .font(theme.font(10, .semibold))
                    .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
            }
            .font(theme.font(10).monospacedDigit())
        }
        .padding(14)
        .frame(height: splashCardHeight(theme), alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.panelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(hovering ? theme.accent : theme.separator, lineWidth: hovering ? 2 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Splash card that opens the SSH connection form (SPEC-06).
private struct RemoteCard: View {
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
    }

    private var label: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .font(theme.font(22))
                .foregroundStyle(theme.accent)
                .frame(width: theme.scaled(32), height: theme.scaled(32))
            VStack(alignment: .leading, spacing: 1) {
                Text("Connect to a server…")
                    .font(theme.font(13, .semibold))
                    .foregroundStyle(theme.textPrimary)
                Text("SSH · read-only")
                    .font(theme.font(10, .medium))
                    .foregroundStyle(theme.textSecondary)
                    .textCase(.uppercase)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(theme.font(11, .semibold))
                .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.panelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(hovering ? theme.accent : theme.separator, lineWidth: hovering ? 2 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// SSH connection form: gathers an `SSHTarget` and launches a read-only remote
/// scan. `BatchMode` means key-based auth only (documented in the note).
private struct RemoteScanSheet: View {
    let scan: (SSHTarget) -> Void
    let cancel: () -> Void
    @Environment(\.theme) private var theme

    @State private var host = ""
    @State private var user = NSUserName()
    @State private var path = "/"
    @State private var port = ""
    @State private var identity = ""
    @State private var useSudo = false

    private var portText: String { port.trimmingCharacters(in: .whitespaces) }
    /// A port that is not one used to be dropped, and the default tried instead.
    private var isPortValid: Bool { portText.isEmpty || Int(portText).map { (1...65_535).contains($0) } == true }
    private var canScan: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !path.isEmpty && isPortValid
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Scan a remote server")
                .font(theme.font(15, .semibold))
                .foregroundStyle(theme.textPrimary)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 9) {
                field("Host", "example.com or 10.0.0.4", text: $host)
                field("User", NSUserName(), text: $user)
                field("Path", "/", text: $path)
                field("Port", "22 (optional)", text: $port)
                if !isPortValid {
                    GridRow {
                        Text("").gridCellColumns(1)
                        Text("A port is a number from 1 to 65535.")
                            .font(theme.font(10))
                            .foregroundStyle(theme.warning)
                    }
                }
                field("Identity file", "~/.ssh/id_ed25519 (optional)", text: $identity)
                GridRow {
                    Text("").gridCellColumns(1)
                    Toggle("Use sudo (for system paths)", isOn: $useSudo)
                        .font(theme.font(11))
                        .toggleStyle(.checkbox)
                }
            }

            Text("Uses key-based auth (BatchMode) and GNU `find`. The remote tree is read-only — no Trash or Reveal in Finder.")
                .font(theme.font(10))
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(action: cancel) { Text("Cancel").font(theme.font(13)) }
                    .keyboardShortcut(.cancelAction)
                Button {
                    scan(SSHTarget(
                        user: user.trimmingCharacters(in: .whitespaces),
                        host: host.trimmingCharacters(in: .whitespaces),
                        port: Int(portText),
                        path: path.isEmpty ? "/" : path,
                        identityFile: identity.isEmpty ? nil : (identity as NSString).expandingTildeInPath,
                        useSudo: useSudo))
                } label: {
                    Text("Scan").font(theme.font(13))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canScan)
            }
            .controlSize(.regular)
        }
        .font(theme.font(13)).controlSize(theme.controlSize)
        .padding(20)
        .frame(width: theme.scaled(420))
        .background(theme.windowBackground)
    }

    private func field(_ label: String, _ placeholder: String, text: Binding<String>) -> some View {
        GridRow {
            Text(label)
                .font(theme.font(11, .medium))
                .foregroundStyle(theme.textSecondary)
                .gridColumnAlignment(.trailing)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(theme.font(12))
        }
    }
}

private struct VMCard: View {
    let machine: VMMachine
    let scope: VMScope
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false

    private var enabled: Bool { machine.running }
    private var title: String { "\(machine.runtime.rawValue) — \(scope == .full ? "Full VM" : "Containers")" }
    private var subtitle: String { scope == .full ? machine.name : "Image & container storage" }
    private var icon: String { scope == .full ? "cube.transparent.fill" : "square.stack.3d.up.fill" }

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RowButtonStyle())
            .disabled(!enabled)
            .onHover { if enabled { hovering = $0 } }
            .help(enabled ? "Analyze this VM" : "\(machine.runtime.rawValue) is stopped — start it to analyze")
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(theme.font(20))
                    .foregroundStyle(enabled ? theme.accent : theme.textSecondary)
                    .frame(width: theme.scaled(32))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(theme.font(13, .semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(theme.font(10, .medium))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                if !enabled {
                    Text("Stopped")
                        .font(theme.font(9, .bold))
                        .foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(theme.barTrack))
                }
            }

            HStack {
                Text("\(Format.bytes(machine.diskBytes)) VM disk")
                    .font(theme.font(10).monospacedDigit())
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                if enabled {
                    Label("Analyze", systemImage: "play.fill")
                        .font(theme.font(10, .semibold))
                        .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.panelBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(enabled && hovering ? theme.accent : theme.separator, lineWidth: enabled && hovering ? 2 : 1)
        )
        .opacity(enabled ? 1 : 0.5)
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

private struct ContainerEngineCard: View {
    let engine: ContainerEngine
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
            .help("Analyze \(engine.displayName) images & containers")
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(theme.font(20))
                    .foregroundStyle(theme.accent)
                    .frame(width: theme.scaled(32))
                VStack(alignment: .leading, spacing: 1) {
                    Text(engine.displayName)
                        .font(theme.font(13, .semibold))
                        .foregroundStyle(theme.textPrimary)
                    Text("Images, layers & volumes")
                        .font(theme.font(10, .medium))
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer()
            }
            HStack {
                Text("Container engine")
                    .font(theme.font(10))
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Label("Analyze", systemImage: "play.fill")
                    .font(theme.font(10, .semibold))
                    .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.panelBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(hovering ? theme.accent : theme.separator, lineWidth: hovering ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

private struct KubeContextCard: View {
    let context: K8sContext
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
            .help("Analyze PVC storage on \(context.name)")
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: "sailboat.fill")
                    .font(theme.font(20)).foregroundStyle(theme.accent).frame(width: theme.scaled(32))
                VStack(alignment: .leading, spacing: 1) {
                    Text(context.name)
                        .font(theme.font(13, .semibold)).foregroundStyle(theme.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    Text("PVCs · usage · storage")
                        .font(theme.font(10, .medium)).foregroundStyle(theme.textSecondary)
                }
                Spacer()
                if context.isCurrent {
                    Text("current").font(theme.font(9, .bold)).foregroundStyle(theme.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(theme.badgeFill(theme.accent)))
                }
            }
            HStack {
                Text("Kube context").font(theme.font(10)).foregroundStyle(theme.textSecondary)
                Spacer()
                Label("Analyze", systemImage: "play.fill")
                    .font(theme.font(10, .semibold))
                    .foregroundStyle(hovering ? theme.accent : theme.textSecondary)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.panelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12)
            .strokeBorder(hovering ? theme.accent : theme.separator, lineWidth: hovering ? 2 : 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// A card or a row that is one big button. It draws nothing but the pressed
/// state, so the label keeps its look, while the keyboard and VoiceOver get what
/// a tap gesture never gives them: something to reach and to press.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(theme.font(12, .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(theme.accentFill.opacity(configuration.isPressed ? 0.75 : 1))
            )
    }
}
