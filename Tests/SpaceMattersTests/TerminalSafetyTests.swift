import Testing
import Foundation
@testable import SpaceMatters

/// What stands between a keystroke in `--tui` and a deletion: a question that is
/// on screen, whole, before it takes an answer; a highlight that stays on what
/// it was put on while the disk changes under it; and names shown as they are.
@Suite struct TerminalSafetyTests {

    // MARK: Fixtures

    /// A folder with its totals settled from what is in it.
    private func folder(_ name: String, in parent: FSNode? = nil, bytes: Int64 = 0,
                        _ children: (FSNode) -> [FSNode] = { _ in [] }) -> FSNode {
        let node = FSNode(name: name, parent: parent)
        let inside = children(node)
        let files: Int64 = bytes > 0 ? 1 : 0
        node.finishScan(children: inside, filesLogical: bytes, filesPhysical: bytes, fileCount: files)
        node.aggPhysical.store(bytes + inside.reduce(0) { $0 + $1.sizeOnDisk }, ordering: .relaxed)
        node.fileCount.store(files + inside.reduce(0) { $0 + $1.fileCount.load(ordering: .relaxed) },
                             ordering: .relaxed)
        return node
    }

    /// `root` ⊃ `a` (500) ⊃ `inner` (200), `b` (400), `c` (300), `d` (200)
    private func tree(_ sizes: [(String, Int64)] = [("b", 400), ("c", 300), ("d", 200)]) -> FSNode {
        folder("root") { root in
            [folder("a", in: root, bytes: 300) { [folder("inner", in: $0, bytes: 200)] }]
                + sizes.map { folder($0.0, in: root, bytes: $0.1) }
        }
    }

    private func browse(_ tree: FSNode, rootPath: String = "/scan") -> (TUIApp, FakeHost) {
        let host = FakeHost()
        host.tree = tree
        host.rootPath = rootPath
        let app = TUIApp(host: host)
        app.open(path: rootPath)
        app.refresh()
        _ = app.render(width: 100, height: 24)
        return (app, host)
    }

    /// Keys one at a time, each followed by the frame the user sees next.
    private func press(_ app: TUIApp, _ keys: [TerminalKey], width: Int = 100, height: Int = 24) {
        for key in keys {
            _ = app.apply(key)
            app.refresh()
            _ = app.render(width: width, height: height)
        }
    }

