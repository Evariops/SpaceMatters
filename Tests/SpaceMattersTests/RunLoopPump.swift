import Foundation

/// Let the main run loop work for a moment: the scan timer and the FSEvents
/// deliveries arrive through it, and nothing runs it for them in a test process.
///
/// A function of its own because `RunLoop.run` cannot be called from an async
/// context, which is what every waiting loop here is.
@MainActor func pumpMainRunLoop(for seconds: TimeInterval = 0.02) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}
