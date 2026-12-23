import SwiftUI

/// The assistant affordance: one small icon in the analysis toolbar, next to the
/// reconciliation "?" and the theme toggle — SPEC-14 phase 4.
///
/// Deliberately *not* a modal. Handing a scan to an assistant is an option, not
/// a step in using the app, so it lives where the other optional explanations
/// live and stays out of the way until asked for.
///
/// Named, not just drawn. A lone glyph cannot answer "what does this do", and
/// the bar already speaks in words ("Home", "Rescan") — so this does too.
///
/// The word is *Claude*, but the mark is not: naming the tool an app integrates
/// with is ordinary, shipping someone else's logo in an unaffiliated app implies
/// an endorsement that does not exist.
struct AssistantButton: View {
    let app: AppModel
    @Environment(\.theme) private var theme
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label("Ask Claude", systemImage: "sparkles")
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.textPrimary)
        .help("Hand this scan to an assistant: copy a briefing for any of them, "
              + "or let a Claude Code session read it directly and mark folders on the map.")
        .accessibilityLabel("Ask Claude about this scan")
        .accessibilityHint("Copy a briefing, or connect Claude Code to this scan")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            AssistantPanel(app: app)
                .environment(\.theme, theme)
        }
    }
}

private struct AssistantPanel: View {
    let app: AppModel
    @Environment(\.theme) private var theme

    @State private var status: Status = .checking
    @State private var plan: ClaudeIntegration.Plan?
    @State private var busy = false
    @State private var message: String?
    @State private var copied = false

    /// Names the server so the session reaches for it instead of shelling out to
    /// `du`, and asks for the map marks so the conclusions land somewhere the
    /// user can see. Phrased to match the shipped skill's own trigger wording.
    private static let starterPrompt =
        "What's taking up space on my disk? Use the spacematters MCP server, "
        + "and mark what you find on the map as you go."

    private enum Status {
        case checking
        /// Skill installed and the server registered. `skillOutdated` still
        /// matters here: the wiring is right, the guidance behind it is not.
        case ready(skillOutdated: Bool)
        case notSetUp(cliFound: Bool)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask about this scan")
                .font(theme.font(13, .semibold))
                .foregroundStyle(theme.textPrimary)

            briefingRow
            Divider().overlay(theme.separator)
            integrationRow

            if let message {
                Text(message)
                    .font(theme.font(11))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // Not the toolbar's size, which the popover inherits: see `Theme.controlSize`.
        .controlSize(.regular)
        .padding(14)
        .frame(width: theme.scaled(380))
        // The toolbar wraps its whole row in `.lineLimit(1)` to stay one line
        // high (#12); a popover is a child of that view, so it inherits the
        // clamp and every explanation here truncates to "…". Undo it locally.
        .lineLimit(nil)
        .multilineTextAlignment(.leading)
        .background(theme.panelBackground)
        .task { await refresh() }
    }

    // MARK: Clipboard — works with any assistant, needs no setup at all

    private var briefingRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                app.copyBriefing()
                copied = true
            } label: {
                Label(copied ? "Briefing copied" : "Copy briefing", systemImage: "doc.on.clipboard")
                    .font(theme.font(13))
            }
            .disabled(!app.canCopyBriefing)
            Text("A few thousand tokens describing what you're looking at. Paste it into any assistant. (⌘⇧C)")
                .font(theme.font(11))
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Claude Code

