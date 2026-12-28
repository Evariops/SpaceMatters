import SwiftUI

/// Kubernetes storage mode: namespaces → pods → PVCs on the left (with live
/// used-vs-max, access mode, storage class, status) and a PVC treemap on the
/// right. Fills in progressively as data arrives.
struct KubernetesResultView: View {
    @Bindable var controller: KubernetesController
    let app: AppModel
    @Binding var isDark: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().overlay(theme.separator)

            if case .failed(let reason) = controller.state {
                FailurePane(title: "“\(controller.contextName)” did not list its volume claims", message: reason,
                            retry: { controller.refresh() })
            } else if !controller.hasContent {
                WaitingPane(title: "Asking “\(controller.contextName)” for its volume claims…",
                            step: controller.step, stop: { controller.cancelLoad() })
            } else if controller.pvcs.isEmpty {
                // The cluster answered, and this is the answer.
                VStack(spacing: 0) {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(theme.font(28)).foregroundStyle(theme.textSecondary)
                        Text("No volume claims in “\(controller.contextName)”")
                            .font(theme.font(13, .medium)).foregroundStyle(theme.textPrimary)
                        Text("The cluster answered: it has no PersistentVolumeClaim in any namespace.")
                            .font(theme.font(11)).foregroundStyle(theme.textSecondary)
                            .multilineTextAlignment(.center)
                        if !controller.reclaimablePVs.isEmpty {
                            Text("\(controller.reclaimablePVs.count) released or available volumes still hold "
                                 + "\(Format.bytes(controller.reclaimableBytes)).")
                                .font(theme.font(11)).foregroundStyle(theme.textPrimary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    ProblemLines(problems: controller.problems)
                }
                .background(theme.windowBackground)
            } else {
                summaryStrip
                Divider().overlay(theme.separator)
                HSplitView {
                    K8sOutlineView(controller: controller)
                        .frame(minWidth: theme.scaled(340), idealWidth: theme.scaled(440), maxWidth: theme.scaled(680))
                    K8sTreemap(controller: controller)
                        .frame(minWidth: theme.scaled(360))
                }
                ProblemLines(problems: controller.problems)
            }
        }
        .background(theme.windowBackground)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button(action: app.showSplash) { Label("Home", systemImage: "chevron.backward") }
                .buttonStyle(.plain).foregroundStyle(theme.textPrimary)
            Button(action: controller.refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
                .buttonStyle(.plain).foregroundStyle(theme.textPrimary)
                .disabled(controller.state == .loading)
                .help("Ask the cluster again (⌘R)")
            Divider().frame(height: theme.scaled(22)).overlay(theme.separator)
            Text(controller.contextName)
                .font(theme.font(13, .semibold)).foregroundStyle(theme.textPrimary)

            if controller.state == .loading, controller.hasContent {
                RefreshStatus(step: loadStep, stop: { controller.cancelLoad() })
            }

            Spacer()

            Picker("", selection: Binding(get: { controller.metric }, set: { controller.metric = $0 })) {
                ForEach(KubernetesController.Metric.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).fixedSize()
            // Never locked on "used": without usage data that is an empty map, and
            // Capacity is the way out of it.
            .disabled(!controller.usageAvailable && controller.metric == .capacity)
            .help(controller.usageAvailable ? "Size by provisioned capacity or live usage" : "Live usage unavailable")

            Button { isDark.toggle() } label: { Image(systemName: isDark ? "sun.max.fill" : "moon.fill") }
                .buttonStyle(.plain).foregroundStyle(theme.textSecondary)
                .accessibilityLabel(isDark ? "Switch to light theme" : "Switch to dark theme")
        }
        .font(theme.font(13)).controlSize(theme.controlSize)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(theme.panelBackground)
    }

    private var loadStep: String? {
        controller.nodesTotal > 0
            ? "Reading live usage — \(controller.nodesScanned) of \(controller.nodesTotal) nodes"
            : controller.step
    }

    private var summaryStrip: some View {
        HStack(spacing: 12) {
            statCard("Provisioned", value: Format.bytes(controller.totalCapacity), sub: "\(controller.pvcs.count) PVCs")
            statCard("Used", value: controller.usageAvailable ? Format.bytes(controller.totalUsed) : "—",
                     sub: controller.usageAvailable && controller.totalCapacity > 0
                        ? "\(Int(Double(controller.totalUsed) / Double(controller.totalCapacity) * 100))% of provisioned"
                        : "live stats off")
            statCard("Namespaces", value: "\(controller.namespaceCount)",
                     sub: "\(controller.boundCount) bound · \(controller.pendingCount) pending")
            if !controller.reclaimablePVs.isEmpty {
                statCard("Reclaimable PVs", value: Format.bytes(controller.reclaimableBytes),
                         sub: "\(controller.reclaimablePVs.count) released/available", warn: true)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.panelBackground)
    }

    private func statCard(_ title: String, value: String, sub: String, warn: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased()).font(theme.font(9, .bold)).foregroundStyle(theme.textSecondary)
            Text(value).font(theme.font(17, .semibold).monospacedDigit())
                .foregroundStyle(warn ? theme.warning : theme.textPrimary)
            Text(sub).font(theme.font(10)).foregroundStyle(theme.textSecondary)
        }
        .frame(width: theme.scaled(160), alignment: .leading).padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.separator))
    }
}