    private func plain(_ frame: [String]) -> [String] {
        frame.map { $0.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[mK]", with: "", options: .regularExpression) }
    }

    private func text(_ frame: [String]) -> String { plain(frame).joined(separator: "\n") }

    /// What is written on the frame, put back together across line breaks.
    private func unwrapped(_ frame: [String]) -> String {
        plain(frame).joined().filter { !" │┌┐└┘─".contains($0) }
    }

    private func highlighted(_ app: TUIApp) -> String? {
        app.render(width: 100, height: 24).first { $0.contains("\u{1B}[7m") }
            .map { plain([$0])[0].trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.split(separator: " ").last.map(String.init) }
    }

    private func question(_ app: TUIApp) -> TUIApp.Confirm? {
        if case .confirm(let question)? = app.overlay { return question }
        return nil
    }

    // MARK: Questions

    /// At every size: either the whole question is on screen and `y` answers
    /// it, or it was refused in so many words and `y` does nothing.
    @Test(arguments: [8, 20, 24, 40, 61, 80, 140])
    func aQuestionIsShownWholeOrNotAskedAtAll(width: Int) {
        let base = "/Users/someone/Library/Containers/com.example.application/Data/Library/Caches"
        for height in 1...26 {
            let (app, host) = browse(tree(), rootPath: base)
            press(app, [.char("D")], width: width, height: height)
            let frame = app.render(width: width, height: height)
            #expect(plain(frame).allSatisfy { TextCell.width($0) <= width })
            if app.isConfirming {
                let shown = unwrapped(frame)
                #expect(shown.contains("Deleteapermanently?"), "\(width)×\(height)")
                #expect(shown.contains("500Bondisk"), "\(width)×\(height)")
                #expect(shown.contains(base + "/a"), "\(width)×\(height)")
                #expect(shown.contains("Pressytodelete,esctocancel."), "\(width)×\(height)")
            } else {
                #expect(width * height < 500, "refused at \(width)×\(height), where there is room")
            }
            let asked = app.isConfirming
            press(app, [.char("y")], width: width, height: height)
            #expect(host.deletions.map(\.path) == (asked ? [base + "/a"] : []), "\(width)×\(height)")
        }
    }

    @Test func aQuestionThatDoesNotFitSaysSo() {
        let (app, host) = browse(tree())
        press(app, [.char("D")], width: 80, height: 3)
        #expect(!app.isConfirming)
        #expect(text(app.render(width: 80, height: 3)).contains("too small"))
        press(app, [.char("y")], width: 80, height: 3)
        #expect(host.deletions.isEmpty)
    }

    @Test func aQuestionTheWindowShrankUnderIsWithdrawn() {
        let (app, host) = browse(tree())
        press(app, [.char("D")])
        #expect(app.isConfirming)
        _ = app.render(width: 80, height: 3)
        #expect(!app.isConfirming)
        press(app, [.char("y")])
        #expect(host.deletions.isEmpty)
    }

    /// Eight hundred characters of path: it used to leave the frame, and the
    /// screen, while the answer still counted.
    @Test func aVeryLongPathIsWrittenOutInFull() {
        let base = "/" + (1...16).map { "a-fairly-long-folder-name-in-a-deep-project-\($0)" }.joined(separator: "/")
        let (app, _) = browse(tree(), rootPath: base)
        press(app, [.char("D")], width: 80, height: 24)
        #expect(app.isConfirming)
        #expect(unwrapped(app.render(width: 80, height: 24)).contains(base + "/a"))
    }

    private func cleanupRow(_ id: String, paths: [String], regenerable: Bool = true) -> TUICleanupRow {
        TUICleanupRow(id: id, name: id, category: "Test", note: "", paths: paths, nativeLabel: nil,
                      regenerable: regenerable, size: .sized(1 << 20), selected: true)
    }

    @Test func emptyingNamesWhereAndWhatDoesNotComeBack() {
        let host = FakeHost()
        host.cleanup = TUICleanupState(phase: .ready, rows: [
            cleanupRow("npm", paths: ["/Users/me/.npm/_cacache", "/Users/me/.npm/_logs"]),
            cleanupRow("Old archives", paths: ["/Users/me/Library/Archives"], regenerable: false)])
        let app = TUIApp(host: host)
        app.start(.cleanup)
        app.refresh()
        press(app, [.enter])
        let frame = text(app.render(width: 100, height: 24))
        #expect(frame.contains("/Users/me/.npm/_cacache"))
        #expect(frame.contains("/Users/me/.npm/_logs"))
        #expect(frame.contains("/Users/me/Library/Archives"))
        #expect(unwrapped(app.render(width: 100, height: 24))
            .contains("NOTregenerable,thesebytesdonotcomeback:Oldarchives"))
    }

    /// Too many locations for the screen: the list scrolls, its count is there,
    /// and what the answer rests on never leaves.
    @Test func aLongListOfLocationsScrollsUnderTheQuestion() {
        let host = FakeHost()
        host.cleanup = TUICleanupState(phase: .ready, rows: [
            cleanupRow("builds", paths: (1...200).map { "/work/project-\($0)/build" })])
        let app = TUIApp(host: host)
        app.start(.cleanup)
        app.refresh()
        press(app, [.enter], width: 80, height: 24)
        var frame = text(app.render(width: 80, height: 24))
        #expect(frame.contains("/work/project-1/build"))
        #expect(!frame.contains("/work/project-40/build"))
        #expect(frame.contains("of 42"))

        // A wheel sends several arrows at once: that is no answer, and no burst.
        #expect(app.apply(batch: [.down, .down, .down]) == .keepGoing)
        press(app, Array(repeating: .pageDown, count: 20), width: 80, height: 24)
        frame = text(app.render(width: 80, height: 24))
        #expect(frame.contains("/work/project-40/build"))
        #expect(frame.contains("and 160 more locations"))
        #expect(frame.contains("1 target"))
        #expect(frame.contains("Press y to empty them"))
        press(app, [.up], width: 80, height: 24) // from the end, not from beyond it
        #expect(!text(app.render(width: 80, height: 24)).contains("more locations"))
        press(app, [.char("y")], width: 80, height: 24)
        #expect(host.cleaned == 1)
    }