    @ViewBuilder
    private var integrationRow: some View {
        switch status {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking Claude Code…")
                    .font(theme.font(11))
                    .foregroundStyle(theme.textSecondary)
            }

        case .ready(let skillOutdated):
            VStack(alignment: .leading, spacing: 6) {
                Label("Claude Code is connected", systemImage: "checkmark.circle.fill")
                    .font(theme.font(12, .medium))
                    .foregroundStyle(theme.textPrimary)

                // Connected but reading an older copy of the guidance. Worth
                // interrupting for: the skill is where the app's judgement about
                // what is safe to delete lives, so a stale one does not degrade
                // the answers, it makes them confidently wrong about the exact
                // things a newer version was written to correct.
                if skillOutdated {
                    Text(plan?.skillIsForeign == true
                         ? "Another skill is installed under the name “space”, so sessions are not "
                         + "reading SpaceMatters' guidance."
                         : "The installed skill differs from the one in this version of SpaceMatters — "
                         + "a session will be reading guidance this build has already corrected.")
                        .font(theme.font(11))
                        .foregroundStyle(theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    if let plan { writtenPaths(plan, registers: false) }
                    HStack(spacing: 8) {
                        Button {
                            Task { await install() }
                        } label: {
                            Text(plan?.skillIsForeign == true ? "Replace skill" : "Update skill")
                                .font(theme.font(13))
                        }
                        .disabled(busy || plan == nil)
                        if busy { ProgressView().controlSize(.small) }
                    }
                }

                // "It's connected" is a status, not an action. The three steps
                // and a ready-made prompt are what actually gets someone from
                // here to an answer.
                // Without `fixedSize` the stack compresses this multi-line Text
                // to one line and ellipsises the other two steps away.
                // A session builds its tool list at startup, so one that was
                // already open when the server was registered will not see it
                // and will say so in confusing ways ("no spacematters tools").
                // Saying this here is the difference between the feature working
                // and the feature looking broken.
                // One literal, not a `+` concatenation: SwiftUI only parses
                // markdown out of a string *literal*, so a built-up String would
                // render the asterisks and backticks verbatim.
                Text("1. Open a **new** terminal session — run `claude`\n2. Paste the prompt below\n\nAlready in a session? It won't see the server yet: run `/mcp` there and reconnect **spacematters**.")
                    .font(theme.font(11))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(Self.starterPrompt)
                    .font(theme.font(11, design: .monospaced))
                    .foregroundStyle(theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 5).fill(theme.separator.opacity(0.35)))

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.starterPrompt, forType: .string)
                    message = "Prompt copied. Keep this window open — the session will read "
                        + "this scan and can mark folders on the map."
                } label: {
                    Label("Copy prompt", systemImage: "text.badge.checkmark")
                        .font(theme.font(13))
                }
            }

        case .notSetUp(let cliFound):
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect Claude Code")
                    .font(theme.font(12, .medium))
                    .foregroundStyle(theme.textPrimary)
                Text("Lets a session query this scan through a read-only server that has no way "
                     + "to delete anything, and installs a skill teaching it how to read one.")
                    .font(theme.font(11))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let plan { writtenPaths(plan, registers: cliFound) }

                HStack(spacing: 8) {
                    Button {
                        Task { await install() }
                    } label: {
                        Text(cliFound ? "Set up" : "Install skill").font(theme.font(13))
                    }
                    .disabled(busy || plan == nil)
                    Button {
                        guard let plan else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(plan.registerCommand, forType: .string)
                        message = "Command copied — run it in a terminal, then start a new session."
                    } label: {
                        Text("Copy command").font(theme.font(13))
                    }
                    .disabled(plan == nil)
                    if busy { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    /// Exactly what the button does, before it does it.
    private func writtenPaths(_ plan: ClaudeIntegration.Plan, registers: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if plan.writesSkill {
                Text("\(plan.skillAlreadyInstalled ? "replaces" : "writes")  \(plan.skillDestination.path)")
                if plan.skillAlreadyInstalled { Text("the copy it replaces goes to the Trash") }
            }
            if registers { Text("runs  \(plan.registerCommand)") }
        }
        .font(theme.font(10, design: .monospaced))
        .foregroundStyle(theme.textSecondary)
        .lineLimit(3)
        .truncationMode(.middle)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Status

    private func refresh() async {
        let plan = ClaudeIntegration.plan()
        self.plan = plan
        // Off the main actor: ~/.claude.json carries session history and can run
        // to megabytes, and this happens every time the popover opens.
        let registered = await Task.detached(priority: .userInitiated) {
            ClaudeIntegration.isRegistered()
        }.value
        status = (registered && plan.skillAlreadyInstalled)
            ? .ready(skillOutdated: plan.skillOutdated)
            : .notSetUp(cliFound: plan.cliPath != nil)
    }

    private func install() async {
        guard let plan else { return }
        busy = true
        defer { busy = false }
        // Off the main actor: this waits for the `claude` CLI.
        let outcome = await Task.detached(priority: .userInitiated) { ClaudeIntegration.apply(plan) }.value
        switch outcome {
        case .done(.added):
            message = "Registered. A session that is already open won't see it — start a new one, "
                + "or run /mcp there and reconnect."
        case .done(.alreadyThere):
            message = "Skill up to date. A session that is already open keeps the copy it started "
                + "with — start a new one."
        case .done(.leftToUser):
            message = "Skill installed. Copy the command above and run it to register the server."
        case .failed(let text):
            message = text
        }
        await refresh()
    }
}
