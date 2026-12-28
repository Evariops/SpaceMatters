import SwiftUI

/// Container-mode visualization: a `system df` summary with reclaimable space,
/// then images expandable into their layers (size + the build command that made
/// them), plus containers and volumes. Cleanup actions (prune / remove) included.
struct ContainerResultView: View {
    @Bindable var controller: ContainerController
    let app: AppModel
    @Binding var isDark: Bool
    @Environment(\.theme) private var theme

    private enum PruneKind: Identifiable { case images, containers, volumes; var id: Int { hashValue } }
    /// The confirmation waiting for an answer, if any. Errors do not live here
    /// — they come from the controller and are merged in by `dialog`.
    @State private var pending: Dialog?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().overlay(theme.separator)

            if case .failed(let reason) = controller.state {
                FailurePane(title: "\(controller.engineName) did not say what it stores", message: reason,
                            retry: { controller.refresh() })
            } else if controller.hasContent {
                summaryStrip
                Divider().overlay(theme.separator)
                outline
                ProblemLines(problems: controller.problems)
            } else {
                WaitingPane(title: "Asking \(controller.engineName) what it stores…", step: controller.step,
                            stop: { controller.cancelLoad() })
            }
            // At the bottom: it comes and goes, and nothing above may move under
            // the pointer when it does.
            actionLine
        }
        .background(theme.windowBackground)
        // Exactly one alert modifier. SwiftUI presents a single alert per view,
        // so stacking several silently disables all but one — a button that
        // does nothing, with nothing in the log to explain it. Routing every
        // dialog through one binding makes that failure impossible rather than
        // merely fixed.
        .alert(item: dialog) { alert(for: $0) }
    }

    /// Everything this view can put in front of the user, confirmations and
    /// failures alike, so they share the single alert slot.
    private enum Dialog: Identifiable {
        case prune(PruneKind)
        case remove(CImage)
        case trim
        case failure(String)

        var id: String {
            switch self {
            case .prune(let kind): return "prune-\(kind.id)"
            case .remove(let image): return "remove-\(image.id)"
            case .trim: return "trim"
            case .failure(let message): return "failure-\(message)"
            }
        }
    }

    /// Merges the pending confirmation with the controller's error channel. A
    /// failure wins: it can only arrive after an action started, by which point
    /// the confirmation that launched it is gone.
    private var dialog: Binding<Dialog?> {
        Binding(
            get: { controller.actionError.map(Dialog.failure) ?? pending },
            set: { newValue in
                guard newValue == nil else { return }
                pending = nil
                controller.clearActionError()
            })
    }

    private func alert(for dialog: Dialog) -> Alert {
        switch dialog {
        case .prune(let kind): return pruneAlert(kind)
        case .remove(let image): return removeAlert(image)
        case .trim: return trimAlert
        case .failure(let message):
            return Alert(title: Text("Action failed"), message: Text(message),
                         dismissButton: .cancel(Text("OK")))
        }
    }

    /// Non-destructive, and the message says so plainly: `fstrim` only tells the
    /// host which blocks the guest already considers free. Nothing inside the VM
    /// is removed — that is what the reclaim buttons are for, and doing them
    /// first is what makes this worth running.
    private var trimAlert: Alert {
        Alert(
            title: Text("Return free space to the Mac?"),
            message: Text("Nothing inside the VM is deleted. This tells the Mac which blocks the "
                          + "machine has already freed, so its disk image can shrink.\n\n"
                          + "Reclaim unused images and volumes first — this only hands back what "
                          + "is already free."),
            primaryButton: .default(Text("Reclaim")) { controller.trimMachineDisk() },
            secondaryButton: .cancel())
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
            .disabled(!controller.canRefresh)
            .help("Ask \(controller.engineName) again (⌘R)")

            Divider().frame(height: theme.scaled(22)).overlay(theme.separator)
            Text("\(controller.engineName) containers")
                .font(theme.font(13, .semibold))
                .foregroundStyle(theme.textPrimary)

            if controller.state == .loading, controller.hasContent, controller.runningAction == nil {
                RefreshStatus(step: controller.step, stop: { controller.cancelLoad() })
            }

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

    // MARK: Running action

    /// The action under way, then what it came to. It is there again on the way
    /// back from another screen, where it goes on.
    @ViewBuilder
    private var actionLine: some View {
        if let action = controller.runningAction {
            statusBar {
                ProgressView().controlSize(.small)
                Text("\(controller.runningEngine) — \(action)…")
            } button: {
                Button(controller.isStoppingAction ? "Stopping…" : "Stop", action: controller.stopAction)
                    .disabled(controller.isStoppingAction)
                    .help("Stop here: what is already gone stays gone, the rest stays in place.")
            }
        } else if let outcome = controller.lastOutcome {
            statusBar {
                Image(systemName: "info.circle").foregroundStyle(theme.accent).accessibilityHidden(true)
                Text(outcome).textSelection(.enabled)
            } button: {
                Button("Dismiss", action: controller.dismissOutcome)
            }
        }
    }

    private func statusBar(@ViewBuilder _ content: () -> some View,
                           @ViewBuilder button: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider().overlay(theme.separator)
            HStack(spacing: 10) {
                content()
                Spacer(minLength: 8)
                button().controlSize(.small)
            }
            .font(theme.font(11)).foregroundStyle(theme.textPrimary)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(theme.panelBackground)
        }
    }

    // MARK: Summary

    private var summaryStrip: some View {
        HStack(spacing: 12) {
            summaryCard(controller.imagesRow, title: "Images", prune: .images)
            summaryCard(controller.containersRow, title: "Containers", prune: .containers)
            summaryCard(controller.volumesRow, title: "Volumes", prune: .volumes)
            if let disk = controller.machineDisk { hostDiskCard(disk) }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(theme.panelBackground)
    }

    /// The fourth card is not a fourth kind of thing to prune — it is the other
    /// side of the same bytes. The three cards to its left count space *inside*
    /// the VM; this one counts what the VM's disk image occupies on the Mac,
    /// which is what the user actually came to reclaim. Keeping them adjacent is
    /// the point: it is the only place the app can show that pruning 15 GB of
    /// images moved nothing on the host yet.
    private func hostDiskCard(_ disk: CMachineDisk) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("ON THIS MAC")
                    .font(theme.font(9, .bold)).foregroundStyle(theme.textSecondary)
                Spacer()
                Text(disk.machine)
                    .font(theme.font(9, .bold)).foregroundStyle(theme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Text(Format.bytes(disk.onDisk))
                .font(theme.font(17, .semibold).monospacedDigit())
                .foregroundStyle(theme.textPrimary)
            Button { pending = .trim } label: {
                Text(controller.runningAction == "Reclaim host disk" ? "Reclaiming…" : "Reclaim host disk")
                    .font(theme.font(10, .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    // Not the colour of the buttons beside it: this one deletes
                    // nothing.
                    .background(Capsule().fill(theme.accentFill))
            }
            .buttonStyle(.plain)
            .disabled(!controller.canAct)
            .opacity(controller.canAct ? 1 : 0.5)

            Text(trimFootnote(disk))
                .font(theme.font(9)).foregroundStyle(theme.textSecondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: theme.scaled(170), alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.separator))
        .help("\(disk.imagePath)\nDeclared \(Format.bytes(disk.apparent)), allocated "
              + "\(Format.bytes(disk.onDisk)). Only the allocated figure is real disk usage.")
    }

    /// After a trim, the measured result — including zero, which is a real and
    /// common answer (nothing was deleted inside since the last trim) and must
    /// not be dressed up as a failure. Otherwise, the sparse gap.
    private func trimFootnote(_ disk: CMachineDisk) -> String {
        if let freed = controller.lastTrimFreed {
            return freed > 0
                ? "returned \(Format.bytes(freed)) to the Mac"
                : "already trimmed — prune inside first"
        }
        return "of \(Format.bytes(disk.apparent)) declared"
    }

    private func summaryCard(_ row: CDFRow?, title: String, prune: PruneKind) -> some View {
        let size = row?.size ?? 0
        let reclaimable = row?.reclaimable ?? 0
        let count = row?.total ?? 0
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title.uppercased())
                    .font(theme.font(9, .bold)).foregroundStyle(theme.textSecondary)
                Spacer()
                Text("\(count)")
                    .font(theme.font(9, .bold).monospacedDigit()).foregroundStyle(theme.textSecondary)
            }
            Text(Format.bytes(size))
                .font(theme.font(17, .semibold).monospacedDigit())
                .foregroundStyle(theme.textPrimary)
            // The button names its *scope*, not a number. Every prune here
            // touches only what nothing references — putting a size on the
            // button made it read as a promise of bytes, when the promise that
            // matters is which items are safe from it. The figure stays
            // underneath, where it is a measurement rather than a label.
            if reclaimable > 0 {
                Button { pending = .prune(prune) } label: {
                    Text("Reclaim unused")
                        .font(theme.font(10, .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(theme.warningFill))
                }
                .buttonStyle(.plain)
                .disabled(!controller.canAct)
                .opacity(controller.canAct ? 1 : 0.5)
                .accessibilityLabel("Reclaim unused \(title.lowercased())")
                Text("\(Format.bytes(reclaimable)) reclaimable")
                    .font(theme.font(9)).foregroundStyle(theme.textSecondary)
            } else {
                Text("nothing unused to reclaim")
                    .font(theme.font(10)).foregroundStyle(theme.textSecondary)
            }
        }
        .frame(width: theme.scaled(150), alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(theme.windowBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.separator))
    }

    // MARK: Outline

    private var outline: some View {
        ScrollView {
            // Regular VStack (not Lazy): container data is small, and LazyVStack
            // glitches when expanding a row near the bottom.
            VStack(alignment: .leading, spacing: 0) {
                // The rows below sum to several times the Images card, and a
                // reader who adds them up is entitled to know why before they
                // conclude the app is wrong: an image's size counts every layer
                // it holds, including the ones its neighbours hold too.
                sectionHeader("Images", count: controller.images.count,
                              note: "sizes include shared layers — see the Images card for what pruning frees")
                let groups = controller.imageGroups
                let maxGroup = groups.first?.size ?? 1
                ForEach(groups) { group in
                    // A lone image needs no wrapper: it renders exactly as
                    // before, so grouping only ever adds a level where there is
                    // something to collapse.
                    if group.isSingle, let image = group.images.first {
                        imageRows(for: [image], max: maxGroup)
                    } else {
                        ImageGroupRow(
                            group: group,
                            fraction: ratio(group.size, maxGroup),
                            isExpanded: controller.expandedGroups.contains(group.id),
                            onToggle: { controller.toggle(group: group) })
                        if controller.expandedGroups.contains(group.id) {
                            imageRows(for: group.images,
                                      max: group.images.first?.size ?? 1, indent: 18)
                        }
                    }
                }

                if !controller.containers.isEmpty {
                    sectionHeader("Containers", count: controller.containers.count)
                    ForEach(controller.containers) { c in ContainerRow(container: c) }
                }
                if !controller.volumes.isEmpty {
                    sectionHeader("Volumes", count: controller.volumes.count)
                    ForEach(controller.volumes) { v in VolumeRow(volume: v) }
                }
            }
            .padding(.vertical, 4)
        }
        .background(theme.panelBackground)
    }

    /// The image rows themselves, each still expanding to its layers. Shared by
    /// the ungrouped and grouped paths so a nested row behaves identically to a
    /// top-level one.
    @ViewBuilder
    private func imageRows(for images: [CImage], max: Int64, indent: CGFloat = 0) -> some View {
        ForEach(images) { image in
            ImageRow(
                image: image,
                fraction: ratio(image.size, max),
                indent: indent,
                isExpanded: controller.expandedImages.contains(image.id),
                canRemove: controller.canAct,
                onToggle: { controller.toggle(image) },
                onRemove: { pending = .remove(image) }
            )
            if controller.expandedImages.contains(image.id) {
                layerRows(for: image, indent: indent)
            }
        }
    }

    @ViewBuilder
    private func layerRows(for image: CImage, indent: CGFloat) -> some View {
        switch controller.layers(for: image) {
        case .loading:
            layerNote("Loading layers…", indent: indent)
        case .loaded(let layers):
            let maxLayer = layers.map(\.size).max() ?? 1
            if layers.isEmpty { layerNote("\(controller.engineName) lists no layers for it.", indent: indent) }
            ForEach(layers) { layer in
                LayerRow(layer: layer, fraction: ratio(layer.size, maxLayer))
            }
        case .failed(let reason):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                layerNote("Layers not listed — \(reason)", indent: indent)
                Button("Try Again") { controller.loadLayersIfNeeded(image) }
                    .controlSize(.small)
            }
        }
    }

    private func layerNote(_ text: String, indent: CGFloat) -> some View {
        Text(text)
            .font(theme.font(11)).foregroundStyle(theme.textSecondary)
            .padding(.leading, theme.scaled(42 + indent)).padding(.vertical, 4)
    }

    private func sectionHeader(_ title: String, count: Int, note: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).font(theme.font(11, .semibold)).foregroundStyle(theme.textSecondary)
            Text("\(count)").font(theme.font(10).monospacedDigit()).foregroundStyle(theme.textSecondary)
            if let note {
                Text(note)
                    .font(theme.font(9)).foregroundStyle(theme.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
    }

    private func ratio(_ value: Int64, _ max: Int64) -> Double {
        max > 0 ? min(1, Double(value) / Double(max)) : 0
    }

    // MARK: Alerts

    /// "Unused" is the promise the button makes, so each dialog says what the
    /// word means for that kind before anything is deleted. The images case
    /// carries the one genuine surprise: nothing-references-it includes tagged
    /// images the user pulled on purpose, which the list shows as `unused` too.
    /// Containers and volumes are named: there are few of them, and a volume's
    /// name is all that says what it holds.
    private func pruneAlert(_ kind: PruneKind) -> Alert {
        let (title, row, names, detail, action): (String, CDFRow?, [String], String, () -> Void) = {
            switch kind {
            case .images:
                return ("Remove every unused image?", controller.imagesRow, [],
                        "Unused means no container references it — including tagged images you "
                        + "pulled deliberately. Anything a container uses, running or stopped, is "
                        + "left alone. Re-pulling needs network access.",
                        controller.pruneImages)
            case .containers:
                return ("Remove every stopped container?", controller.containersRow,
                        controller.stoppedContainers.map(\.name),
                        "Running containers are left alone. A stopped container's writable layer "
                        + "goes with it — named volumes do not.",
                        controller.pruneContainers)
            case .volumes:
                return ("Remove every unused volume?", controller.volumesRow,
                        controller.unusedVolumes.map(\.name),
                        "Unused means no container references it. Volume contents are data, not a "
                        + "cache: nothing regenerates them.",
                        controller.pruneVolumes)
            }
        }()
        return Alert(
            title: Text(title),
            message: Text(pruneScope(row, names: names) + detail + "\n\nThis can't be undone."),
            primaryButton: .destructive(Text("Remove unused"), action: action),
            secondaryButton: .cancel()
        )
    }

    /// How much a prune is about to take, as the engine last counted it, and from
    /// what.
    private func pruneScope(_ row: CDFRow?, names: [String]) -> String {
        let unused = row.map { max(0, $0.total - $0.active) } ?? 0
        let listed = ContainerController.listed(names, total: unused)
        guard let row, unused > 0 else { return listed.isEmpty ? "" : listed + "\n\n" }
        return "\(unused) of \(row.total), \(Format.bytes(row.reclaimable)) reclaimable"
            + (listed.isEmpty ? "." : ":\n" + listed) + "\n\n"
    }

    private func removeAlert(_ image: CImage) -> Alert {
        // `rmi` is deliberately not forced: on an in-use image the engine
        // refuses instead of tearing down the containers that use it.
        let shared = image.sharesMostOfItsBytes
            ? image.uniqueSize.map { " Other images hold most of its layers: this frees \(Format.bytes($0))." } ?? "" : ""
        let message = image.inUse
            ? "“\(image.name)” is used by at least one container, so \(controller.engineName) will refuse to delete it. Remove those containers first."
            : "“\(image.name)” (\(Format.bytes(image.size))) will be deleted.\(shared)"
        return Alert(
            title: Text("Remove image?"),
            message: Text(message),
            primaryButton: .destructive(Text("Remove")) { controller.removeImage(image) },
            secondaryButton: .cancel()
        )
    }
}