    @Test func aTargetThatIsGoneIsNotAskedAbout() {
        let (app, host) = browse(tree())
        host.gone = ["/scan/a"]
        press(app, [.char("d")])
        #expect(!app.isConfirming)
        #expect(text(app.render(width: 100, height: 24)).contains("a is not where the scan found it any more"))
    }

    // MARK: The highlight

    @Test func theHighlightStaysPutThroughANote() {
        let (app, host) = browse(tree())
        press(app, [.down, .down])
        #expect(highlighted(app) == "c/")
        host.notes.append("Copied a briefing")
        app.refresh()
        #expect(highlighted(app) == "c/")
        press(app, [.char("d")])
        #expect(question(app)?.facts.last == .path("/scan/c"))
    }

    /// The row that took its place, or the last one — never back to the top,
    /// where the next `d` would be about the biggest folder there is.
    @Test func afterADeletionTheHighlightGoesToTheNextRow() {
        let root = tree()
        let (app, host) = browse(root)
        press(app, [.down])
        #expect(highlighted(app) == "b/")
        root.removeChild(root.children.first { $0.name == "b" }!)
        host.notes.append("Deleted — b")
        app.refresh()
        #expect(highlighted(app) == "c/")
        press(app, [.char("d")])
        #expect(question(app)?.facts.last == .path("/scan/c"))
        press(app, [.escape, .end])
        #expect(highlighted(app) == "d/")
        root.removeChild(root.children.first { $0.name == "d" }!)
        host.notes.append("Deleted — d")
        app.refresh()
        #expect(highlighted(app) == "c/")
    }

    /// A re-read replaces the folders by new objects: the screen must show
    /// those, and the highlight stay on the same name.
    @Test func aFolderReadAgainIsShownWithItsNewContents() {
        let root = tree()
        let (app, host) = browse(root)
        press(app, [.enter, .down])
        #expect(highlighted(app) == "inner/")
        root.removeChild(root.children.first { $0.name == "a" }!)
        root.appendChild(folder("a", in: root) { [folder("fresh", in: $0, bytes: 900), folder("inner", in: $0, bytes: 70)] })
        host.treeVersion += 1
        app.refresh()
        let frame = text(app.render(width: 100, height: 24))
        #expect(frame.contains("/scan/a"))
        #expect(frame.contains("fresh/"))
        #expect(highlighted(app) == "inner/")
    }

    @Test func aFolderDeletedUnderTheBrowserLeadsBackUpAndSaysSo() {
        let root = tree()
        let (app, _) = browse(root)
        press(app, [.enter])
        root.removeChild(root.children.first { $0.name == "a" }!)
        app.refresh()
        let frame = text(app.render(width: 100, height: 24))
        #expect(frame.contains("/scan/a is no longer there"))
        #expect(!frame.contains("inner/"))
        #expect(highlighted(app) == "b/")
    }

    /// While the files are listed again, the row standing in for them all holds
    /// the highlight: a `d` meant for one of them must not reach a folder.
    @Test func aFileKeepsTheHighlightWhileItsFolderIsListedAgain() {
        let root = folder("root", bytes: 1000) { [folder("big", in: $0, bytes: 5000)] }
        let host = FakeHost()
        host.tree = root
        host.files = [TUIFile(name: "one.bin", bytes: 600, apparent: 600),
                      TUIFile(name: "two.bin", bytes: 400, apparent: 400)]
        let app = TUIApp(host: host)
        app.open(path: "/scan")
        app.refresh()
        _ = app.render(width: 100, height: 24)
        press(app, [.down, .down])
        #expect(highlighted(app) == "two.bin")

        let listed = host.files
        host.files = []
        root.finishScan(children: root.children, filesLogical: 1100, filesPhysical: 1100, fileCount: 3)
        app.refresh()
        #expect(highlighted(app) == "here]")
        press(app, [.char("d")])
        #expect(!app.isConfirming)
        host.files = listed
        app.refresh()
        #expect(highlighted(app) == "two.bin")
    }

    // MARK: Results

    @Test func resultsFollowFoldersThatAreReadAgain() {
        let host = FakeHost()
        host.tree = tree()
        let app = TUIApp(host: host)
        app.open(path: "/scan")
        app.refresh()
        press(app, [.char("T")])
        #expect(text(app.render(width: 100, height: 24)).contains("/scan/a/inner"))
        // Every folder is another object now, and the ones on screen have lost
        // their ancestors for good.
        host.tree = tree([("b", 7000), ("c", 300)])
        host.treeVersion += 1
        app.refresh()
        let frame = text(app.render(width: 100, height: 24))
        #expect(frame.contains(Format.bytes(7000)))
        #expect(!frame.contains("/scan/d"))
        press(app, [.char("i")])
        press(app, [.escape, .enter])
        #expect(app.route == .browser)
    }