// MARK: Left outline (namespace → pod → PVC)

private struct K8sOutlineView: View {
    @Bindable var controller: KubernetesController
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(controller.rows()) { row in
                    rowView(row)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .id(row.id)
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 1)
            .scrollContentBackground(.hidden)
            .background(theme.panelBackground)
            .onChange(of: controller.selection) { _, sel in
                guard let sel else { return }
                // Async so any reveal-driven expansion is applied before we scroll.
                DispatchQueue.main.async {
                    guard let rid = controller.scrollTarget(for: sel) else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { proxy.scrollTo(rid, anchor: .center) }
                }
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: KubernetesController.OutlineRow) -> some View {
        let barColor = row.colorKey.isEmpty ? theme.accent : theme.color(forHashable: row.colorKey)
        switch row.kind {
        case let .root(name):
            TreeHeaderRow(row: row, isSelected: controller.selection == nil, swatch: nil, icon: "sailboat.fill",
                          name: name, barColor: barColor, bold: true,
                          onToggle: { controller.toggleRoot() }, onSelect: { controller.selection = nil })
        case let .namespace(name):
            TreeHeaderRow(row: row, isSelected: controller.selection == .namespace(name),
                          swatch: theme.color(forHashable: name), icon: nil, name: name, barColor: barColor, bold: true,
                          onToggle: { controller.toggleNamespace(name) }, onSelect: { controller.selection = .namespace(name) })
        case let .pod(key, name):
            TreeHeaderRow(row: row, isSelected: controller.selection == .pod(key), swatch: nil,
                          icon: name.hasPrefix("(") ? "questionmark.circle" : "cube.fill", name: name, barColor: barColor, bold: false,
                          onToggle: { controller.togglePod(key) }, onSelect: { controller.selection = .pod(key) })
        case let .pvc(pvc):
            PVCRow(pvc: pvc, row: row, barColor: barColor, isSelected: controller.selection == .pvc(pvc.id)) {
                controller.selection = .pvc(pvc.id)
            }
        }
    }
}

/// Footprint bar (size relative to siblings) + consumption pie + used/capacity.
private struct RowMetrics: View {
    let sizeFraction: Double
    let barColor: Color
    let usageFraction: Double?
    let used: Int64
    let capacity: Int64
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                Capsule().fill(theme.barTrack)
                Capsule().fill(barColor).frame(width: max(2, theme.scaled(90) * min(1, sizeFraction)))
            }
            .frame(width: theme.scaled(90), height: theme.scaled(6))

            if let usageFraction {
                PieGauge(fraction: usageFraction).frame(width: theme.scaled(13), height: theme.scaled(13))
            } else {
                Color.clear.frame(width: theme.scaled(13), height: theme.scaled(13))
            }

            // Unknown is not zero: no figure until a node reported one.
            Text("\(usageFraction == nil ? "—" : Format.bytes(used)) / \(Format.bytes(capacity))")
                .font(theme.font(10, .medium).monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(126), alignment: .trailing)
        }
    }
}

/// A little consumption gauge: filled proportion, green → amber (70%) → red (90%),
/// the same thresholds as the disk volume gauges (F6).
private struct PieGauge: View {
    let fraction: Double
    @Environment(\.theme) private var theme

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size)
            ctx.fill(Path(ellipseIn: rect), with: .color(theme.barTrack))
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(size.width, size.height) / 2
            var wedge = Path()
            wedge.move(to: center)
            wedge.addArc(center: center, radius: radius, startAngle: .degrees(-90),
                         endAngle: .degrees(-90 + 360 * min(1, max(0, fraction))), clockwise: false)
            wedge.closeSubpath()
            ctx.fill(wedge, with: .color(color))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Usage")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent, \(Theme.usageLevel(fraction))")
    }

    // Unified capacity thresholds (F6): same green/amber/red as disk volumes.
    private var color: Color { Theme.usageColor(fraction) }
}

