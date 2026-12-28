import SwiftUI

/// Toolbar affordance (whole-volume scans only): a small button that pops over a
/// breakdown reconciling the scan against the OS's "used" figure — the honest
/// answer to "why doesn't this match Finder?" (J9).
struct ReconciliationButton: View {
    let controller: ScanController
    @Environment(\.theme) private var theme
    @State private var showing = false
    @State private var recon: Reconciliation?
    /// The scan `recon` was worked out for: figures of another one are not shown
    /// while the new ones are on their way.
    @State private var measured: Subject?
    @State private var loading = false

    private struct Subject: Equatable {
        let volume: URL
        let scanned: Int64
        let skipped: Int64
    }

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "questionmark.circle")
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.textSecondary)
        .help("Why doesn't this match Finder?")
        .accessibilityLabel("Storage reconciliation")
        .accessibilityHint("Explains the gap with the volume's used space")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ReconciliationPanel(recon: recon, loading: loading)
                .environment(\.theme, theme)
                .task(id: showing) { if showing { await load() } }
        }
    }

    private func load() async {
        guard let volume = controller.lastVolumes.first else { return }
        let subject = Subject(volume: volume.url, scanned: controller.totalPhysical, skipped: controller.errorCount)
        if measured != subject { recon = nil }
        loading = true
        let result = await Reconciliation.compute(
            volumeURL: subject.volume, scannedPhysical: subject.scanned, skippedPaths: subject.skipped)
        // Closed meanwhile, and perhaps opened again: this answer is a partial one.
        guard !Task.isCancelled else { return }
        recon = result
        measured = subject
        loading = false
    }
}

private struct ReconciliationPanel: View {
    let recon: Reconciliation?
    let loading: Bool
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Storage reconciliation")
                .font(theme.font(13, .semibold))
                .foregroundStyle(theme.textPrimary)

            if let r = recon {
                Text("The volume reports **\(Format.bytes(r.volumeUsed))** used. Here's where it goes:")
                    .font(theme.font(11))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 6) {
                    row("Scanned", r.scanned, of: r.volumeUsed, color: theme.accent)
                    // A part of the line above, not one more: the scan reads the
                    // Trash like any other folder.
                    row("  of which Trash", r.trash, of: r.volumeUsed, color: theme.color(forHashable: ".trash"))
                    row(r.snapshotCount > 0 ? "Purgeable (\(r.snapshotCount) snapshot\(r.snapshotCount == 1 ? "" : "s"))" : "Purgeable",
                        r.purgeable, of: r.volumeUsed, color: theme.color(forHashable: ".purge"))
                    row("Unaccounted", r.unaccounted, of: r.volumeUsed, color: theme.textSecondary)
                }

                if r.scanExceedsUsed {
                    note("The scan is larger than the reported used space — this is attribution mode counting hardlinks and APFS clones more than once. Switch to Exact to dedup hardlinks.")
                }
                if r.skippedPaths > 0 {
                    note("\(Format.count(r.skippedPaths)) path\(r.skippedPaths == 1 ? "" : "s") couldn't be read (permissions) and aren't included in the scan.")
                }
            } else if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Measuring Trash and snapshots…").font(theme.font(11)).foregroundStyle(theme.textSecondary)
                }
            } else {
                Text("The volume does not say how much of it is used, or did not answer in time.")
                    .font(theme.font(11)).foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: theme.scaled(320))
    }

    private func row(_ label: String, _ value: Int64, of total: Int64, color: Color) -> some View {
        let fraction = total > 0 ? min(1, Double(value) / Double(total)) : 0
        return HStack(spacing: 8) {
            Text(label)
                .font(theme.font(11))
                .foregroundStyle(theme.textPrimary)
                .frame(width: theme.scaled(130), alignment: .leading)
                .lineLimit(1)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule().fill(color).frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(height: theme.scaled(5))
            Text(Format.bytes(value))
                .font(theme.font(10, .medium).monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(62), alignment: .trailing)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(theme.font(10))
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }
}
