import Testing
import Foundation
import Synchronization
@testable import SpaceMatters

/// What a confirmed clean owes the person who confirmed it, wherever they are by
/// the time it ends: how far along it is, a way to stop it, and what became of
/// each thing they ticked.
@MainActor
@Suite struct CleanupBatchTests {

    /// A home with one folder per name, each holding one file.
    private static func home(_ caches: String...) throws -> (root: URL, items: [Cleanable]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sm-batch-\(UUID().uuidString)")
        let items = try caches.map { name in
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 40_000).write(to: folder.appendingPathComponent("a.bin"))
            return Cleanable(id: name, name: name.capitalized, category: "Test", icon: "x", note: "n", paths: [folder.path])
        }
        return (root, items)
    }
    private static func holds(_ item: Cleanable) -> Bool {
        FileManager.default.fileExists(atPath: item.paths[0] + "/a.bin")
    }
    private nonisolated static let tool = NativeCleaner(binary: "/usr/bin/true", arguments: [], environment: [:],
                                            timeout: 5, label: "tool")

    /// The Trash is measured at once, a search over the home takes seconds: the
    /// first need not wait for the second.
    @Test func whatIsMeasuredCanBeCleanedDuringASearch() async throws {
        let (root, items) = try Self.home("trash")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let late = Cleanable(id: "late", name: "Late", category: "Test", icon: "x", note: "n", paths: [])
        let c = CleanupController(
            catalog: items, allowedRoot: root.path,
            discovery: { _ in
                [CleanupDiscovery.Pass(placeholders: [late], run: { gate.wait(); return [] })]
            },
            journal: { _ in })
        c.load()
        #expect(await waitOnMain(timeout: 60) { c.rows.first?.size.isSelectable == true })
        #expect(!c.canClean)
        #expect(c.cleanWaitsFor == nil) // nothing ticked, so nothing is waited for
        c.toggle("trash")
        #expect(c.state == .sizing)
        #expect(c.canClean)

        await c.cleanSelected()
        #expect(!Self.holds(items[0]))
        #expect(c.outcome?.targets.map(\.name) == ["Trash"])
        #expect((c.outcome?.freed ?? 0) >= 40_000)
        #expect(c.outcome?.isComplete == true)
        #expect(c.state == .sizing) // the search is still out

        gate.signal()
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
    }

    /// A selection carried over a refresh is measured again before it is acted on:
    /// the confirmation states a size.
    @Test func aCarriedSelectionWaitsForItsSize() async throws {
        let (root, items) = try Self.home("one")
        defer { try? FileManager.default.removeItem(at: root) }
        let c = CleanupController(catalog: items, allowedRoot: root.path, patience: 60, journal: { _ in })
        c.load()
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
        c.toggle("one")
        c.refresh()
        #expect(c.selectedRows.map(\.id) == ["one"])
        #expect(!c.canClean)
        #expect(c.cleanWaitsFor == "Still measuring One")
        await c.cleanSelected()
        #expect(Self.holds(items[0]))
        #expect(await waitOnMain(timeout: 60) { c.canClean })
    }

    /// Leaving in the middle of a batch and coming back: it is still announced,
    /// and what went wrong meanwhile is told — once.
    @Test func aBatchAndItsOutcomeOutliveTheScreen() async throws {
        let (root, items) = try Self.home("one", "two")
        defer { try? FileManager.default.removeItem(at: root) }
        let (hold, release) = AsyncStream<Void>.makeStream()
        let c = CleanupController(
            catalog: items, allowedRoot: root.path,
            nativeLookup: { id, _ in id == "one" ? Self.tool : nil },
            nativeRunner: { _ in
                for await _ in hold {}
                return ProcessResult(stdout: Data(), stderr: Data("store is busy".utf8), exitCode: 1, timedOut: false)
            },
            journal: { _ in })
        c.load()
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
        c.toggleAll()
        let batch = Task { await c.cleanSelected() }
        #expect(await waitOnMain(timeout: 60) { c.progress?.rank == 1 })
        #expect(c.progress == CleanupController.Progress(name: "One", rank: 1, count: 2))

        c.stop()
        #expect(c.progress != nil)
        c.load()
        #expect(c.state == .cleaning)
        c.toggle("two") // the selection does not move under a batch
        #expect(c.selectedRows.count == 2)

        release.finish()
        await batch.value
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
        #expect(c.progress == nil)
        let outcome = try #require(c.outcome)
        #expect(outcome.targets.map(\.id) == ["one", "two"])
        #expect(outcome.targets[0].problems == ["tool: store is busy"])
        #expect(outcome.targets[0].freed == 0)
        #expect(outcome.targets[1].problems.isEmpty)
        #expect(outcome.freed >= 40_000)
        #expect(!outcome.isComplete)
        #expect(Self.holds(items[0]) && !Self.holds(items[1]))

        c.stop() // seen, and left again
        #expect(c.outcome == nil)
    }

    /// Stop ends the vendor's cleaner, and nothing after it is touched. What was
    /// not reached stays ticked.
    @Test func stoppingLeavesTheRestAlone() async throws {
        let (root, items) = try Self.home("one", "two", "three")
        defer { try? FileManager.default.removeItem(at: root) }
        var written: [CleanupJournal.Entry] = []
        let c = CleanupController(
            catalog: items, allowedRoot: root.path,
            nativeLookup: { id, _ in id == "two" ? Self.tool : nil },
            nativeRunner: { _ in await ProcessRunner.run("/bin/sh", ["-c", "sleep 60"], timeout: 120) },
            journal: { written.append($0) })
        c.load()
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
        c.toggleAll()
        let batch = Task { await c.cleanSelected() }
        #expect(await waitOnMain(timeout: 60) { c.progress?.rank == 2 && written.count == 3 })
        c.stopCleaning()
        #expect(c.progress?.isStopping == true)
        await batch.value

        #expect(!Self.holds(items[0]) && Self.holds(items[1]) && Self.holds(items[2]))
        let outcome = try #require(c.outcome)
        #expect(outcome.targets.map(\.id) == ["one", "two"])
        #expect(outcome.targets[1].problems == ["tool: stopped by the user"])
        #expect(outcome.notReached == ["Three"])
        #expect(!outcome.isComplete)
        #expect(c.lastNativeIssues.isEmpty) // asked for, not gone wrong
        #expect(c.selectedRows.map(\.id) == ["three"])
        #expect(written.map(\.targetID) == ["one", "one", "two", "two"])
        #expect(c.state == .ready)
    }

    /// A cache is emptied item by item, each whole or not at all.
    @Test func aRemovalStopsBetweenTwoItems() throws {
        let (root, items) = try Self.home("cache")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["d1", "d2", "d3"] {
            let folder = items[0].paths[0] + "/" + name
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data(count: 10).write(to: URL(fileURLWithPath: folder + "/x"))
        }
        let stop = StopFlag()
        // Asked for the first folder it comes to: that one still goes.
        let result = CleanupEngine.clean(items[0], allowedRoot: root.path, volume: { path, st in
            if path.contains("/d") { stop.raise() }
            return st.st_dev
        }, stop: stop)
        let left = try FileManager.default.contentsOfDirectory(atPath: items[0].paths[0]).filter { $0.hasPrefix("d") }
        #expect(left.count == 2)
        #expect(result.failed == 0 && result.refused == 0)
        for name in left {
            #expect(FileManager.default.fileExists(atPath: items[0].paths[0] + "/\(name)/x"))
        }
    }

    /// "In use or locked" is not an answer: each reason is named, with how many
    /// items it kept and where to find one.
    @Test func whatStaysIsNamedWithItsReason() async throws {
        let (root, items) = try Self.home("cache")
        let locked = items[0].paths[0] + "/locked"
        try FileManager.default.createDirectory(atPath: locked, withIntermediateDirectories: true)
        try Data(count: 10).write(to: URL(fileURLWithPath: locked + "/x"))
        #expect(chmod(locked, 0o555) == 0)
        defer {
            chmod(locked, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        let c = CleanupController(catalog: items, allowedRoot: root.path, journal: { _ in })
        c.load()
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
        c.toggle("cache")
        await c.cleanSelected()
        #expect(c.outcome?.targets.first?.problems == ["\(locked): permission denied"])

        var kept = CleanupController.KeptPaths()
        for path in ["/a", "/b", "/c"] { kept.add(path, "in use") }
        kept.add(NSHomeDirectory() + "/d", "permission denied")
        #expect(kept.lines == ["3 items: in use — /a…", "~/d: permission denied"])
    }

    /// A path of the catalog can lead to a disk that has to spin up. The window
    /// does not wait for it, and the list says it is still looking.
    @Test func aDiskThatIsSlowToAnswerDoesNotHoldTheWindow() async throws {
        let (root, items) = try Self.home("one")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let c = CleanupController(
            catalog: items, allowedRoot: root.path,
            blockedReason: { _, _ in gate.wait(); gate.signal(); return nil },
            patience: 0.01, journal: { _ in })
        c.load() // returns while the disk is still silent
        #expect(c.rows.isEmpty)
        #expect(c.state == .sizing)
        gate.signal()
        #expect(await waitOnMain(timeout: 60) { c.state == .ready })
        #expect(c.rows.map(\.id) == ["one"])
    }

    /// Leaving, or refreshing, calls off the searches nobody waits for any more.
    @Test func leavingCallsOffTheSearches() async throws {
        let (root, items) = try Self.home("one")
        defer { try? FileManager.default.removeItem(at: root) }
        let flags = Mutex<[StopFlag]>([])
        let c = CleanupController(
            catalog: items, allowedRoot: root.path,
            discovery: { _ in
                let stop = StopFlag()
                flags.withLock { $0.append(stop) }
                let ended = DispatchSemaphore(value: 0)
                stop.whenRaised { ended.signal() }
                return [CleanupDiscovery.Pass(placeholders: [], stop: stop, run: { ended.wait(); return [] })]
            },
            patience: 60, journal: { _ in })
        c.load()
        c.refresh()
        #expect(flags.withLock { $0.map(\.isRaised) } == [true, false])
        c.stop()
        #expect(flags.withLock { $0.map(\.isRaised) } == [true, true])
    }
}
