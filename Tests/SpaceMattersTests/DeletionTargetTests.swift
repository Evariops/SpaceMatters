import Testing
import Foundation
@testable import SpaceMatters

/// From "Delete?" to the disk: what is confirmed is a path, the tree may have
/// been refreshed since, and whatever happens the totals, the outline and the
/// journal must describe what was really done. The journal is always replaced:
/// the real one is the user's.
@MainActor
@Suite struct DeletionTargetTests {

    private final class Log { var entries: [CleanupJournal.Entry] = [] }

    private func scanned(_ root: URL, exact: Bool = false) async -> (ScanController, Log) {
        let c = await LiveRefreshTests.scanned(root, exact: exact)
        let log = Log()
        c.journal = { log.entries.append($0) }
        return (c, log)
    }

    private func child(_ c: ScanController, _ names: String...) throws -> FSNode {
        var node = try #require(c.root)
        for name in names { node = try #require(NavigationTests.child(node, name)) }
        return node
    }

    private func item(_ name: String, _ size: Int64) -> ScanController.FileItem {
        .init(name: name, logical: size, physical: size, compressed: false)
    }

    private func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    private func refusal(_ outcome: ScanController.RemovalOutcome) -> String? {
        if case .refused(let why) = outcome { return why }
        return nil
    }

    // MARK: What can be a target

    @Test func onlyWhatThisScanOwnsIsATarget() async throws {
        let root = try LiveRefreshTests.makeFixture(["d/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        let d = try child(c, "d")

        let target = try #require(c.deletionTarget(directory: d))
        #expect(target.path == root.path + "/d")
        #expect(target.name == "d")
        #expect(target.isDirectory)
        #expect(target.bytes == d.sizeOnDisk)
        let file = try #require(c.deletionTarget(file: item("f.dat", 4096), parent: d))
        #expect(file.path == root.path + "/d/f.dat")
        #expect(!file.isDirectory)
        #expect(file.bytes == 4096)

        #expect(c.deletionTarget(directory: c.root!) == nil)

        // Replaced by a refresh: the row still on screen stands for nothing.
        let inner = try LiveRefreshTests.makeFixture(["p/q/f.dat": 10])
        defer { try? FileManager.default.removeItem(at: inner) }
        let (c2, _) = await scanned(inner)
        let stale = try child(c2, "p", "q")
        #expect(await c2.invalidate(subtree: try child(c2, "p")))
        #expect(c2.deletionTarget(directory: stale) == nil)
        #expect(c2.deletionTarget(file: item("f.dat", 10), parent: stale) == nil)
    }

    /// The disks of a multi-disk scan are its roots, though they have a parent.
    @Test func aDiskOfAMultiDiskScanIsNotATarget() async throws {
        let one = try LiveRefreshTests.makeFixture(["a.dat": 10])
        let two = try LiveRefreshTests.makeFixture(["b.dat": 10])
        defer { for url in [one, two] { try? FileManager.default.removeItem(at: url) } }
        let c = ScanController()
        let root = FSNode(name: "Disks", parent: nil)
        let nodes = [one, two].map { FSNode(name: $0.lastPathComponent, parent: root) }
        nodes.forEach { root.appendChild($0) }
        c.startBackend(
            root: root,
            scanner: DirectoryScanner(root: root, seeds: zip([one, two], nodes).map { .init(path: $0.path, node: $1) }),
            displayPath: "Disks", isHost: true,
            nodePaths: Dictionary(uniqueKeysWithValues: zip(nodes.map(ObjectIdentifier.init), [one.path, two.path])))
        await NavigationTests.waitForScan(c)

        #expect(c.deletionTarget(directory: nodes[0]) == nil)
        #expect(await c.remove(directory: nodes[0], permanently: true) == false)
        #expect(exists(one.path))
    }

    // MARK: Done, and recorded

    @Test(arguments: [ScanController.DeletionOrigin.window, .terminal])
    func removalIsJournalledBeforeAndAfter(origin: ScanController.DeletionOrigin) async throws {
        let root = try LiveRefreshTests.makeFixture(["d/sub/f.dat": 1 << 20, "d/g.dat": 4096, "keep.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, log) = await scanned(root)
        let path = root.path + "/d"
        var onDisk: [Bool] = []
        c.journal = { log.entries.append($0); onDisk.append(FileManager.default.fileExists(atPath: path)) }

        let target = try #require(c.deletionTarget(directory: try child(c, "d")))
        #expect(await c.remove(target, permanently: true, origin: origin) == .removed)

        #expect(!exists(path))
        #expect(onDisk == [true, false])
        #expect(log.entries.map(\.phase) == [.started, .finished])
        #expect(log.entries.allSatisfy {
            $0.targetID == "\(origin.rawValue)-delete" && $0.engine == "unlink"
                && $0.paths == [path] && $0.bytesBefore == target.bytes
        })
        #expect(log.entries.last?.removed == 1)
        #expect(log.entries.last?.failed == 0)
        #expect(log.entries.last?.bytesAfter == 0)
        await LiveRefreshTests.expectTruth(c, root)
    }

    @Test(.enabled(if: getuid() != 0, "root deletes everything"))
    func failureIsReportedAndRecorded() async throws {
        let root = try LiveRefreshTests.makeFixture(["d/f.dat": 1 << 20])
        let folder = root.path + "/d"
        defer {
            _ = chmod(folder, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        let (c, log) = await scanned(root)
        let target = try #require(c.deletionTarget(file: item("f.dat", 1 << 20), parent: try child(c, "d")))
        #expect(chmod(folder, 0o555) == 0)

        guard case .failed(let why) = await c.remove(target, permanently: true) else {
            Issue.record("deleting from a read-only folder can't succeed")
            return
        }
        #expect(!why.isEmpty)
        #expect(exists(target.path))
        #expect(log.entries.map(\.phase) == [.started, .finished])
        #expect(log.entries.last?.failed == 1)
        #expect(log.entries.last?.bytesAfter == target.bytes)
        #expect(log.entries.last?.diagnostic == why)
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// A permanent deletion that stops half-way has already deleted something.
    @Test(.enabled(if: getuid() != 0, "root deletes everything"))
    func partialDeletionLeavesTheTreeTrue() async throws {
        let root = try LiveRefreshTests.makeFixture(["d/free/a.dat": 1 << 20, "d/locked/b.dat": 1 << 20])
        let locked = root.path + "/d/locked"
        defer {
            _ = chmod(locked, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        let (c, log) = await scanned(root)
        let target = try #require(c.deletionTarget(directory: try child(c, "d")))
        #expect(chmod(locked, 0o555) == 0)
        guard case .failed = await c.remove(target, permanently: true) else {
            Issue.record("a folder holding a read-only one can't be deleted")
            return
        }
        #expect(log.entries.last?.bytesAfter == NavigationTests.child(c.root!, "d")?.sizeOnDisk)
        await LiveRefreshTests.expectTruth(c, root)
    }

    // MARK: The tree moved while the dialog was open

    @Test func targetIsFoundAgainAfterARefresh() async throws {
        let root = try LiveRefreshTests.makeFixture(["p/q/f.dat": 1 << 20, "p/g.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        let target = try #require(c.deletionTarget(directory: try child(c, "p", "q")))
        #expect(await c.invalidate(subtree: try child(c, "p"))) // rebuilds every node below `p`

        #expect(await c.remove(target, permanently: true) == .removed)
        #expect(!exists(target.path))
        await LiveRefreshTests.expectTruth(c, root)
    }

    @Test func whatIsGoneOrReplacedIsRefused() async throws {
        let root = try LiveRefreshTests.makeFixture(
            ["gone/f.dat": 10, "file-now/f.dat": 10, "link-now/f.dat": 10, "elsewhere/precious.dat": 4096, "f.dat": 10])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, log) = await scanned(root)
        let fm = FileManager.default
        let gone = try #require(c.deletionTarget(directory: try child(c, "gone")))
        let fileNow = try #require(c.deletionTarget(directory: try child(c, "file-now")))
        let linkNow = try #require(c.deletionTarget(directory: try child(c, "link-now")))
        let folderNow = try #require(c.deletionTarget(file: item("f.dat", 10), parent: c.root!))

        for target in [gone, fileNow, linkNow, folderNow] { try fm.removeItem(atPath: target.path) }
        try Data(count: 10).write(to: URL(fileURLWithPath: fileNow.path))
        try fm.createSymbolicLink(atPath: linkNow.path, withDestinationPath: root.path + "/elsewhere")
        try fm.createDirectory(atPath: folderNow.path, withIntermediateDirectories: false)

        for target in [gone, fileNow, linkNow, folderNow] {
            let why = refusal(await c.remove(target, permanently: true))
            #expect(why?.contains(target.name) == true)
        }
        // The same, once a refresh has brought all this into the tree.
        #expect(await c.restatDirectory(c.root!))
        for target in [gone, fileNow, linkNow, folderNow] {
            #expect(refusal(await c.remove(target, permanently: true)) != nil)
        }
        #expect(exists(fileNow.path) && exists(linkNow.path) && exists(folderNow.path))
        #expect(exists(root.path + "/elsewhere/precious.dat"))
        #expect(log.entries.isEmpty, "nothing was touched: nothing to record")
    }

    /// A row that outlives the node behind it: refused, not a crash, and nothing
    /// is subtracted from a tree the node left.
    @Test func staleNodesAreRefusedByThePrimitives() async throws {
        let root = try LiveRefreshTests.makeFixture(["p/q/r/f.dat": 1 << 20, "p/g.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        let q = try child(c, "p", "q")
        let r = try child(c, "p", "q", "r")
        #expect(await c.invalidate(subtree: try child(c, "p")))

        #expect(q.parent == nil)
        #expect(c.path(for: r) == nil)
        #expect(await c.remove(directory: r, permanently: true) == false)
        #expect(await c.remove(file: item("f.dat", 1 << 20), parent: r, permanently: true) == false)
        #expect(await c.restatDirectory(r) == false)
        #expect(await c.invalidate(subtree: r) == false)
        #expect(await waitOnMain { r.parent == nil }, "each of them is told, a moment later")
        #expect(exists(root.path + "/p/q/r/f.dat"))
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// Same after Home: the whole tree goes, a held node must know it.
    @Test func nodesOfAClosedScanAreDetached() async throws {
        let root = try LiveRefreshTests.makeFixture(["p/q/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        let q = try child(c, "p", "q")
        c.goHome()
        await IncrementalRefreshTests.waitUntil { q.isDetached }
        #expect(q.parent == nil)
        #expect(await c.remove(directory: q, permanently: true) == false)
        #expect(exists(root.path + "/p/q"))
    }

    // MARK: Waiting for its turn

    /// Keeps a re-stat, and the tree with it, busy until the test lets go.
    private final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private let released = DispatchSemaphore(value: 0)
        private var reached = false
        var isHolding: Bool { lock.withLock { reached } }

        /// Blocks the first folder read, lets the next ones through.
        func read(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ size: Int, _ hardlinkAware: Bool,
                  _ body: (BulkEntry) -> Void) -> Int {
            let first = lock.withLock { () -> Bool in defer { reached = true }; return !reached }
            if first { released.wait() }
            return enumerateDirectory(fd: fd, buffer: buffer, bufferSize: size, hardlinkAware: hardlinkAware, body)
        }
        func release() { released.signal() }
    }

    /// Start a refresh of `folder` and return once it holds the tree. What the
    /// test queues on the main actor from then on runs in order.
    private func holdTree(of c: ScanController, refreshing folder: FSNode) async -> (hold: Hold, refresh: Task<Bool, Never>) {
        let hold = Hold()
        c.directoryReader = { hold.read($0, $1, $2, $3, $4) }
        let refresh = Task { await c.restatDirectory(folder) }
        await IncrementalRefreshTests.waitUntil { hold.isHolding }
        #expect(hold.isHolding)
        return (hold, refresh)
    }

    /// Deletions confirmed while a silent refresh is running wait for it.
    @Test func removalsWaitForTheRefreshInProgress() async throws {
        let root = try LiveRefreshTests.makeFixture(
            ["busy/a/f.dat": 4096, "d1/f.dat": 4096, "d2/f.dat": 4096, "d3/f.dat": 1 << 20])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, log) = await scanned(root)
        let targets = try ["d1", "d2", "d3"].compactMap { c.deletionTarget(directory: try child(c, $0)) }
        #expect(targets.count == 3)

        let busy = try child(c, "busy")
        let (hold, refresh) = await holdTree(of: c, refreshing: busy)
        let removals = targets.map { target in Task { await c.remove(target, permanently: true) } }
        await IncrementalRefreshTests.waitUntil { c.deletingRows.count == 3 }
        #expect(c.deletingRows.count == 3, "a row is marked while its deletion waits")
        #expect(targets.allSatisfy { exists($0.path) })
        #expect(log.entries.isEmpty)
        hold.release()
        for removal in removals { #expect(await removal.value == .removed) }
        #expect(await refresh.value)

        #expect(targets.allSatisfy { !exists($0.path) })
        #expect(log.entries.count == 6)
        #expect(c.deletingRows.isEmpty)
        await LiveRefreshTests.expectTruth(c, root)
        // The turn was given back.
        #expect(await c.invalidate(subtree: busy))
    }

    /// The primitives wait too: right after a scan, the catch-up on what changed
    /// meanwhile holds the tree at a moment nobody chose.
    @Test func primitivesWaitForTheRefreshInProgress() async throws {
        let root = try LiveRefreshTests.makeFixture(
            ["busy/a/f.dat": 1 << 20, "d1/f.dat": 4096, "d2/f.dat": 4096, "d2/g.dat": 4096, "d3/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        let (busy, d1, d2, d3) = (try child(c, "busy"), try child(c, "d1"), try child(c, "d2"), try child(c, "d3"))
        func duringARefresh(_ operation: @escaping @MainActor () async -> Bool) async -> Bool {
            let (hold, refresh) = await holdTree(of: c, refreshing: busy)
            let done = Task { await operation() }
            let letGo = Task { hold.release() } // once the operation is waiting
            await letGo.value
            let (refreshed, result) = (await refresh.value, await done.value)
            return refreshed && result
        }
        #expect(await duringARefresh { await c.invalidate(subtree: d3) })
        #expect(await duringARefresh { await c.restatDirectory(d3) })
        #expect(await duringARefresh { await c.remove(directory: d1, permanently: true) })
        #expect(await duringARefresh { await c.remove(file: self.item("f.dat", 4096), parent: d2, permanently: true) })
        #expect(!exists(root.path + "/d1") && !exists(root.path + "/d2/f.dat"))
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// Home while a deletion waits: the tree it was about is gone, so is it.
    @Test func homeWhileWaitingRefuses() async throws {
        let root = try LiveRefreshTests.makeFixture(["busy/a/f.dat": 4096, "d/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, log) = await scanned(root)
        let target = try #require(c.deletionTarget(directory: try child(c, "d")))
        let busy = try child(c, "busy")
        let (hold, refresh) = await holdTree(of: c, refreshing: busy)
        let removal = Task { await c.remove(target, permanently: true) }
        await IncrementalRefreshTests.waitUntil { !c.deletingRows.isEmpty }
        c.goHome()
        hold.release()

        #expect(refusal(await removal.value) != nil)
        _ = await refresh.value
        #expect(exists(target.path))
        #expect(log.entries.isEmpty)
        #expect(c.deletingRows.isEmpty)
    }

    // MARK: What comes off the totals

    /// The file grew after the scan: what the scan had booked comes off, not what
    /// the listing shows.
    @Test func deletingAFileThatChangedSinceTheScan() async throws {
        let root = try LiveRefreshTests.makeFixture(["pad.bin": 3 << 20, "b/log.txt": 4096, "b/other.txt": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        let b = try child(c, "b")
        try Data(count: 1 << 20).write(to: root.appendingPathComponent("b/log.txt"))
        _ = c.filesIn(b)
        await IncrementalRefreshTests.waitUntil { !c.filesIn(b).isEmpty }
        let grown = try #require(c.filesIn(b).first { $0.name == "log.txt" })
        #expect(grown.logical == 1 << 20)

        #expect(await c.remove(file: grown, parent: b, permanently: true))
        #expect(b.sizeApparent == 4096)
        #expect(b.fileCount.load(ordering: .relaxed) == 1)
        #expect(!c.visibleRows().isEmpty)
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// In exact mode one of the two names is booked at nothing. Deleting that one
    /// takes nothing off — and the total is marked, not turned negative.
    @Test func deletingTheUnbookedNameOfAHardlink() async throws {
        let root = try LiveRefreshTests.makeFixture(["A/one.bin": 1 << 20, "A/o.txt": 1, "B/other.txt": 1])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.linkItem(
            at: root.appendingPathComponent("A/one.bin"), to: root.appendingPathComponent("B/two.bin"))
        let (c, _) = await scanned(root, exact: true)
        let (a, b) = (try child(c, "A"), try child(c, "B"))
        let (parent, name) = a.sizeApparent < b.sizeApparent ? (a, "one.bin") : (b, "two.bin")
        c.expanded = [c.root!, a, b]

        #expect(await c.remove(file: item(name, 1 << 20), parent: parent, permanently: true))
        #expect(parent.sizeApparent == 1)
        #expect(parent.sizeOnDisk >= 0)
        #expect(c.exactDrifted)
        #expect(!c.visibleRows().isEmpty)
    }

    /// Whatever the figures say, listing the rows can't run out of either list.
    @Test func outlineSurvivesNegativeAggregates() async throws {
        let root = try LiveRefreshTests.makeFixture(["a/f.dat": 4096, "b/g.dat": 4096, "x.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, _) = await scanned(root)
        for name in ["a", "b"] { try child(c, name).propagate(SizeDelta(logical: -(1 << 30), physical: -(1 << 30))) }
        _ = c.filesIn(c.root!)
        await IncrementalRefreshTests.waitUntil { !c.filesIn(c.root!).isEmpty }
        #expect(c.visibleRows().count == 4) // the root, two folders, one file
    }
}
