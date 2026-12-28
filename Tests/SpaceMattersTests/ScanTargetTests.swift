import Testing
import Foundation
@testable import SpaceMatters

/// Which scan is on screen, and which path means what in it.
@MainActor
@Suite struct ScanTargetTests {

    /// A finished tree the test builds by hand.
    private final class StubScan: ScanBackend {
        func start() {}
        func cancel() {}
        let isFinished = true
        let directoryCount: Int64 = 0
        let scanErrorCount: Int64 = 0
        func snapshotExtensions(limit: Int) -> [ExtRow] { [] }
    }

    @discardableResult
    private func branch(_ path: String, in root: FSNode) -> FSNode {
        path.split(separator: "/").reduce(root) { parent, name in
            if let node = NavigationTests.child(parent, String(name)) { return node }
            let node = FSNode(name: String(name), parent: parent)
            parent.appendChild(node)
            return node
        }
    }

    // MARK: Rescan

    /// Rescan after an SSH scan goes back to the same host. The path shown is a
    /// path over there: read as a local one, it is some other folder of this Mac
    /// — with deletion enabled.
    @Test func rescanOfARemoteScanStaysRemote() async throws {
        let c = ScanController()
        // Nothing listens on port 1: `ssh` gives up at once.
        let target = SSHTarget(user: "ops", host: "127.0.0.1", port: 1, path: "/var/lib", identityFile: nil)
        c.scanRemote(target)
        await NavigationTests.waitForScan(c, timeout: 20)
        c.rescan()
        #expect(!c.isHostScan)
        #expect(c.rootPath == target.label)
        #expect(c.lastVolumes.isEmpty)
        c.goHome()
        c.rescan() // nothing left to scan again
        #expect(c.phase == .idle)
    }