/// Kept free at the end of the image and group rows, so the sizes line up beside
/// the button that removes an image.
private let trailingButtonWidth: CGFloat = 22

/// One identity — a tag and every image that still answers, or used to answer,
/// to it. The line the user actually wants: which tag is holding the space, and
/// how much of it is old builds.
private struct ImageGroupRow: View {
    let group: CImageGroup
    let fraction: Double
    let isExpanded: Bool
    let onToggle: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onToggle) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
            .accessibilityValue(isExpanded ? "expanded" : "collapsed")
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .foregroundStyle(theme.textSecondary).font(theme.font(9, .bold))
                .frame(width: theme.scaled(12))

            Image(systemName: "square.stack.3d.up.fill")
                .foregroundStyle(theme.accent).font(theme.font(11)).frame(width: theme.scaled(14))

            VStack(alignment: .leading, spacing: 0) {
                Text(group.name)
                    .font(theme.font(12, .medium)).foregroundStyle(theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Text(subtitle)
                    .font(theme.font(9)).foregroundStyle(theme.textSecondary)
            }

            Spacer(minLength: 8)

            if group.unusedCount > 0 {
                Text("\(group.unusedCount) unused")
                    .font(theme.font(9, .bold)).foregroundStyle(theme.warning)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(theme.badgeFill(theme.warning)))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule().fill(theme.color(forHashable: group.name))
                        .frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(width: theme.scaled(70), height: theme.scaled(5))

            Text(Format.bytes(group.size))
                .font(theme.font(11, .medium).monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(66), alignment: .trailing)
        }
        .padding(.leading, 10).padding(.trailing, 10 + theme.scaled(trailingButtonWidth)).padding(.vertical, 5)
        .background(hovering ? theme.rowHover : .clear)
        .contentShape(Rectangle())
    }

    /// Says what the group is made of, leading with the part that is reclaimable
    /// — superseded builds are the reason these groups are large.
    private var subtitle: String {
        var parts = ["\(group.images.count) images"]
        if group.supersededCount > 0 { parts.append("\(group.supersededCount) superseded") }
        // Changes the advice, so it belongs on the collapsed row rather than in
        // a tooltip: deleting these one by one frees nothing.
        if group.layersMostlyShared { parts.append("layers shared — remove as a set") }
        return parts.joined(separator: " · ")
    }
}

