import Testing
import Foundation
@testable import SpaceMatters

/// Changes and deletions that come by the thousand. They are applied together,
/// shown a few times a second, and can be stopped; whatever happens the tree says
/// what a fresh scan would.
@MainActor
@Suite struct BatchOperationTests {

    private func scanned(_ files: [String: Int]) async throws -> (ScanController, URL) {
        let root = try LiveRefreshTests.makeFixture(files)
        let c = await LiveRefreshTests.scanned(root)
        c.suspendLiveWatching()
        await waitOnMain { c.dirtyPaths.isEmpty && !c.isRefreshing }
        c.journal = { _ in }
        return (c, root)
    }

    private func child(_ c: ScanController, _ names: String...) throws -> FSNode {
        var node = try #require(c.root)
        for name in names { node = try #require(NavigationTests.child(node, name)) }
        return node
    }

    // MARK: Paths

    /// The batch lookup finds what looking up each path alone does.
    @Test func resolvingABatchIsResolvingEachPath() {
        let root = FSNode(name: "/scan", parent: nil)
        var kids: [FSNode] = []
        for i in 0..<300 {
            let node = FSNode(name: "d\(i)", parent: root)
            let inner = FSNode(name: "Été \(i)", parent: node)
            inner.finishScan(children: [], filesLogical: 0, filesPhysical: 0, fileCount: 0)
            node.finishScan(children: [inner], filesLogical: 0, filesPhysical: 0, fileCount: 0)
            kids.append(node)
        }
        root.finishScan(children: kids, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        var resolver = TreeQuery.Resolver(
            bases: [.init(node: root, path: "/scan", treePath: "/scan"),
                    .init(node: root, path: "/private/scan", treePath: "/scan")], followsLinks: false)
        for i in 0..<300 {
            #expect(resolver.lookUp("/scan/d\(i)")?.node === kids[i])
            let inner = resolver.lookUp("/private/scan/d\(i)/Été \(i)")
            #expect(inner?.path == "/scan/d\(i)/Été \(i)")
            #expect(inner?.exact == true)
            let gone = resolver.lookUp("/scan/d\(i)/gone/deeper")
            #expect(gone?.node === kids[i])
            #expect(gone?.exact == false)
            #expect(gone?.path == "/scan/d\(i)")
        }
        #expect(resolver.lookUp("/scan") .map { $0.node === root } == true)
        #expect(resolver.lookUp("/scanner/d1") == nil)
        #expect(resolver.lookUp("/etc") == nil)
    }

    @Test func largestIsAPrefixOfTheSort() {
        var generator = SystemRandomNumberGenerator()
        for count in [0, 1, 2, 7, 100, 1000] {
            let items = (0..<count).map { (position: $0, size: Int64.random(in: 0..<50, using: &generator)) }
            let sorted = items.sorted { ($1.size, $0.position) < ($0.size, $1.position) }
            for limit in [0, 1, 3, 99, 100, 5000] {
                let largest = TreeQuery.largest(items, limit: limit) { $0.size }
                #expect(largest.map(\.position) == sorted.prefix(limit).map(\.position), "\(limit) of \(count)")
            }
        }
    }

    // MARK: Plan

    /// Against the rule spelled out path by path, on trees drawn at random.
    @Test func thePlanFollowsItsRulesOnAnyTree() {
        func under(_ path: String, _ ancestor: String) -> Bool { path.hasPrefix(ancestor + "/") }
        for _ in 0..<60 {
            var needs: [String: ScanController.DirtyNeed] = [:]
            for _ in 0..<Int.random(in: 1...120) {
                let depth = Int.random(in: 1...4)
                let path = "/r" + (0..<depth).map { _ in "/\(Int.random(in: 0..<4))" }.joined()
                needs[path] = Int.random(in: 0..<12) == 0 ? .subtree : .restat
            }
            func files(_ path: String) -> Int64 { Int64(60 >> (path.split(separator: "/").count)) }
            let plan = ScanController.planReconciliation(
                needs: needs, fileCount: files, underCooldown: { _ in false },
                clusterMinRun: 5, subtreeAutoMaxFiles: 10, consentMaxFiles: 1000, restatCap: 10_000)
            let passes = plan.subtrees
            #expect(plan.deferred.isEmpty && plan.consent.isEmpty && !plan.spilled)
            for (path, need) in needs {
                let covered = passes.contains { $0 == path || under(path, $0) }
                #expect(covered != plan.restats.contains(path), "\(path) is read once")
                if need == .subtree { #expect(covered, "\(path)") }
            }
            for pass in passes {
                #expect(!passes.contains { under(pass, $0) }, "no pass inside another")
                let asked = needs[pass] == .subtree
                let run = needs.keys.filter { under($0, pass) }.count
                #expect(asked || (run >= 5 && files(pass) <= 10), "\(pass) groups \(run)")
            }
        }
    }

    /// What doesn't fit in a cycle is taken by the next one, without waiting for
    /// something else to happen.
    @Test func whatACycleLeavesTheNextOneTakes() async throws {
        let names = (0..<40).map { "p\($0 / 8)/d\($0)" }
        let (c, root) = try await scanned(Dictionary(uniqueKeysWithValues: names.map { ($0 + "/f.dat", 4096) }))
        defer { try? FileManager.default.removeItem(at: root) }
        c.restatCapPerCycle = 7
        try LiveRefreshTests.write(Dictionary(uniqueKeysWithValues: names.map { ($0 + "/new.dat", 4096) }), in: root)
        c.handleDiskChanges(names.map { IncrementalRefreshTests.precise(root.path + "/" + $0) })
        // Well under the two seconds a path that failed waits before its next try.
        await waitOnMain(timeout: 1.5) { c.dirtyPaths.isEmpty }
        #expect(c.dirtyPaths.isEmpty)
        await LiveRefreshTests.expectTruth(c, root)
    }

    // MARK: Publication

    /// `npm install`: hundreds of folders change, the window is redrawn a few times.
    @Test func aBurstIsShownAFewTimes() async throws {
        let names = (0..<600).map { "p\($0 / 10)/d\($0)" } // too spread out to be grouped
        let (c, root) = try await scanned(Dictionary(uniqueKeysWithValues: names.map { ($0 + "/f.dat", 10) }))
        defer { try? FileManager.default.removeItem(at: root) }
        c.clusterMinRun = 10_000
        try LiveRefreshTests.write(Dictionary(uniqueKeysWithValues: names.map { ($0 + "/new.dat", 4096) }), in: root)
        let (version, start) = (c.version, ContinuousClock.now)
        c.handleDiskChanges(names.map { IncrementalRefreshTests.precise(root.path + "/" + $0) })
        await waitOnMain(timeout: 20) { c.autoRestatCount == 600 && c.dirtyPaths.isEmpty }
        #expect(c.autoRestatCount == 600)
        let elapsed = start.duration(to: .now)
        #expect(c.version - version <= UInt64(elapsed / .milliseconds(250)) + 2)
        await LiveRefreshTests.expectTruth(c, root)
        #expect(c.totalPhysical == c.root!.sizeOnDisk, "the last word is on screen")
    }

    /// Reading a folder again and finding what was there is no news.
    @Test func nothingNewIsNotShown() async throws {
        let (c, root) = try await scanned(["a/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try child(c, "a")
        let initial = c.version
        _ = c.filesIn(a)
        await waitOnMain { c.version > initial }
        #expect(c.filesIn(a).count == 1)
        let version = c.version
        #expect(await c.restatDirectory(a))
        c.handleDiskChanges([IncrementalRefreshTests.precise(root.path + "/a")])
        await waitOnMain { c.autoRestatCount == 1 && c.dirtyPaths.isEmpty }
        #expect(c.version == version)
        #expect(!c.isDirty(a))
    }

    // MARK: Reading a folder again

    /// The figures stay whole while a folder is read again: seen from the main
    /// actor at any moment, the total is the old one or the new one.
    @Test func aRereadIsSwappedInAtOnce() async throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<400).map { ("big/d\($0 / 4)/s\($0)/f.dat", 4096) })
        let (c, root) = try await scanned(files.merging(["other/f.dat": 4096]) { a, _ in a })
        defer { try? FileManager.default.removeItem(at: root) }
        let big = try child(c, "big")
        let before = try #require(c.root).sizeOnDisk
        try LiveRefreshTests.write(["big/new/f.dat": 1 << 20], in: root)
        let after = before + 1 << 20
        let count = c.visibleRows().count

        var seen: Set<Int64> = []
        var isDone = false
        let reread = Task { defer { isDone = true }; return await c.invalidate(subtree: big) }
        while !isDone {
            seen.insert(c.root!.sizeOnDisk)
            #expect(c.visibleRows().count == count)
            await Task.yield()
        }
        #expect(await reread.value)
        #expect(seen.isSubset(of: [before, after]), "\(seen)")
        #expect(c.root!.sizeOnDisk == after)
        #expect(try child(c, "big") === big)
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// Several rows are selected, a folder that holds one of them is read again:
    /// the selection is the same afterwards.
    @Test func aRereadKeepsTheSelection() async throws {
        let (c, root) = try await scanned(["a/x/f.dat": 8192, "a/y/f.dat": 4096, "b/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b"] { c.toggleExpanded(try child(c, name)) }
        await waitOnMain { c.visibleRows().count == 6 }
        let picked = c.visibleRows().filter { row in
            switch row.kind {
            case .directory(let node): ["x", "b"].contains(node.name)
            case .file(let file, let parent): parent.name == "b" && file.name == "f.dat"
            case .note: false
            }
        }
        #expect(picked.count == 3)
        c.setListSelection(Set(picked.map(\.id)), primary: picked.last)
        #expect(await c.invalidate(subtree: try child(c, "a")))
        let (x, b) = (ObjectIdentifier(try child(c, "a", "x")), ObjectIdentifier(try child(c, "b")))
        #expect(c.selectedRowIDs == [.dir(x), .dir(b), .file(b, "f.dat")])
    }

    /// Stopping the refresh the user asked for keeps the figures of what wasn't
    /// read, and still knows it has changed.
    @Test func aStoppedRefreshKeepsTheRestDirty() async throws {
        let (c, root) = try await scanned(["a/f.dat": 4096, "b/s/f.dat": 4096, "c/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        c.consentMaxFiles = 0
        try LiveRefreshTests.write(["a/n.dat": 8192, "b/s/n.dat": 8192, "c/n.dat": 8192], in: root)
        let paths = ["a", "b", "c"].map { root.path + "/" + $0 }
        c.handleDiskChanges(paths.map(IncrementalRefreshTests.lossy))
        await waitOnMain { c.diskChanged && c.pendingConsentPaths.count == 3 }
        let before = LiveRefreshTests.sizes(c)

        let refresh = Task { await c.refreshDirty() }
        await waitOnMain { c.isRefreshing }
        c.stopRefreshing()
        await refresh.value
        #expect(!c.isRefreshing && !c.stopRefreshRequested)
        await waitOnMain { c.pendingConsentPaths.count == c.dirtyPaths.count && c.diskChanged }
        #expect(!c.dirtyPaths.isEmpty)
        let now = LiveRefreshTests.sizes(c)
        for path in c.dirtyPaths {
            let key = path.dropFirst(root.path.count) + "#physical"
            #expect(now[String(key)] == before[String(key)], "\(key) was only half read")
        }

        await c.refreshDirty()
        #expect(c.dirtyPaths.isEmpty)
        await LiveRefreshTests.expectTruth(c, root)
    }

    // MARK: Deletion

    /// Many files of one folder: it is read again once, not once per file.
    @Test func deletingFilesReadsTheirFolderOnce() async throws {
        let (c, root) = try await scanned(
            Dictionary(uniqueKeysWithValues: (0..<30).map { ("d/f\($0).dat", 4096) } + [("d/keep.dat", 4096), ("e/f.dat", 4096)]))
        defer { try? FileManager.default.removeItem(at: root) }
        let d = try child(c, "d")
        let reads = Counter()
        c.directoryReader = { fd, buffer, size, hardlinkAware, body in
            reads.increment()
            return enumerateDirectory(fd: fd, buffer: buffer, bufferSize: size, hardlinkAware: hardlinkAware, body)
        }
        let files = (0..<30).compactMap { i in
            c.deletionTarget(file: .init(name: "f\(i).dat", logical: 4096, physical: 4096, compressed: false), parent: d)
        }
        let targets = files + [try #require(c.deletionTarget(directory: try child(c, "e")))]
        #expect(await c.remove(targets, permanently: true) == [ScanController.RemovalOutcome](repeating: .removed, count: 31))
        #expect(reads.count == 1)
        #expect(d.directFileCount == 1)
        #expect(c.deletingRows.isEmpty && c.removal == nil)
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// Stop: the item being dealt with is finished, the others are left alone.
    @Test func stoppingLeavesTheOthers() async throws {
        let (c, root) = try await scanned(Dictionary(uniqueKeysWithValues: (0..<5).map { ("d\($0)/f.dat", 4096) }))
        defer { try? FileManager.default.removeItem(at: root) }
        let targets = try (0..<5).compactMap { c.deletionTarget(directory: try child(c, "d\($0)")) }
        var entries = 0
        c.journal = { _ in
            entries += 1
            if entries == 4 { c.stopRemoval() } // the second one is gone
        }
        #expect(await c.remove(targets, permanently: true).count == 2)
        #expect(entries == 4)
        #expect(targets.map { FileManager.default.fileExists(atPath: $0.path) } == [false, false, true, true, true])
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// Stop in the middle of a folder being deleted for good: what is left is
    /// still there, and in the tree.
    @Test func stoppingInTheMiddleOfAFolder() async throws {
        let (c, root) = try await scanned(
            Dictionary(uniqueKeysWithValues: (0..<2000).map { ("big/d\($0 / 20)/f\($0).dat", 512) }))
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try #require(c.deletionTarget(directory: try child(c, "big")))
        c.journal = { entry in if entry.removed == 0, entry.failed == 0 { c.stopRemoval() } } // as it begins
        let outcome = await c.remove(target, permanently: true)
        guard case .failed(let reason) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reason.contains("you stopped it"))
        #expect(FileManager.default.fileExists(atPath: target.path))
        await LiveRefreshTests.expectTruth(c, root)

        c.journal = { _ in }
        #expect(await c.remove(target, permanently: true) == .removed)
        await LiveRefreshTests.expectTruth(c, root)
    }

    /// The selection moves on to the next row, never to the folder around it:
    /// pressing ⌘⌫ once too often would take all of it.
    @Test func theSelectionMovesOnToTheNextRow() async throws {
        let (c, root) = try await scanned(["d/a/f.dat": 3 << 20, "d/b/f.dat": 2 << 20, "d/c/f.dat": 1 << 20])
        defer { try? FileManager.default.removeItem(at: root) }
        c.toggleExpanded(try child(c, "d"))
        func id(_ name: String) throws -> ScanController.RowID { .dir(ObjectIdentifier(try child(c, "d", name))) }
        func delete(_ name: String) async throws {
            let wanted = try id(name)
            let row = try #require(c.visibleRows().first { $0.id == wanted })
            c.setListSelection([row.id], primary: row)
            #expect(await c.remove(try #require(c.deletionTarget(for: row)), permanently: true) == .removed)
        }
        _ = c.visibleRows()
        let (first, last) = (try id("a"), try id("c"))
        try await delete("b")
        #expect(c.selectedRowIDs == [last])
        try await delete("c")
        #expect(c.selectedRowIDs == [first])
        try await delete("a")
        #expect(c.selectedRowIDs.isEmpty)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    // MARK: Mounted volumes

    /// A share mounted in a scanned folder is not counted in it, and is somebody
    /// else's: neither way of deleting may take it along.
    @Test(arguments: [true, false])
    func aFolderWithAVolumeMountedInItStays(permanently: Bool) async throws {
        let (c, root) = try await scanned(["keep/share/theirs.dat": 4096, "other/mine.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let real = try #require(TemporaryFiles.realPath(root.path))
        c.mountPoints = { ["/", real + "/keep/share"] }
        let keep = try child(c, "keep")
        let target = try #require(c.deletionTarget(directory: keep))
        let outcome = await c.remove(target, permanently: permanently)
        guard case .failed(let reason) = outcome else { Issue.record("\(outcome)"); return }
        #expect(reason.contains("another volume is mounted there"))
        #expect(FileManager.default.fileExists(atPath: root.path + "/keep/share/theirs.dat"))
        #expect(!keep.isDetached)

        // What macOS does not say is not taken for granted.
        c.mountPoints = { nil }
        guard case .failed = await c.remove(target, permanently: permanently) else {
            Issue.record("deleted without knowing"); return
        }
        c.mountPoints = { ["/", real + "/keep/share"] }
        #expect(await c.remove(directory: try child(c, "other"), permanently: true), "a folder beside it can go")
        #expect(c.root?.fileCount.load(ordering: .relaxed) == 1)
    }
}