    @Test func rescanOfAFolderReadsItAgain() async throws {
        let root = try LiveRefreshTests.makeFixture(["a.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let c = await LiveRefreshTests.scanned(root)
        try LiveRefreshTests.write(["b.dat": 4096], in: root)
        c.rescan()
        await NavigationTests.waitForScan(c)
        #expect(c.rootPath == root.path)
        #expect(c.fileCount == 2)
    }

    // MARK: VM scans

    /// A container CLI that takes its time to answer, and says when it did.
    private func slowRuntime(seconds: Double) throws -> (machine: VMMachine, answered: () -> Bool, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mds-vm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("podman")
        let mark = folder.appendingPathComponent("answered").path
        try "#!/bin/sh\nsleep \(seconds)\n: > '\(mark)'\necho /graph\n".write(to: tool, atomically: true, encoding: .utf8)
        #expect(chmod(tool.path, 0o755) == 0)
        let machine = VMMachine(runtime: .podman, name: "m", running: true, diskBytes: 0, executable: tool.path)
        return (machine, { FileManager.default.fileExists(atPath: mark) }, folder)
    }

    @Test func vmScanDoesNotBlockTheWindow() async throws {
        let vm = try slowRuntime(seconds: 0.5)
        defer { try? FileManager.default.removeItem(at: vm.folder) }
        let c = ScanController()
        c.scanVM(machine: vm.machine, scope: .containers)
        #expect(!vm.answered(), "the call must not wait for the runtime")
        #expect(c.phase == .scanning)
        #expect(!c.isHostScan)
        #expect(c.root != nil)

        await IncrementalRefreshTests.waitUntil(timeout: 20) { c.phase != .scanning }
        #expect(vm.answered())
        #expect(c.rootPath == "/graph")
    }

    /// The usual place is only a guess: scanning it would show a full machine as an
    /// empty one.
    @Test func aRuntimeThatDoesNotSayWhereFailsTheScan() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mds-vm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("podman")
        try "#!/bin/sh\necho 'cannot connect' >&2\nexit 125\n".write(to: tool, atomically: true, encoding: .utf8)
        #expect(chmod(tool.path, 0o755) == 0)
        let c = ScanController()
        c.scanVM(machine: VMMachine(runtime: .podman, name: "m", running: true, diskBytes: 0, executable: tool.path),
                 scope: .containers)
        await IncrementalRefreshTests.waitUntil(timeout: 20) { c.phase != .scanning }
        #expect(c.phase == .failed)
        #expect(c.failureMessage?.contains("cannot connect") == true)
    }

    @Test func leavingAVMScanBeforeItStartsIsFinal() async throws {
        let vm = try slowRuntime(seconds: 0.5)
        defer { try? FileManager.default.removeItem(at: vm.folder) }
        let home = ScanController()
        home.scanVM(machine: vm.machine, scope: .containers)
        home.goHome()
        let stopped = ScanController()
        stopped.scanVM(machine: vm.machine, scope: .containers)
        stopped.cancel()
        await IncrementalRefreshTests.waitUntil { vm.answered() }
        await IncrementalRefreshTests.waitUntil(timeout: 0.5) { false } // the answer comes back to the main actor
        #expect(home.phase == .idle)
        #expect(home.root == nil)
        #expect(stopped.phase == .cancelled)
    }

    // MARK: Paths

    /// A scan of the whole disk holds `/var` and `/tmp` where they really are.
    /// The system reports changes there, and so do people's clipboards.
    @Test func pathsUnderPrivateResolveInADiskScan() async throws {
        let c = ScanController()
        c.suspendLiveWatching()
        let root = FSNode(name: "/", parent: nil)
        let db = branch("private/var/db", in: root)
        branch("private/tmp", in: root)
        c.startBackend(root: root, scanner: StubScan(), displayPath: "/", isHost: true,
                       nodePaths: [ObjectIdentifier(root): "/"])
        await NavigationTests.waitForScan(c)

        #expect(c.node(at: "/private/var/db") === db)
        #expect(c.nearestNode(toPath: "/private/var/db/created-since") === db)
        #expect(c.node(at: "/private/var/db/created-since") == nil)
        #expect(c.annotate(path: "/private/var/db", verdict: .review, reason: "t") == "/private/var/db")
        #expect(TreeQuery.Index(root: root, rootPath: "/").node(at: "/private/var/db") === db)
        #if os(macOS)
        #expect(c.node(at: "/var/db") === db)
        #expect(c.nearestNode(toPath: "/var/db/created-since") === db)
        #expect(TreeQuery.Index(root: root, rootPath: "/").node(at: "/var/db") === db)
        #endif
    }

    /// The folder was picked through a symlink; events come with the real path.
    @Test func bothSpellingsOfASymlinkedRootResolve() async throws {
        let real = try LiveRefreshTests.makeFixture(["sub/a.dat": 4096])
        let link = real.path + "-link"
        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(at: real)
        }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real.path)
        let c = await LiveRefreshTests.scanned(URL(fileURLWithPath: link))
        let sub = try #require(NavigationTests.child(c.root!, "sub"))
        let resolved = TreeQuery.canonicalPath(real.path)

        for base in [link, real.path, resolved] {
            #expect(c.node(at: base + "/sub") === sub)
            #expect(c.nearestNode(toPath: base + "/sub/since/deeper") === sub)
        }
        try LiveRefreshTests.write(["sub/b.dat": 4096], in: real)
        c.handleDiskChanges([IncrementalRefreshTests.precise(resolved + "/sub")])
        await IncrementalRefreshTests.waitUntil { sub.sizeApparent == 8192 }
        #expect(sub.sizeApparent == 8192)
    }

    /// Paths of another machine are not looked up on this one.
    @Test func remotePathsAreNotResolvedLocally() async throws {
        let real = try LiveRefreshTests.makeFixture(["sub/a.dat": 1])
        let link = real.path + "-link"
        defer {
            try? FileManager.default.removeItem(atPath: link)
            try? FileManager.default.removeItem(at: real)
        }
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real.path)
        let c = ScanController()
        let root = FSNode(name: "host", parent: nil)
        branch("sub", in: root)
        c.startBackend(root: root, scanner: StubScan(), displayPath: "ops@host:\(real.path)", isHost: false,
                       nodePaths: [ObjectIdentifier(root): real.path])
        #expect(c.node(at: real.path + "/sub") != nil)
        #expect(c.node(at: link + "/sub") == nil)
        c.goHome()
    }
}
