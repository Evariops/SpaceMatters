import Testing
import Foundation
@testable import SpaceMatters

/// What the live refresh must get right when the disk is not cooperative: work
/// parked for later, folders deleted meanwhile, listings that stop half-way,
/// changes made while the scan was still running. Truth is always "what a fresh
/// scan of the same folder says".
@MainActor
@Suite struct LiveRefreshTests {

    // MARK: Helpers

    /// A folder with `files` (relative path → size in bytes) in it.
    static func makeFixture(_ files: [String: Int]) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("mds-live-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try write(files, in: root)
        return root
    }

    static func write(_ files: [String: Int], in root: URL) throws {
        for (path, size) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: url)
        }
    }

    static func scanned(_ root: URL, exact: Bool = false) async -> ScanController {
        let c = ScanController()
        if exact { c.countingMode = .exact }
        c.scan(url: root)
        await NavigationTests.waitForScan(c)
        return c
    }

    /// Every aggregate of the tree, by path — comparable between two controllers.
    static func sizes(_ c: ScanController) -> [String: Int64] {
        var out: [String: Int64] = [:]
        func walk(_ node: FSNode, _ path: String) {
            out[path + "#logical"] = node.aggLogical.load(ordering: .relaxed)
            out[path + "#physical"] = node.aggPhysical.load(ordering: .relaxed)
            out[path + "#files"] = node.fileCount.load(ordering: .relaxed)
            for child in node.children { walk(child, path + "/" + child.name) }
        }
        if let root = c.root { walk(root, "") }
        return out
    }

    /// The tree says what a scan started from nothing says. A path leaves the
    /// dirty set when its folder is about to be read, not once it has been:
    /// hence the wait.
    static func expectTruth(_ c: ScanController, _ root: URL) async {
        let fresh = await scanned(root)
        await IncrementalRefreshTests.waitUntil { sizes(c) == sizes(fresh) && c.dirCount == fresh.dirCount }
        #expect(sizes(c) == sizes(fresh))
        #expect(c.dirCount == fresh.dirCount)
    }

    private func child(_ c: ScanController, _ name: String) throws -> FSNode {
        let root = try #require(c.root)
        return try #require(NavigationTests.child(root, name))
    }

    // MARK: Work waiting for its turn

    /// A subtree too big to re-scan silently waits for the user's consent. The
    /// folder above it changing in the same batch must not make it forgotten.
    @Test func parentRestatKeepsWhatAwaitsConsent() async throws {
        let root = try Self.makeFixture(["big/a.dat": 4096, "big/b.dat": 4096, "x.txt": 10])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        c.consentMaxFiles = 1

        try Self.write(["big/new.dat": 1 << 20, "root-new.txt": 4096], in: root)
        let big = root.path + "/big"
        c.handleDiskChanges([IncrementalRefreshTests.lossy(big), IncrementalRefreshTests.precise(root.path)])
        await IncrementalRefreshTests.waitUntil { c.autoRestatCount == 1 && c.diskChanged }
        #expect(c.pendingConsentPaths == [big])
        #expect(c.dirtyNeeds[big] == .subtree)

        await c.refreshDirty()
        #expect(c.dirtyPaths.isEmpty)
        #expect(!c.diskChanged)
        await Self.expectTruth(c, root)
    }

    /// Same for a subtree that is waiting for its cooldown to pass.
    @Test func parentRestatKeepsWhatIsCoolingDown() async throws {
        let root = try Self.makeFixture(["b/a.dat": 4096, "x.txt": 10])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        c.autoSubtreeCooldown = 1

        let b = root.path + "/b"
        c.handleDiskChanges([IncrementalRefreshTests.lossy(b)])
        await IncrementalRefreshTests.waitUntil { c.autoSubtreeScanCount == 1 && c.dirtyPaths.isEmpty }
        try Self.write(["b/new.dat": 1 << 20], in: root)
        c.handleDiskChanges([IncrementalRefreshTests.lossy(b), IncrementalRefreshTests.precise(root.path)])
        await IncrementalRefreshTests.waitUntil(timeout: 10) { c.autoSubtreeScanCount == 2 && c.dirtyPaths.isEmpty }
        #expect(c.autoSubtreeScanCount == 2)
        await Self.expectTruth(c, root)
    }

    /// `rm -rf` of a project: its folders are dirty and gone. The nearest folder
    /// still there can be the whole home — it is listed again, never re-scanned.
    @Test func deletedClusterDoesNotRescanItsAncestor() async throws {
        var files = ["neighbour/deep/keep.dat": 4096]
        for i in 0..<20 { files["proj/src/d\(i)/f.dat"] = 4096 }
        let root = try Self.makeFixture(files)
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        c.subtreeAutoMaxFiles = 20 // the project fits, the whole scan doesn't
        let deep = try #require(NavigationTests.child(try child(c, "neighbour"), "deep"))

        // What `rm -rf` leaves in the event stream: every folder that lost something.
        let proj = root.path + "/proj"
        let changes = (0..<20).map { IncrementalRefreshTests.precise(proj + "/src/d\($0)") }
            + [proj + "/src", proj, root.path].map { IncrementalRefreshTests.precise($0) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("proj"))
        c.handleDiskChanges(changes)
        await IncrementalRefreshTests.waitUntil { NavigationTests.child(c.root!, "proj") == nil && c.dirtyPaths.isEmpty }
        await IncrementalRefreshTests.waitUntil(timeout: 0.5) { false } // to the end of the cycle

        #expect(NavigationTests.child(c.root!, "proj") == nil)
        #expect(NavigationTests.child(try child(c, "neighbour"), "deep") === deep,
                "a folder nobody touched must not be rebuilt")
        #expect(c.dirtyPaths.isEmpty)
        await Self.expectTruth(c, root)
    }

    /// Lost detail about a folder created since the scan: what surrounds it is
    /// no reason to re-scan everything around it.
    @Test func lossyEventOnAnUnknownFolderOnlyListsItsParent() async throws {
        let root = try Self.makeFixture(["neighbour/deep/keep.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        let deep = try #require(NavigationTests.child(try child(c, "neighbour"), "deep"))

        try Self.write(["fresh/sub/new.dat": 1 << 20], in: root)
        c.handleDiskChanges([IncrementalRefreshTests.lossy(root.path + "/fresh")])
        await IncrementalRefreshTests.waitUntil { NavigationTests.child(c.root!, "fresh") != nil && c.dirtyPaths.isEmpty }
        #expect(c.autoSubtreeScanCount == 0)
        #expect(NavigationTests.child(try child(c, "neighbour"), "deep") === deep)
        await Self.expectTruth(c, root)
    }

    // MARK: Listings that stop half-way

    /// A reader that delivers everything but `hidden`, and says it failed.
    private func partialReader(hiding hidden: Set<String>) -> ScanController.DirectoryReader {
        { fd, buffer, size, hardlinkAware, body in
            _ = enumerateDirectory(fd: fd, buffer: buffer, bufferSize: size, hardlinkAware: hardlinkAware) { entry in
                let name = String(
                    decoding: UnsafeRawBufferPointer(start: entry.name, count: entry.nameLength), as: UTF8.self)
                if !hidden.contains(name) { body(entry) }
            }
            return 1
        }
    }

    /// What a truncated listing doesn't show is not gone.
    @Test func partialReadNeverDetachesNorShrinks() async throws {
        let root = try Self.makeFixture(["p/one/a.dat": 1 << 20, "p/two/b.dat": 4096, "p/c.dat": 1 << 20, "p/d.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        let before = Self.sizes(c)
        let p = try child(c, "p")
        let one = try #require(NavigationTests.child(p, "one"))

        c.directoryReader = partialReader(hiding: ["one", "c.dat"])
        #expect(await c.restatDirectory(p) == false)
        #expect(NavigationTests.child(p, "one") === one)
        #expect(Self.sizes(c) == before)
    }

    /// …while a sub-folder that really is gone still goes, and one that appeared
    /// still comes in.
    @Test func partialReadStillAppliesWhatIsProven() async throws {
        let root = try Self.makeFixture(["p/one/a.dat": 1 << 20, "p/two/b.dat": 4096, "p/c.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        let p = try child(c, "p")
        try FileManager.default.removeItem(at: root.appendingPathComponent("p/one"))
        try Self.write(["p/three/n.dat": 4096], in: root)

        c.directoryReader = partialReader(hiding: ["two"])
        _ = await c.restatDirectory(p)
        #expect(p.children.map(\.name).sorted() == ["three", "two"])
        await Self.expectTruth(c, root)
    }

    /// The folder stays dirty and is read again, a few times — then only when
    /// something happens to it. The dot stays: the figures are known to be old.
    @Test func partialReadIsRetriedThenLeftDirty() async throws {
        let root = try Self.makeFixture(["p/a.dat": 1 << 20, "p/b.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        let p = root.path + "/p"
        try FileManager.default.removeItem(at: root.appendingPathComponent("p/a.dat"))

        c.directoryReader = partialReader(hiding: ["a.dat"])
        c.handleDiskChanges([IncrementalRefreshTests.precise(p)])
        await IncrementalRefreshTests.waitUntil(timeout: 15) {
            c.autoRestatCount == 3 && c.dirtyNeeds.isEmpty && !c.dirtyPaths.isEmpty
        }
        await IncrementalRefreshTests.waitUntil(timeout: 2.5) { c.autoRestatCount > 3 } // past the retry timer
        #expect(c.autoRestatCount == 3)
        #expect(c.dirtyPaths == [p])

        c.directoryReader = { fd, buffer, size, hardlinkAware, body in
            enumerateDirectory(fd: fd, buffer: buffer, bufferSize: size, hardlinkAware: hardlinkAware, body)
        }
        c.handleDiskChanges([IncrementalRefreshTests.precise(p)])
        await IncrementalRefreshTests.waitUntil { c.dirtyPaths.isEmpty }
        #expect(c.dirtyPaths.isEmpty)
        await Self.expectTruth(c, root)
    }

    /// A folder that could not be opened, then can: no longer reported missing.
    @Test(.enabled(if: getuid() != 0, "root opens everything"))
    func restatClearsTheUnreadableMark() async throws {
        let root = try Self.makeFixture(["p/a.dat": 1 << 20])
        let locked = root.appendingPathComponent("p").path
        defer {
            _ = chmod(locked, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(chmod(locked, 0) == 0)
        let c = await Self.scanned(root)
        let p = try child(c, "p")
        #expect(p.isUnreadable)
        #expect(c.errorCount == 1)

        #expect(chmod(locked, 0o755) == 0)
        #expect(await c.restatDirectory(p))
        #expect(!p.isUnreadable)
        #expect(c.errorCount == 0)
        await Self.expectTruth(c, root)
    }

    // MARK: Ages, order, types

    /// A folder that had been cold for years and was just written to must not be
    /// offered as cold — the age is a reason people delete things.
    @Test func liveWriteMakesAColdFolderWarm() async throws {
        let root = try Self.makeFixture(["old/deep/a.dat": 1 << 20])
        defer { try? FileManager.default.removeItem(at: root) }
        let past = Date().addingTimeInterval(-900 * 86_400)
        let file = root.appendingPathComponent("old/deep/a.dat").path
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file)
        let c = await Self.scanned(root)
        let cold = { TreeQuery.aged(in: c.root!, olderThanDays: 180, minBytes: 0).map(\.name) }
        #expect(cold() == ["old"])

        try Self.write(["old/deep/fresh.dat": 4096], in: root)
        let deep = try #require(NavigationTests.child(try child(c, "old"), "deep"))
        #expect(await c.restatDirectory(deep))
        #expect(cold().isEmpty)

        // …and back, once the recent file is gone.
        try FileManager.default.removeItem(at: root.appendingPathComponent("old/deep/fresh.dat"))
        #expect(await c.restatDirectory(deep))
        #expect(cold() == ["old"])
    }

    @Test func outlineFollowsAFolderThatOutgrowsItsSibling() async throws {
        let root = try Self.makeFixture(["a/x.dat": 4096, "b/y.dat": 1 << 20])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        #expect(c.sortedChildren(c.root!).map(\.name) == ["b", "a"])

        try Self.write(["a/fresh/z.dat": 4 << 20], in: root) // only a sub-folder: no file delta in `a`
        #expect(await c.restatDirectory(try child(c, "a")))
        #expect(c.sortedChildren(c.root!).map(\.name) == ["a", "b"])
    }

    /// After a subtree re-scan the File-types table can't tell what left. It
    /// must say so — or be right, where the old tables are known.
    @Test func subtreeRescanIsHonestAboutTypes() async throws {
        let root = try Self.makeFixture(["v/old.mov": 11 << 20, "v/keep.txt": 4096, "x.txt": 10])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root)
        try FileManager.default.removeItem(at: root.appendingPathComponent("v/old.mov"))
        #expect(await c.invalidate(subtree: try child(c, "v")))
        #expect(c.typesDrifted)

        // The whole scan re-read: exact again.
        #expect(await c.invalidate(subtree: c.root!))
        #expect(!c.typesDrifted)
        #expect(!c.extRows.contains { $0.name == ".mov" })

        // A folder already re-read once is known, down to its types.
        try Self.write(["v/new.mov": 1 << 20], in: root)
        #expect(await c.restatDirectory(try child(c, "v")))
        let drifted = c.typesDrifted
        try FileManager.default.removeItem(at: root.appendingPathComponent("v/new.mov"))
        #expect(await c.invalidate(subtree: try child(c, "v")))
        #expect(c.typesDrifted == drifted)
        #expect(!c.extRows.contains { $0.name == ".mov" })
        await Self.expectTruth(c, root)
    }

    // MARK: Hard links in exact mode

    /// Exact counting books an inode once. Re-reading part of the tree on its own
    /// can't know what the rest already counted: the total is marked, not trusted.
    @Test func partialRescanWithHardlinksMarksExactTotals() async throws {
        let root = try Self.makeFixture(["A/one.bin": 4 << 20, "B/pad.txt": 1])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.linkItem(
            at: root.appendingPathComponent("A/one.bin"), to: root.appendingPathComponent("B/two.bin"))

        let rescanned = await Self.scanned(root, exact: true)
        #expect(!rescanned.exactDrifted)
        #expect(await rescanned.invalidate(subtree: try child(rescanned, "B")))
        #expect(rescanned.exactDrifted)
        #expect(await rescanned.invalidate(subtree: rescanned.root!))
        #expect(!rescanned.exactDrifted, "all of it was re-read: exact again")

        let deleted = await Self.scanned(root, exact: true)
        #expect(await deleted.remove(directory: try child(deleted, "B"), permanently: true))
        #expect(deleted.exactDrifted)
    }

    @Test func subtreeWithoutHardlinksKeepsExactTotals() async throws {
        let root = try Self.makeFixture(["A/one.bin": 1 << 20, "B/pad.txt": 1])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await Self.scanned(root, exact: true)
        #expect(await c.invalidate(subtree: try child(c, "B")))
        #expect(!c.exactDrifted)
    }

    // MARK: Changes made while the scan was running

    /// A real scan that isn't declared over until the test says so.
    private final class HeldScan: ScanBackend {
        let inner: DirectoryScanner
        var released = false
        init(_ inner: DirectoryScanner) { self.inner = inner }
        func start() { inner.start() }
        func cancel() { inner.cancel() }
        var isFinished: Bool { released && inner.isFinished }
        var directoryCount: Int64 { inner.directoryCount }
        var scanErrorCount: Int64 { inner.scanErrorCount }
        func snapshotExtensions(limit: Int) -> [ExtRow] { inner.snapshotExtensions(limit: limit) }
    }

    /// A folder written to after a worker read it, before the scan ended: nothing
    /// may ever happen to it again, so the watcher has to catch up on its own.
    /// (Real FSEvents, hence the polling.)
    @Test func changesMadeDuringTheScanAreCaughtUp() async throws {
        let root = try Self.makeFixture(["sub/a.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = ScanController()
        let node = FSNode(name: root.lastPathComponent, parent: nil)
        let held = HeldScan(DirectoryScanner(root: node, rootPath: root.path))
        c.startBackend(root: node, scanner: held, displayPath: root.path, isHost: true,
                       nodePaths: [ObjectIdentifier(node): root.path])
        await IncrementalRefreshTests.waitUntil { held.inner.isFinished }

        try Self.write(["sub/late.dat": 1 << 20], in: root)
        held.released = true
        await NavigationTests.waitForScan(c, live: true)
        #expect(c.phase == .finished)
        await IncrementalRefreshTests.waitUntil(timeout: 10) { node.sizeApparent == 4096 + (1 << 20) }
        #expect(node.sizeApparent == 4096 + (1 << 20))
        #expect(!c.diskChanged)
        c.suspendLiveWatching()
    }
}
