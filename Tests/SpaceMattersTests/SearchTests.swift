import Testing
import Foundation
@testable import SpaceMatters

/// The folder search and the outline: what they show, what they leave out and
/// say so, and what stays in place while something else is being worked out.
@MainActor
@Suite struct SearchTests {

    private func leaf(_ name: String, in parent: FSNode?, bytes: Int64) -> FSNode {
        let node = FSNode(name: name, parent: parent)
        node.finishScan(children: [], filesLogical: bytes, filesPhysical: bytes, fileCount: 1)
        node.aggPhysical.store(bytes, ordering: .relaxed)
        return node
    }

    /// One folder holding `count` others: `prefix0` is the smallest.
    private func flat(_ prefix: String, count: Int) -> FSNode {
        let root = FSNode(name: "root", parent: nil)
        let kids = (0..<count).map { leaf("\(prefix)\($0)", in: root, bytes: Int64($0 + 1)) }
        root.finishScan(children: kids, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        root.aggPhysical.store(kids.reduce(0) { $0 + $1.sizeOnDisk }, ordering: .relaxed)
        return root
    }

    private func names(_ rows: [ScanController.OutlineRow]) -> [String] {
        rows.map { row in
            switch row.kind {
            case .directory(let node): node.name
            case .file(let file, _): file.name
            case .note(let text, _): "(\(text))"
            }
        }
    }

    private func scanned(_ files: [String: Int]) async throws -> (ScanController, URL) {
        let root = try LiveRefreshTests.makeFixture(files)
        let c = await LiveRefreshTests.scanned(root)
        c.suspendLiveWatching()
        await waitOnMain { c.dirtyPaths.isEmpty && !c.isRefreshing }
        return (c, root)
    }

    private func search(_ c: ScanController, _ query: String) async {
        c.setSearch(query)
        await waitOnMain { !c.searchInProgress }
        #expect(!c.searchInProgress)
    }

    // MARK: What matches

    /// ASCII names are compared byte by byte, for speed: the answer must be the
    /// one Foundation gives, whatever the case and the accents of both sides.
    @Test func plainNamesMatchLikeTheOthers() {
        let words = ["Caches", "caches", "CACHE", "node_modules", "Été", "ete", "É", "ça", "Straße", "a", "", "ab", "[x]",
                     "@home", "`home", "Z{", "K\u{212A}", "日本", "cafe\u{301}"]
        for query in words where !query.isEmpty {
            let root = FSNode(name: "/", parent: nil)
            let kids = words.map { leaf($0, in: root, bytes: 1) }
            root.finishScan(children: kids, filesLogical: 0, filesPhysical: 0, fileCount: 0)
            let found = ScanController.matches(for: query, in: root)?.matches ?? []
            let expected = kids.filter { $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            #expect(found == Set(expected.map { ObjectIdentifier($0) }), "\(query)")
        }
    }

    /// One letter matches half of a disk: the biggest are listed, all of them
    /// count, and the maps know them all.
    @Test func aWideSearchListsTheBiggestAndSaysSo() throws {
        let root = flat("n", count: ScanController.maxSearchRows + 500)
        let found = try #require(ScanController.matches(for: "n", in: root))
        #expect(found.matches.count == ScanController.maxSearchRows + 500)
        #expect(found.hidden == 500)
        let listed = found.branches[ObjectIdentifier(root)] ?? []
        #expect(listed.count == ScanController.maxSearchRows)
        #expect(listed.map(\.sizeOnDisk).min() == 501)
    }

    @Test func aCancelledSearchSaysNothing() async {
        let root = flat("n", count: 20_000)
        let walk = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return ScanController.matches(for: "n", in: root) == nil
        }
        walk.cancel()
        #expect(await walk.value)
    }

    // MARK: What is on screen meanwhile

    /// Nothing found is said, and only once the walk is over.
    @Test func anEmptyResultIsAnAnswer() async throws {
        let (c, root) = try await scanned(["alpha/x/f.dat": 4096, "beta/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        let before = names(c.visibleRows())

        c.setSearch("alp")
        #expect(names(c.visibleRows()) == before, "the previous rows stay until the search ends")
        #expect(!c.searchFoundNothing)
        await waitOnMain { !c.searchInProgress }
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "alpha"])

        c.setSearch("nowhere")
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "alpha"])
        #expect(!c.searchFoundNothing)
        await waitOnMain { !c.searchInProgress }
        #expect(c.visibleRows().isEmpty)
        #expect(c.searchFoundNothing)