    @Test func theHighlightedResultStaysHighlighted() {
        let root = tree()
        let (app, host) = browse(root)
        press(app, [.char("T"), .down, .down]) // a, b, c, …
        #expect(highlighted(app) == "/scan/c")
        root.removeChild(root.children.first { $0.name == "b" }!)
        host.treeVersion += 1
        app.refresh()
        #expect(highlighted(app) == "/scan/c")
        press(app, [.char("d")])
        #expect(question(app)?.facts.last == .path("/scan/c"))
    }

    // MARK: A scan that failed

    @Test func aFailedScanIsToldOnceAndLeadsBackHome() {
        let host = FakeHost()
        host.tree = FSNode(name: "root", parent: nil)
        host.phase = .failed
        host.failure = "ssh: connect to host example port 22:\nNo route to host"
        let app = TUIApp(host: host)
        app.open(path: "/scan")
        app.refresh()
        #expect(text(app.render(width: 100, height: 24)).contains("No route to host"))
        press(app, [.escape])
        #expect(app.overlay == nil)
        #expect(app.route == .home)
        #expect(host.wentHome == 1)
    }

    @Test func aScanThatFailedHalfWayCanStillBeBrowsed() {
        let host = FakeHost()
        host.tree = tree()
        host.phase = .failed
        host.failure = "The connection was lost"
        let app = TUIApp(host: host)
        app.open(path: "/scan")
        app.refresh()
        press(app, [.escape])
        #expect(app.overlay == nil)
        press(app, [.down])
        #expect(app.overlay == nil)
        #expect(highlighted(app) == "b/")
        // Another attempt that fails is another thing to say.
        press(app, [.char("R")])
        guard case .failure? = app.overlay else { Issue.record("the second failure went untold"); return }
    }

    // MARK: Text that is not ours

    @Test func nothingFromOutsideReachesTheTerminalRaw() {
        let hostile = "one\u{1B}]52;c;cm0=\u{07}\ntwo\u{9B}2Jthree"
        func check(_ app: TUIApp, _ what: String) {
            for line in plain(app.render(width: 120, height: 24)) {
                #expect(!line.unicodeScalars.contains { $0.properties.generalCategory == .control }, "\(what): \(line)")
            }
        }
        let (app, host) = browse(tree())
        host.busy = hostile
        host.notes = [hostile]
        app.refresh()
        check(app, "header and footer")
        #expect(text(app.render(width: 120, height: 24)).contains("one\\u{1B}]52;c;cm0=\\u{7} · two"))

        host.phase = .failed
        host.failure = hostile
        app.refresh()
        check(app, "failure")

        host.busy = nil
        host.cleanup = TUICleanupState(phase: .ready, rows: [cleanupRow(hostile, paths: ["/tmp/" + hostile])],
                                       issues: [hostile])
        let cleanup = TUIApp(host: host)
        cleanup.start(.cleanup)
        cleanup.refresh()
        check(cleanup, "cleanup")
        press(cleanup, [.enter])
        #expect(cleanup.isConfirming)
        check(cleanup, "cleanup question")

        host.table = TUITable(title: hostile, subtitle: hostile, columns: [.init(title: "name", width: 0)],
                              rows: [.init(cells: [hostile], fraction: nil)], footnote: hostile)
        let table = TUIApp(host: host)
        table.start(.kubernetes("dev"))
        table.refresh()
        check(table, "table")
    }

    /// Two folders whose names differ by something no terminal draws are two
    /// names on screen, and a name written backwards is not read as another.
    @Test func whatATerminalDoesNotShowIsWrittenOut() {
        #expect(TextCell.sanitize("photos\u{200B}") == "photos\\u{200B}")
        #expect(TextCell.sanitize("invoice\u{202E}gpj.app") == "invoice\\u{202E}gpj.app")
        #expect(TextCell.sanitize("a\u{AD}b\u{E0041}") == "a\\u{AD}b\\u{E0041}")
        #expect(TextCell.sanitize("line\u{2028}break\tand tab") == "line\\u{2028}break\\u{9}and tab")
        // What is part of a visible character stays in it.
        #expect(TextCell.sanitize("👩‍💻 ❤️ café e\u{301} हिन्दी 한국어") == "👩‍💻 ❤️ café e\u{301} हिन्दी 한국어")
        #expect(TextCell.sanitize("a\u{200D}b") == "a\\u{200D}b")
    }