private struct TreeHeaderRow: View {
    let row: KubernetesController.OutlineRow
    let isSelected: Bool
    let swatch: Color?
    let icon: String?
    let name: String
    let barColor: Color
    let bold: Bool
    let onToggle: () -> Void
    let onSelect: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) { label }
            .buttonStyle(RowButtonStyle())
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            // Beside the row's button rather than inside it: a button nested in
            // another one is never reached.
            .overlay(alignment: .leading) {
                Button(action: onToggle) {
                    Image(systemName: "chevron.right").rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .font(theme.font(9, .bold)).foregroundStyle(theme.textSecondary)
                        .frame(width: theme.scaled(12)).frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowButtonStyle())
                .accessibilityLabel(row.isExpanded ? "Collapse \(name)" : "Expand \(name)")
                .padding(.leading, theme.scaled(CGFloat(row.depth) * 14 + 8))
            }
            .onHover { hovering = $0 }
    }

    private var label: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: theme.scaled(12), height: 1)   // the chevron's place
            if let swatch { RoundedRectangle(cornerRadius: 2).fill(swatch).frame(width: theme.scaled(9), height: theme.scaled(9)) }
            if let icon { Image(systemName: icon).font(theme.font(10)).foregroundStyle(theme.textSecondary).frame(width: theme.scaled(14)) }
            Text(name).font(theme.font(12, bold ? .semibold : .regular))
                .foregroundStyle(theme.textPrimary).lineLimit(1).truncationMode(.middle)
            Text("\(row.count)").font(theme.font(10).monospacedDigit()).foregroundStyle(theme.textSecondary)
            Spacer(minLength: 8)
            RowMetrics(sizeFraction: row.sizeFraction, barColor: barColor, usageFraction: row.usageFraction,
                       used: row.used, capacity: row.capacity)
        }
        .padding(.leading, theme.scaled(CGFloat(row.depth) * 14 + 8)).padding(.trailing, 10).padding(.vertical, 4)
        .background(isSelected ? theme.rowSelected : (hovering ? theme.rowHover : .clear))
        .contentShape(Rectangle())
    }
}

private struct PVCRow: View {
    let pvc: PVCInfo
    let row: KubernetesController.OutlineRow
    let barColor: Color
    let isSelected: Bool
    let onSelect: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) { label }
            .buttonStyle(RowButtonStyle())
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            .onHover { hovering = $0 }
            .contextMenu {
                Button { copy(pvc.id) } label: { Label("Copy namespace/name", systemImage: "doc.on.doc") }
                if let pv = pvc.volumeName { Button { copy(pv) } label: { Label("Copy PV name", systemImage: "doc.on.doc") } }
            }
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(pvc.name).font(theme.font(12)).foregroundStyle(theme.textPrimary).lineLimit(1).truncationMode(.middle)
                Text(pvc.storageClass).font(theme.font(9)).foregroundStyle(theme.textSecondary).lineLimit(1)
                Spacer(minLength: 6)
                // On the selection's blue, a coloured badge sinks: plain text there.
                badge(pvc.accessShort, color: isSelected ? theme.textPrimary : theme.accent)
                if pvc.phase != "Bound" { badge(pvc.phase, color: isSelected ? theme.textPrimary : theme.warning) }
            }
            HStack {
                Spacer(minLength: 0)
                RowMetrics(sizeFraction: row.sizeFraction, barColor: barColor, usageFraction: pvc.usageFraction,
                           used: pvc.used ?? 0, capacity: pvc.capacity)
            }
        }
        .padding(.leading, theme.scaled(CGFloat(row.depth) * 14 + 8)).padding(.trailing, 10).padding(.vertical, 5)
        .background(isSelected ? theme.rowSelected : (hovering ? theme.rowHover : .clear))
        .contentShape(Rectangle())
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text).font(theme.font(8, .bold)).foregroundStyle(color)
            .padding(.horizontal, 4).padding(.vertical, 1).background(Capsule().fill(theme.badgeFill(color)))
    }
    private func copy(_ s: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
}

// MARK: Treemap (namespace → PVC)

private struct K8sTreemap: View {
    @Bindable var controller: KubernetesController
    @Environment(\.theme) private var theme
    @State private var hovered: PVCInfo?
    // Memoised layout: recomputed only when the data or the size changes, never on
    // hover — mirroring the filesystem treemap so hovering stays free.
    @State private var tiles: [Tile] = []
    @State private var lastSize: CGSize = .zero

    private struct Tile { let rect: CGRect; let pvc: PVCInfo; let namespace: String }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                theme.treemapBackground
                Canvas { ctx, _ in
                    for tile in tiles {
                        let path = Path(tile.rect)
                        ctx.fill(path, with: .color(color(for: tile)))
                        if tile.rect.width > 3 && tile.rect.height > 3 {
                            ctx.stroke(path, with: .color(theme.treemapBorder), lineWidth: 0.6)
                        }
                    }
                }
                .drawingGroup()