private struct ImageRow: View {
    let image: CImage
    let fraction: Double
    var indent: CGFloat = 0
    let isExpanded: Bool
    let canRemove: Bool
    let onToggle: () -> Void
    let onRemove: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    var body: some View {
        Button(action: onToggle) { label }
            .buttonStyle(RowButtonStyle())
            .accessibilityValue(isExpanded ? "expanded" : "collapsed")
            // Beside the row's button rather than inside it: a button nested in
            // another one is never reached.
            .overlay(alignment: .trailing) {
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .font(theme.font(11))
                        .foregroundStyle(theme.textSecondary)
                        .frame(width: theme.scaled(trailingButtonWidth)).frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(!canRemove ? 0.2 : hovering ? 1 : 0.5)
                .disabled(!canRemove)
                .help("Remove this image…")
                .accessibilityLabel("Remove \(image.name)")
                .padding(.trailing, 6)
            }
            .onHover { hovering = $0 }
            .help(image.origin == .superseded
                  ? "This image used to carry \(image.name). A newer build or pull took the tag."
                  : image.name)
            .contextMenu {
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(image.id, forType: .string) } label: {
                    Label("Copy Image ID", systemImage: "doc.on.doc")
                }
                Button(role: .destructive, action: onRemove) { Label("Remove Image…", systemImage: "trash") }
                    .disabled(!canRemove)
            }
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .foregroundStyle(theme.textSecondary).font(theme.font(9, .bold))
                .frame(width: theme.scaled(12))

