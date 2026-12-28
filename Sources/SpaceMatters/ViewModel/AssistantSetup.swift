import Foundation
import Observation

/// What the assistant panel knows, and what it has under way.
///
/// Held by the app rather than by the panel: a popover is gone at the first click
/// beside it, and connecting Claude Code takes seconds. What it came to, a refusal
/// included, is there the next time the panel opens.
@MainActor
@Observable
final class AssistantSetup {
    enum Status: Equatable {
        case checking
        /// Skill installed and the server registered. `skillOutdated` still
        /// matters here: the wiring is right, the guidance behind it is not.
        case ready(skillOutdated: Bool)
        case notSetUp(cliFound: Bool)
    }

    private(set) var status: Status = .checking
    private(set) var plan: ClaudeIntegration.Plan?
    private(set) var isBusy = false
    var message: String?

    private let look: @Sendable () -> (plan: ClaudeIntegration.Plan, isRegistered: Bool)
    private let apply: @Sendable (ClaudeIntegration.Plan) -> ClaudeIntegration.Outcome

    /// Both are injectable for tests, which must not touch the user's own set-up.
    init(look: @escaping @Sendable () -> (plan: ClaudeIntegration.Plan, isRegistered: Bool) = {
             (ClaudeIntegration.plan(), ClaudeIntegration.isRegistered())
         },
         apply: @escaping @Sendable (ClaudeIntegration.Plan) -> ClaudeIntegration.Outcome = {
             ClaudeIntegration.apply($0)
         }) {
        self.look = look
        self.apply = apply
    }

    /// Looking reads files that belong to other programs, and `~/.claude.json` can run
    /// to megabytes of session history.
    func check() async {
        let (plan, isRegistered) = await OwnThread.run("assistant", look)
        self.plan = plan
        status = isRegistered && plan.skillAlreadyInstalled
            ? .ready(skillOutdated: plan.skillOutdated)
            : .notSetUp(cliFound: plan.cliPath != nil)
    }

    func install() async {
        guard let plan, !isBusy else { return }
        isBusy = true
        message = nil
        // It waits for the `claude` CLI.
        let apply = self.apply
        let outcome = await OwnThread.run("assistant") { apply(plan) }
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
        await check()
        isBusy = false
    }

    /// The panel closed on what it was showing. Nothing has been read yet while
    /// the set-up is still running.
    func panelClosed() {
        if !isBusy { message = nil }
    }
}