    /// ASCII mode swaps the characters the interface is drawn with. In a name,
    /// the swap would be the name of another file.
    @Test func asciiModeNeverTurnsANameIntoAnother() {
        let dash = TextCell.sanitize("Report – 2024", ascii: true)
        #expect(dash == "Report \\u{2013} 2024")
        #expect(Glyphs.asciify(dash, ascii: true) == dash)
        #expect(TextCell.sanitize("Report - 2024", ascii: true) == "Report - 2024")
        #expect(TextCell.sanitize("日本語-café.txt", ascii: true) == "日本語-café.txt")
        #expect(TextCell.sanitize("Report – 2024", ascii: false) == "Report – 2024")
    }

    /// Counted as terminals draw them. Too few cells, and the line runs past
    /// the edge; they are written with the scalars because fonts hide them.
    @Test(arguments: [
        ("\u{0915}\u{093F}", 2),            // Devanagari: the vowel sign has a cell
        ("\u{0E19}\u{0E33}", 2),            // Thai sara am
        ("\u{261D}\u{1F3FD}", 2),           // a hand and its skin tone
        ("\u{1112}\u{1161}\u{11AB}", 2),    // Hangul, decomposed as on old volumes
        ("e\u{301}", 1), ("日", 2), ("📦", 2), ("👩‍💻", 2), ("ａ", 2), ("ﬁ", 1),
    ])
    func widthsAreTheTerminalsOwn(text: String, cells: Int) {
        #expect(TextCell.width(text) == cells, "\(text.unicodeScalars.map { String($0.value, radix: 16) })")
    }

    @Test func aLongNoteIsReadableToTheEnd() {
        let (app, host) = browse(tree())
        host.notes = ["“a” could not be moved to the Trash because the volume it is on has none, and the disk is read-only."]
        app.refresh()
        #expect(text(app.render(width: 60, height: 24)).contains("read-only."))
    }

    // MARK: Menus and keys

    @Test func menuEntriesDoWhatTheirLabelsSay() {
        let (app, _) = browse(tree())
        press(app, [.char("m"), .char("t")])
        #expect(app.overlay == nil)
        #expect(text(app.render(width: 100, height: 24)).contains("whole scan — 1 types"))

        let host = FakeHost()
        host.sources = TUISources(contexts: [K8sContext(name: "dev", isCurrent: true)], loaded: true)
        let home = TUIApp(host: host)
        home.refresh()
        _ = home.render(width: 100, height: 24)
        press(home, [.end]) // the last source found, wherever the menu puts it
        press(home, [.char("m"), .enter])
        #expect(home.route != .home)
    }

    /// Fourteen entries on a twelve-line terminal: the list scrolls with the
    /// highlight, instead of the whole menu being left out.
    @Test func aMenuTallerThanTheTerminalScrolls() {
        let (app, host) = browse(tree())
        press(app, [.char("m")], height: 12)
        var frame = text(app.render(width: 100, height: 12))
        #expect(frame.contains("What is a?"))
        #expect(!frame.contains("Back to the home menu"))
        press(app, Array(repeating: .down, count: 20), height: 12)
        frame = text(app.render(width: 100, height: 12))
        #expect(frame.contains("Back to the home menu"))
        press(app, [.up, .enter], height: 12)
        #expect(host.rescanned == ["*"])
    }

    @Test func rereadingAFolderNamesItByItsPath() {
        let (app, host) = browse(tree())
        press(app, [.enter, .char("r")])
        #expect(host.rescanned == ["/scan/a"])
        host.busy = "Moving something…"
        app.refresh()
        press(app, [.char("r")])
        #expect(host.rescanned == ["/scan/a"])
        #expect(text(app.render(width: 100, height: 24)).contains("Something is already running"))
    }

    @Test func aRefusedSuspendIsExplained() {
        let (app, _) = browse(tree())
        #expect(app.apply(batch: [.suspend]) == .suspend)
        app.cannotSuspend()
        #expect(text(app.render(width: 100, height: 24)).contains("Ctrl-Z ignored"))
    }
}