            Image(systemName: "shippingbox.fill")
                .foregroundStyle(image.inUse ? theme.accent : theme.textSecondary).font(theme.font(11)).frame(width: theme.scaled(14))

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    Text(image.name).font(theme.font(12)).foregroundStyle(theme.textPrimary).lineLimit(1).truncationMode(.middle)
                    // The name of a superseded image is the tag it *lost*, so
                    // the badge is not decoration: without it the row claims a
                    // tag that now points somewhere else.
                    if let badge = image.origin.badge {
                        Text(badge)
                            .font(theme.font(8, .bold))
                            .foregroundStyle(theme.textSecondary)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(theme.textSecondary.opacity(0.14)))
                    }
                }
                Text(caption)
                    .font(theme.font(9).monospaced()).foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !image.inUse {
                Text("unused").font(theme.font(9, .bold)).foregroundStyle(theme.warning)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(theme.badgeFill(theme.warning)))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule().fill(theme.color(forHashable: image.name)).frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(width: theme.scaled(70), height: theme.scaled(5))

            VStack(alignment: .trailing, spacing: 0) {
                Text(Format.bytes(image.size))
                    .font(theme.font(11, .medium).monospacedDigit()).foregroundStyle(theme.textSecondary)
                // Almost all of this image's bytes are layers other images also
                // hold: deleting it alone frees the small figure, not the large
                // one. Shown only when the gap is big enough to mislead.
                if image.sharesMostOfItsBytes, let unique = image.uniqueSize {
                    Text("\(Format.bytes(unique)) alone")
                        .font(theme.font(8).monospacedDigit())
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .frame(width: theme.scaled(76), alignment: .trailing)
        }
        .padding(.leading, theme.scaled(10 + indent)).padding(.trailing, 10 + theme.scaled(trailingButtonWidth))
        .padding(.vertical, 4)
        .background(hovering ? theme.rowHover : .clear)
        .contentShape(Rectangle())
    }

    /// The id, plus the age that tells two otherwise identical rebuilds apart —
    /// the only thing distinguishing forty images of the same tag.
    private var caption: String {
        guard let created = image.created else { return image.shortID }
        return "\(image.shortID) · \(Format.age(created))"
    }
}