        c.setSearch("")
        #expect(!c.searchFoundNothing)
        #expect(names(c.visibleRows()) == before)
        #expect(c.searchMatchIDs.isEmpty)
    }

    /// Results follow the tree: what appears is found, what goes is no longer listed.
    @Test func resultsFollowTheTree() async throws {
        let (c, root) = try await scanned(["a/cache1/f.dat": 4096, "b/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        await search(c, "cache")
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "a", "cache1"])

        try LiveRefreshTests.write(["b/cache2/f.dat": 1 << 20], in: root)
        let b = try #require(NavigationTests.child(c.root!, "b"))
        #expect(await c.restatDirectory(b))
        await waitOnMain { names(c.visibleRows()).contains("cache2") }
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "b", "cache2", "a", "cache1"])

        let a = try #require(NavigationTests.child(c.root!, "a"))
        #expect(await c.remove(directory: a, permanently: true))
        #expect(!names(c.visibleRows()).contains("cache1"), "not even before the search has run again")
    }

    @Test func leavingTheScanClearsTheSearch() async throws {
        let (c, root) = try await scanned(["a/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        await search(c, "a")
        c.goHome()
        #expect(c.searchQuery.isEmpty && c.searchMatchIDs.isEmpty && !c.searchInProgress)
    }

    // MARK: Long folders

    private let many = ScanController.maxRowsPerFolder

    /// What a folder holds beyond the rows it is given is counted, never dropped
    /// in silence; the files that take no space aren't worth a word.
    @Test func aLongFolderSaysWhatItLeavesOut() async throws {
        let (c, root) = try await scanned(
            Dictionary(uniqueKeysWithValues: (0..<(many + 7)).map { ("f\($0).dat", 4096) } + [("empty.lock", 0)]))
        defer { try? FileManager.default.removeItem(at: root) }
        await waitOnMain { c.visibleRows().count > 1 }
        let rows = c.visibleRows()
        #expect(rows.count == 1 + many + 1)
        guard case .note(let text, let bytes)? = rows.last?.kind else { Issue.record("no last row"); return }
        #expect(text == "8 more files")
        #expect(bytes == Int64(7 * 4096))
        #expect(c.deletionTarget(for: rows.last!) == nil)

        // The last row is no item: selecting it alone selects nothing.
        c.setListSelection([], primary: rows.last)
        #expect(c.selectedRowIDs.isEmpty)
    }

    @Test func aShortFolderSaysNothing() async throws {
        let (c, root) = try await scanned(["f.dat": 4096, "empty.lock": 0, "d/g.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        await waitOnMain { c.visibleRows().count == 3 }
        #expect(Set(names(c.visibleRows())) == [root.lastPathComponent, "f.dat", "d"])
    }

    /// Too small to be listed among the biggest, but revealed from a map or open.
    @Test func aRevealedFolderIsAlwaysListed() async throws {
        var files = Dictionary(uniqueKeysWithValues: (0..<(many + 5)).map { ("d\($0)/f.dat", 8192) })
        files["tiny/f.dat"] = 1
        let (c, root) = try await scanned(files)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(c.visibleRows().count == 1 + many + 1)
        #expect(!names(c.visibleRows()).contains("tiny"))
        let tiny = try #require(NavigationTests.child(c.root!, "tiny"))
        c.reveal(tiny)
        #expect(names(c.visibleRows()).contains("tiny"))
        #expect(names(c.visibleRows()).last == "(5 more folders)")
    }

    // MARK: Order

    /// Rows don't move under the pointer…
    @Test func rowsStayWhileTheOutlineIsInUse() async throws {
        let (c, root) = try await scanned(["a/f.dat": 1 << 20, "b/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        c.listUseDelay = .seconds(600)
        try await growB(c, root)
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "a", "b"])
    }

    /// …and are put in order once the outline has been left alone, without waiting
    /// for the disk to change again.
    @Test func rowsAreOrderedOnceTheOutlineIsLeftAlone() async throws {
        let (c, root) = try await scanned(["a/f.dat": 1 << 20, "b/f.dat": 4096])
        defer { try? FileManager.default.removeItem(at: root) }
        c.listUseDelay = .milliseconds(300)
        try await growB(c, root)
        await waitOnMain { names(c.visibleRows()) == [root.lastPathComponent, "b", "a"] }
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "b", "a"])
    }

    private func growB(_ c: ScanController, _ root: URL) async throws {
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "a", "b"])
        try LiveRefreshTests.write(["b/f.dat": 2 << 20], in: root)
        c.noteListUse()
        #expect(await c.restatDirectory(try #require(NavigationTests.child(c.root!, "b"))))
    }

    /// What is gone goes at once, in use or not.
    @Test func whatIsGoneLeavesTheOutlineAtOnce() async throws {
        let (c, root) = try await scanned(["a/f.dat": 1 << 20, "b/f.dat": 4096, "c/f.dat": 1024])
        defer { try? FileManager.default.removeItem(at: root) }
        _ = c.visibleRows()
        c.noteListUse()
        #expect(await c.remove(directory: try #require(NavigationTests.child(c.root!, "a")), permanently: true))
        #expect(names(c.visibleRows()) == [root.lastPathComponent, "b", "c"])
    }
}
