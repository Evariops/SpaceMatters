import Testing
import Foundation
@testable import SpaceMatters

/// Rules of the scanners and of the path queries that a wrong total, a hang or a
/// crash hangs on.
@Suite struct ScannerRulesTests {

    // MARK: Streamed `find`

    private func run(_ script: String, rootPath: String = "/r") -> (scanner: CommandScanner, root: FSNode) {
        let root = FSNode(name: "r", parent: nil)
        let scanner = CommandScanner(root: root, rootPath: rootPath, executable: "/bin/sh",
                                     arguments: ["-c", script], source: .remote("test"))
        scanner.start()
        let deadline = Date().addingTimeInterval(10)
        while !scanner.isFinished && Date() < deadline { usleep(2_000) }
        return (scanner, root)
    }

    /// `find` exits 1 as soon as one folder is unreadable, having listed all the
    /// others: that is a result, with a count of what is missing from it.
    @Test func unreadableFolderDoesNotDiscardTheScan() {
        let (scanner, root) = run("""
            printf 'd\\t0\\t0\\t/r\\000f\\t8\\t4096\\t/r/a.dat\\000'
            echo "find: '/r/x': Permission denied" >&2
            echo "find: '/r/y': Permission denied" >&2
            exit 1
            """)
        #expect(scanner.isFinished)
        #expect(scanner.failure == nil)
        #expect(root.fileCount.load(ordering: .relaxed) == 1)
        #expect(scanner.scanErrorCount == 2)
    }

    @Test func failureWithoutResultsStaysAFailure() {
        let (scanner, _) = run("echo 'sh: find: not found' >&2; exit 1")
        #expect(scanner.isFinished)
        #expect(scanner.failure != nil)
    }

    /// Anything else than 1 is not `find` reporting an unreadable folder.
    @Test func interruptedStreamStaysAFailure() {
        let (scanner, _) = run("printf 'f\\t8\\t4096\\t/r/a.dat\\000'; exit 255")
        #expect(scanner.isFinished)
        #expect(scanner.failure != nil)
    }

    /// Names are bytes on the other side: two that Swift finds equal are two
    /// folders, and a newline is a character like another.
    @Test func hostileNamesKeepTheirOwnSizes() {
        let (_, root) = run("""
            printf 'd\\t0\\t0\\t/r/caf\\303\\251\\000d\\t0\\t0\\t/r/cafe\\314\\201\\000'
            printf 'd\\t0\\t0\\t/r/new\\nline\\000d\\t0\\t0\\t/r/tab\\there\\000'
            printf 'f\\t0\\t10\\t/r/caf\\303\\251/f\\000'
            printf 'f\\t0\\t20\\t/r/cafe\\314\\201/f\\000'
            printf 'f\\t0\\t1\\t/r/new\\nline/f\\000'
            printf 'f\\t0\\t2\\t/r/tab\\there/f\\000'
            """)
        #expect(root.children.count == 4)
        #expect(root.children.map(\.sizeApparent).sorted() == [1, 2, 10, 20])
    }

    // MARK: Disk scan

    /// Scanning a disk and another one mounted inside it: the second is counted
    /// under its own name only.
    @Test func aSeedInsideAnotherIsCountedOnce() throws {
        let fixture = try LiveRefreshFixture(["a.dat": 10, "inner/b.dat": 20, "inner/deep/c.dat": 30])
        defer { fixture.remove() }
        let root = FSNode(name: "Disks", parent: nil)
        let outer = FSNode(name: "outer", parent: root), inner = FSNode(name: "inner", parent: root)
        root.appendChild(outer)
        root.appendChild(inner)
        let scanner = DirectoryScanner(root: root, seeds: [
            .init(path: fixture.url.path, node: outer), .init(path: fixture.url.path + "/inner", node: inner),
        ])
        scanner.start()
        scanner.waitUntilFinished()
        #expect(outer.sizeApparent == 10)
        #expect(inner.sizeApparent == 50)
        #expect(root.fileCount.load(ordering: .relaxed) == 3)
    }

