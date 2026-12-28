import Testing
import Foundation
import Synchronization
@testable import SpaceMatters

@MainActor
@Suite struct AssistantSetupTests {

    private nonisolated static func plan() -> ClaudeIntegration.Plan {
        ClaudeIntegration.Plan(cliPath: "/usr/bin/claude", skillDestination: URL(fileURLWithPath: "/skills/space"),
                               skillAlreadyInstalled: true, skillOutdated: false, executablePath: "/app")
    }

    /// The popover closes at the first click beside it, and connecting takes
    /// seconds: what it came to waits for the panel to open again.
    @Test func aRefusalOutlivesThePanel() async {
        let answer = DispatchSemaphore(value: 0)
        let asked = Mutex(0)
        let setup = AssistantSetup(look: { (Self.plan(), false) }, apply: { _ in
            asked.withLock { $0 += 1 }
            answer.wait()
            return .failed("no such command")
        })
        await setup.check()
        #expect(setup.status == .notSetUp(cliFound: true))
        let run = Task { await setup.install() }
        #expect(await waitOnMain(timeout: 20) { asked.withLock { $0 } == 1 })
        #expect(setup.isBusy)
        await setup.install() // a second click asks nothing
        setup.panelClosed()
        answer.signal()
        await run.value
        #expect(asked.withLock { $0 } == 1)
        #expect(!setup.isBusy)
        #expect(setup.message == "no such command")
        setup.panelClosed() // read this time
        #expect(setup.message == nil)
    }
}
