import SwiftUI

// What the cleanup, container and Kubernetes screens share: waiting for a tool's
// first answer, an answer that never came, and what is worth knowing beside the
// answers that did.

/// Nothing to show yet: what is being asked, and a way out.
struct WaitingPane: View {
    let title: String
    /// The question under way. Its line is always there, so nothing moves.
    let step: String?
    let stop: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(verbatim: title)
                .font(theme.font(13, .medium)).foregroundStyle(theme.textPrimary)
            Text(verbatim: step ?? " ")
                .font(theme.font(11)).foregroundStyle(theme.textSecondary)
            Button("Stop", action: stop)
                .controlSize(theme.controlSize)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.windowBackground)
    }
}

/// Nothing to show, and why: an empty list would say there is nothing.
struct FailurePane: View {
    let title: String
    /// The tool's own words, selectable: they are what one looks up.
    let message: String
    let retry: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(theme.font(28)).foregroundStyle(theme.warning)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(theme.font(13, .medium)).foregroundStyle(theme.textPrimary)
            Text(verbatim: message)
                .font(theme.font(11)).foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: theme.scaled(520))
            Button("Try Again", action: retry)
                .controlSize(theme.controlSize)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.windowBackground)
    }
}

/// In a toolbar, while a refresh works behind what is on screen.
struct RefreshStatus: View {
    let step: String?
    let stop: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(verbatim: step ?? "Refreshing…")
                .font(theme.font(11).monospacedDigit()).foregroundStyle(theme.textSecondary)
                .lineLimit(1)
            Button("Stop", action: stop)
                .controlSize(.small)
                .help("Stop asking and keep what is on screen")
        }
    }
}

/// What a tool would not say while it answered the rest. For the bottom of a
/// screen: it goes when the tool is asked again, and nothing above it may move.
struct ProblemLines: View {
    let problems: [String]
    @Environment(\.theme) private var theme

    var body: some View {
        if !problems.isEmpty {
            VStack(spacing: 0) {
                Divider().overlay(theme.separator)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(problems, id: \.self) { problem in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(theme.warning)
                                .accessibilityHidden(true)
                            Text(verbatim: problem)
                                .foregroundStyle(theme.textPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(theme.font(11))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(theme.badgeFill(theme.warning))
            }
        }
    }
}
