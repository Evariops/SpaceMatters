import SwiftUI

/// File-type breakdown: which extensions consume the most space.
struct TypeBreakdownView: View {
    @Bindable var controller: ScanController
    @Environment(\.theme) private var theme

    var body: some View {
        let rows = controller.extRows
        let maxSize = rows.first?.physical ?? 1

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("File types")
                    .font(theme.font(11, .semibold))
                    .foregroundStyle(theme.textSecondary)
                if controller.selectedExt != nil {
                    Button { controller.toggleExt(controller.selectedExt!) } label: {
                        Text("clear filter").font(theme.font(10, .medium)).foregroundStyle(theme.accent)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text(rows.count < ScanController.typeRowLimit ? "\(rows.count)" : "\(ScanController.typeRowLimit) largest")
                    .font(theme.font(10).monospacedDigit())
                    .foregroundStyle(theme.textSecondary)
                    .help(rows.count < ScanController.typeRowLimit ? ""
                          : "Only the \(ScanController.typeRowLimit) types that take the most space are listed.")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider().overlay(theme.separator)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        TypeRow(row: row, maxSize: max(maxSize, 1),
                                isSelected: controller.selectedExt == row.key) {
                            controller.toggleExt(row.key)
                        }
                    }
                }
            }
        }
        .background(theme.panelBackground)
    }
}

private struct TypeRow: View {
    let row: ExtRow
    let maxSize: Int64
    let isSelected: Bool
    let onTap: () -> Void
    @Environment(\.theme) private var theme
    @State private var hovering = false

    private var fraction: Double {
        maxSize > 0 ? min(1, Double(row.physical) / Double(maxSize)) : 0
    }

    var body: some View {
        Button(action: onTap) { label }
            .buttonStyle(RowButtonStyle())
            .onHover { hovering = $0 }
            .accessibilityLabel("\(row.name), \(Format.bytes(row.physical)), \(Format.count(row.count)) files")
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            .accessibilityHint("Filter the treemap by this file type")
    }

    private var label: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2)
                .fill(theme.color(forHashable: row.name))
                .frame(width: theme.scaled(10), height: theme.scaled(10))

            Text(row.name)
                .font(theme.font(12))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .frame(width: theme.scaled(110), alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.barTrack)
                    Capsule()
                        .fill(theme.color(forHashable: row.name))
                        .frame(width: max(0, geo.size.width * fraction))
                }
            }
            .frame(height: theme.scaled(5))

            Text(Format.bytes(row.physical))
                .font(theme.font(11, .medium).monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(66), alignment: .trailing)
                // Disk-image types (.raw, .ext4…) can declare far more than they
                // occupy — the tooltip carries the apparent size and the why.
                .help(row.divergence?.summary ?? "")

            Text(Format.count(row.count))
                .font(theme.font(10).monospacedDigit())
                .foregroundStyle(theme.textSecondary)
                .frame(width: theme.scaled(56), alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(isSelected ? theme.rowSelected : (hovering ? theme.rowHover : .clear))
        .contentShape(Rectangle())
    }
}
