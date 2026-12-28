import Foundation
@testable import SpaceMatters

/// Let the main run loop work for a moment: the scan timer and the FSEvents
/// deliveries arrive through it, and nothing runs it for them in a test process.
///
/// A function of its own because `RunLoop.run` cannot be called from an async
/// context, which is what every waiting loop here is.
@MainActor func pumpMainRunLoop(for seconds: TimeInterval = 0.02) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// Wait until `condition` holds, for at most `timeout` seconds of the *caller's*
/// own time. Returns whether it does.
///
/// The main-actor tests share one thread: between two looks at the condition the
/// others can hold it for seconds. A deadline read off the clock then expires
/// before what it is waiting for has had a single turn — that is what failed the
/// release of v0.5.1 on a busy runner. So turns are counted, not time, and the
/// condition always has the last word.
@discardableResult
@MainActor func waitOnMain(timeout: TimeInterval = 5, until condition: () -> Bool) async -> Bool {
    let turn = 0.02
    var turnsLeft = Int((timeout / turn).rounded(.up))
    while !condition() {
        guard turnsLeft > 0 else { return false }
        turnsLeft -= 1
        let start = Date()
        pumpMainRunLoop(for: turn)
        // With nothing attached to it the run loop returns at once: a turn must
        // last all the same, or the wait would be over before it began.
        let rest = turn - Date().timeIntervalSince(start)
        if rest > 0 { try? await Task.sleep(for: .seconds(rest)) } else { await Task.yield() }
    }
    return true
}

extension FSNode {
    /// Take one folder out, as a deletion does with all of those that went.
    func removeChild(_ child: FSNode) { removeChildren([ObjectIdentifier(child)]) }
}