private struct LayerRow: View {
    let layer: CLayer
    let fraction: Double
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 6) {
            Text(layer.command.isEmpty ? "—" : layer.command)
                .font(theme.font(10).monospaced())
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1).truncationMode(.tail)

            Spacer(minLength: 8)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule().fill(theme.accent.opacity(0.6)).frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(width: theme.scaled(60), height: theme.scaled(4))

            Text(Format.bytes(layer.size))
                .font(theme.font(10).monospacedDigit()).foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(60), alignment: .trailing)
        }
        .padding(.leading, theme.scaled(42)).padding(.trailing, 10).padding(.vertical, 2)
    }
}

private struct ContainerRow: View {
    let container: CContainer
    @Environment(\.theme) private var theme
    var body: some View {
        HStack(spacing: 8) {
            // Full or hollow, green or grey, and spelled out in the caption.
            Image(systemName: container.running ? "circle.fill" : "circle")
                .font(theme.font(7))
                .foregroundStyle(container.running ? theme.verdictColor(.safe) : theme.textSecondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(container.name).font(theme.font(12)).foregroundStyle(theme.textPrimary).lineLimit(1)
                Text("\(container.running ? "Running" : "Stopped") · \(container.image)").font(theme.font(9)).foregroundStyle(theme.textSecondary).lineLimit(1)
            }
            Spacer()
            if container.size > 0 {
                Text(Format.bytes(container.size)).font(theme.font(11).monospacedDigit()).foregroundStyle(theme.textSecondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }
}

private struct VolumeRow: View {
    let volume: CVolume
    @Environment(\.theme) private var theme
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.fill").font(theme.font(10)).foregroundStyle(theme.textSecondary).frame(width: theme.scaled(14))
            Text(volume.name).font(theme.font(12)).foregroundStyle(theme.textPrimary).lineLimit(1).truncationMode(.middle)
            Spacer()
            // What "Reclaim unused" takes, told apart before it is asked for.
            if !volume.inUse {
                Text("unused").font(theme.font(9, .bold)).foregroundStyle(theme.warning)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(theme.badgeFill(theme.warning)))
            }
            if volume.size > 0 {
                Text(Format.bytes(volume.size)).font(theme.font(11).monospacedDigit()).foregroundStyle(theme.textSecondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }
}