    /// A file left in the cloud has a length and no blocks, like a sparse one —
    /// but "sparse" is not the reason, and the reader is told one.
    @Test func cloudOnlyFilesAreNotSparse() {
        func entry(flags: UInt32) -> BulkEntry {
            let name = UnsafeRawPointer(StaticString("f").utf8Start)
            return BulkEntry(name: name, nameLength: 1, isDirectory: false, isMountPoint: false,
                             logicalSize: 1 << 30, physicalSize: 0, flags: flags, fileID: 0, deviceID: 0,
                             linkCount: 1, modTime: 0, creationTime: 0, changeTime: 0, objectType: 1)
        }
        #expect(entry(flags: 0).isSparse)
        #expect(!entry(flags: FSAttr.sfDataless).isSparse)
        #expect(entry(flags: FSAttr.sfDataless).isDataless)
        let item = ScanController.FileItem(name: "f", logical: 1 << 30, physical: 0, compressed: false, dataless: true)
        #expect(item.sparseExcess == 0)
    }

    #if os(macOS)
    /// The policy is a property of the thread, and this one is borrowed.
    @Test func datalessPolicyIsPutBack() {
        let type: Int32 = 3, scope: Int32 = 1 // sys/resource.h, as in `DatalessPolicy`
        let before = getiopolicy_np(type, scope)
        let during = DatalessPolicy.withoutDownloading { getiopolicy_np(type, scope) }
        #expect(during == 1)
        #expect(getiopolicy_np(type, scope) == before)
    }
    #endif

    // MARK: Paths

    @Test func canonicalPathResolvesWhatExistsAndKeepsTheRest() throws {
        let fixture = try LiveRefreshFixture(["real/sub/f.dat": 1])
        defer { fixture.remove() }
        let base = TreeQuery.canonicalPath(fixture.url.path)
        try FileManager.default.createSymbolicLink(atPath: base + "/link", withDestinationPath: base + "/real")

        #expect(TreeQuery.canonicalPath(base + "/link/sub") == base + "/real/sub")
        #expect(TreeQuery.canonicalPath(base + "/link/gone/deeper") == base + "/real/gone/deeper")
        #expect(TreeQuery.canonicalPath(base + "/nothing/here") == base + "/nothing/here")
        #expect(TreeQuery.canonicalPath("/") == "/")
        #expect(TreeQuery.canonicalPath("/no-such-folder/x") == "/no-such-folder/x")
        #expect(TreeQuery.canonicalPath("relative/x") == "relative/x")
        #if os(macOS)
        #expect(TreeQuery.canonicalPath("/var") == "/private/var")
        #expect(TreeQuery.canonicalPath("/private/var") == "/private/var")
        #endif
    }

    /// A query's result, then a refresh, then its path: the ancestors are gone,
    /// and what is left must not read like a path to go and delete.
    @Test func pathOfADetachedNodeSaysSo() {
        let root = FSNode(name: "r", parent: nil)
        let index = TreeQuery.Index(root: root, rootPath: "/scan")
        var held: FSNode
        do {
            let gone = FSNode(name: "gone", parent: root)
            root.appendChild(gone)
            held = FSNode(name: "held", parent: gone)
            gone.appendChild(held)
            #expect(index.path(of: held) == "/scan/gone/held")
            gone.detachSubtree()
            root.removeChild(gone)
        }
        #expect(index.path(of: held) == "…/held")
        held = root
        #expect(index.path(of: held) == "/scan")
    }

    @Test(arguments: ["99999999999T", "9223372036854775808", "1e40"])
    func sizesBeyondAnyDiskAreRejected(input: String) {
        #expect(TreeQuery.parseBytes(input) == nil)
    }

    @Test func pathsInABriefingStayOnOneLine() {
        #expect(TreeDigest.sanitize("a\u{2028}b\u{85}c\nd") == "abcd")
        let long = "/" + String(repeating: "x", count: 200)
        #expect(TreeDigest.sanitizePath(long + "\n## Tree") == long + "## Tree")
    }
}

/// A folder of files that is not tied to the main actor.
private struct LiveRefreshFixture {
    let url: URL

    init(_ files: [String: Int]) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("mds-rules-\(UUID().uuidString)")
        for (path, size) in files {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: size).write(to: file)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