                let highlighted = controller.highlightedPVCIDs()
                if !highlighted.isEmpty {
                    let hi = tiles.filter { highlighted.contains($0.pvc.id) }
                    // Dim everything except the selected region (a namespace, a pod's
                    // PVCs, or a single PVC).
                    Canvas { ctx, size in
                        var p = Path(CGRect(origin: .zero, size: size))
                        for tile in hi { p.addRect(tile.rect) }
                        ctx.fill(p, with: .color(.black.opacity(0.5)), style: FillStyle(eoFill: true))
                    }
                    if let box = boundingBox(hi) {
                        Rectangle().strokeBorder(Color.black.opacity(0.85), lineWidth: 4)
                            .frame(width: box.width, height: box.height).offset(x: box.minX, y: box.minY)
                        Rectangle().strokeBorder(Color.white, lineWidth: 2)
                            .frame(width: box.width, height: box.height).offset(x: box.minX, y: box.minY)
                    }
                }
            }
            .overlay {
                if tiles.isEmpty {
                    Text(controller.metric == .used
                         ? "No usage reported yet. Switch to Capacity to see every volume."
                         : "No volume has a size to show.")
                        .font(theme.font(12)).foregroundStyle(theme.textSecondary)
                        .multilineTextAlignment(.center).padding()
                }
            }
            .contentShape(Rectangle())
            // One element for the whole drawing: the outline beside it has every
            // volume, by name and with its figures.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Volume map, \(tiles.count) volumes sized by \(controller.metric.label)")
            .onContinuousHover { phase in
                if case .active(let pt) = phase { hovered = tiles.last(where: { $0.rect.contains(pt) })?.pvc } else { hovered = nil }
            }
            .onTapGesture { pt in
                if let tile = tiles.last(where: { $0.rect.contains(pt) }) { controller.revealPVC(tile.pvc.id) }
            }
            .overlay(alignment: .bottomLeading) {
                if let hovered { hoverLabel(hovered).padding(8).allowsHitTesting(false) }
            }
            .onAppear { lastSize = geo.size; tiles = computeTiles(size: geo.size) }
            .onChange(of: geo.size) { _, s in lastSize = s; tiles = computeTiles(size: s) }
            // The claims themselves, not how many: a refresh replaces them with as
            // many others, and each node that answers fills some in.
            .onChange(of: controller.pvcs) { _, _ in tiles = computeTiles(size: lastSize) }
            .onChange(of: controller.metric) { _, _ in tiles = computeTiles(size: lastSize) }
        }
    }

    private func computeTiles(size: CGSize) -> [Tile] {
        let groups = controller.treemapGroups()
        guard !groups.isEmpty, size.width > 1, size.height > 1 else { return [] }
        let rect = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
        let nsRects = TreemapLayout.squarify(groups.map { Double($0.total) }, into: rect)
        var tiles: [Tile] = []
        for (i, group) in groups.enumerated() {
            let rects = TreemapLayout.squarify(group.pvcs.map { Double(controller.size($0)) }, into: nsRects[i])
            for (j, pvc) in group.pvcs.enumerated() where rects[j].width > 0 && rects[j].height > 0 {
                tiles.append(Tile(rect: rects[j], pvc: pvc, namespace: group.name))
            }
        }
        return tiles
    }

    private func boundingBox(_ tiles: [Tile]) -> CGRect? {
        guard let first = tiles.first else { return nil }
        var box = first.rect
        for tile in tiles.dropFirst() { box = box.union(tile.rect) }
        return box
    }

    private func color(for tile: Tile) -> Color {
        let base = theme.color(forHashable: tile.namespace)
        guard let frac = tile.pvc.usageFraction else { return base.opacity(0.55) }
        return base.opacity(0.45 + 0.5 * frac)
    }

    private func hoverLabel(_ pvc: PVCInfo) -> some View {
        let usage = pvc.used.map { "\(Format.bytes($0)) / \(Format.bytes(pvc.capacity))" } ?? Format.bytes(pvc.capacity)
        return HStack(spacing: 6) {
            Image(systemName: "externaldrive.fill").foregroundStyle(theme.accent)
            Text("\(pvc.namespace)/\(pvc.name)").foregroundStyle(theme.textPrimary).lineLimit(1)
            Text(usage).foregroundStyle(theme.textSecondary)
        }
        .font(theme.font(11, .medium))
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(theme.panelBackground.opacity(0.95))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(theme.separator)))
    }
}
