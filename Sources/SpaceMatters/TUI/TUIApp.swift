import Foundation

/// The terminal UI, as one state machine over a [TUIHost](x-source-tag://TUIHost).
///
/// It owns the routing (home → browser → results, cleanup, read-only tables),
/// the chrome every screen shares (header, context line, footer) and the
/// overlays that make destructive work safe to do with a keystroke:
/// confirmations, the action menu, the help card.
///
/// Nothing here touches a file descriptor or a disk: keys go in, lines come
/// out, and everything that *acts* goes through the host. That is what lets
/// the whole interface — including "yes, delete it" — be tested as values.
///
/// - Tag: TUIApp
final class TUIApp {

    enum Route { case home, browser, results, cleanup, table }

    /// A modal drawn over the current screen. Keys go to it alone while it is
    /// up: a confirmation you can navigate behind is not a confirmation.
    enum Overlay {
        case help
        case menu(Menu)
        case confirm(Confirm)
        case prompt(Prompt)
        case note(title: String, lines: [Paragraph])
        /// Why the scan could not run. Closing it leads back to the menu when
        /// there is nothing behind it to browse.
        case failure([Paragraph])
    }

    /// Box text, wrapped when it is drawn: only then is the width known.
    enum Paragraph: Equatable {
        case prose(String)
        /// Broken anywhere rather than shortened.
        case path(String)
    }

    struct Menu {
        let title: String
        var items: [Item]
        var selected = 0

        struct Item {
            /// The key that also runs it from the screen below, shown as a hint.
            let key: String
            let label: String
            let request: TUIRequest
        }
    }

    struct Confirm {
        let title: String
        /// What the answer rests on: the size, the whole path. All of it is on
        /// screen, or the question is not asked.
        let facts: [Paragraph]
        /// What can be longer than any screen. It scrolls in the room left.
        var list: [Paragraph] = []
        /// Explanations: the first thing to go on a short terminal.
        var details: [Paragraph] = []
        /// Which key does what.
        let keys: String
        let danger: Bool
        /// Typed confirmation: `⏎` is enough for the reversible path (the
        /// Trash), `y` is required where nothing comes back.
        let requiresYes: Bool
        var scroll = 0
        let action: () -> Void
    }

    struct Prompt {
        let title: String
        let hint: String
        var value: String
        let submit: (String) -> Void
    }

    private let host: TUIHost
    private(set) var route: Route = .home
    private(set) var overlay: Overlay?
    /// The question now open has been drawn, whole. Until then no key answers it.
    private var questionShown = false
    /// How far its list can scroll, as of the last frame.
    private var questionScrollLimit = 0

    private var home = TUIHome()
    private var browser: TUIBrowser?
    private var results: TUIResults?
    private var cleanupScreen = TUICleanupScreen()
    private var tableScreen: TUITableScreen?

    /// Last sampled scan state — the frame loop reads it to decide how long
    /// to wait for the next key.
    private(set) var status = TUIStatus()
    /// Row the terminal should park its cursor on: the selected line. Screen
    /// readers and Zoom follow the cursor, and a hidden one left wherever the
    /// last write ended follows nothing.
    private(set) var cursorRow: Int?
    /// The last thing that happened, shown in the footer until the next key.
    private var note: String?
    private var tick = 0
    /// The current failure was already told: it is still the scan's state after
    /// the box is closed, and asking again every frame would never let go.
    private var failureShown = false
    /// The tree the search results were last matched against.
    private var resultsVersion: UInt64 = 0

    /// `loadSources: false` for `--tui <path>`: the menu is not shown, and the
    /// probes (`podman`, `kubectl`…) would hold the one job slot for nothing —
    /// refusing a delete meanwhile. They run the first time the menu is.
    init(host: TUIHost, loadSources: Bool = true) {
        self.host = host
        if loadSources { host.reloadSources() }
    }

    /// `--tui <path>`: skip the menu and start browsing that folder.
    func open(path: String) {
        start(.path(path))
    }

    // MARK: Frame

    /// Pull whatever the host has for us. Called once per frame, before
    /// `render` — the screens stay values, this is where they are refreshed.
    func refresh() {
        tick += 1
        status = host.status
        let jobNote = host.takeNote()
        if let jobNote { note = jobNote }
        if status.phase != .failed { failureShown = false }
        switch route {
        case .home:
            home.sources = host.sources
        case .browser:
            if let root = host.root {
                if browser?.root !== root || browser?.rootPath != status.rootPath { makeBrowser(root: root) }
                let before = browser?.currentPath
                browser?.refreshListing()
                if let before, before != browser?.currentPath, note == nil {
                    note = "\(before) is no longer there"
                }
            } else if status.phase == .idle {
                browser = nil
                goHome()
            }
            if status.phase == .failed, !failureShown, let failure = status.failure, overlay == nil {
                failureShown = true
                overlay = .failure([.prose(failure), .prose(""), .prose(
                    nothingWasRead ? "Any key goes back to the menu."
                                   : "Any key shows what was read before it stopped.")])
            }
        case .cleanup:
            cleanupScreen.state = host.cleanup
        case .table:
            if let kind = tableScreen?.kind { tableScreen?.table = host.table(kind) }
        case .results:
            // The folders in the list may have been removed or read again since
            // — by a job that just landed, or by the live watcher.
            if jobNote != nil || resultsVersion != status.treeVersion {
                resultsVersion = status.treeVersion
                results?.follow(host.root, rootPath: status.rootPath)
            }
        }
    }

    private var nothingWasRead: Bool { status.files == 0 && host.root?.children.isEmpty ?? true }

    private func makeBrowser(root: FSNode) {
        var browser = TUIBrowser(root: root, rootPath: status.rootPath)
        browser.filesProvider = { [host] path in host.files(in: path) }
        browser.refreshListing()
        self.browser = browser
    }

    // MARK: Keys

    /// What the frame loop does after a batch of keys.
    enum BatchOutcome: Equatable {
        case keepGoing
        case quit
        /// Ctrl-Z: give the terminal back and stop.
        case suspend
        /// A confirmation is now on screen. The rest of the batch was dropped,
        /// and the terminal's input queue must be flushed once the question is
        /// drawn: nothing read before it was visible may answer it.
        case awaitAnswer
    }

    /// True while a confirmation is waiting for its answer.
    var isConfirming: Bool {
        if case .confirm = overlay { return true }
        return false
    }

    /// One read's worth of keys — the frame loop's only way in.
    ///
    /// A confirmation is answered by a key pressed *after* reading it. Keys
    /// stop at the one that opens it: the rest of the read was typed ahead, or
    /// pasted, before the question existed (a pasted `Do you have a minute?⏎`
    /// is `D` then `y`, and deleted a folder for good). And while it is up, a
    /// read that brings more than one key is refused whole — a person answers
    /// with one key, a paste in a terminal without bracketed paste does not.
    func apply(batch keys: [TerminalKey]) -> BatchOutcome {
        // Scrolling the question's list is no answer, and a wheel sends its
        // arrows several at a time.
        if isConfirming, keys.count > 1, !keys.allSatisfy({ $0 == .up || $0 == .down }) {
            note = "Answer with a single key — that came in as a burst (a paste?)"
            return .awaitAnswer
        }
        for key in keys {
            if key == .suspend { return .suspend }
            guard apply(key) else { return .quit }
            if wantsToQuit { return .quit }
            if isConfirming, !questionShown { return .awaitAnswer }
        }
        return .keepGoing
    }

    /// Applies one key. `false` when the app should close.
    func apply(_ key: TerminalKey) -> Bool {
        note = nil
        if key == .interrupt { return confirmQuitIfBusy() }
        if key == .suspend { return true } // the frame loop's to act on
        if case .paste(let text) = key {
            // Only a text field takes a paste. Anywhere else it is dropped
            // whole: its letters are commands there.
            if case .prompt(var prompt) = overlay {
                prompt.value += Self.pastable(text)
                overlay = .prompt(prompt)
            } else {
                note = "Paste ignored — pasted text only goes into a text field"
            }
            return true
        }
        if overlay != nil { return applyInOverlay(key) }

        let request: TUIRequest
        switch route {
        case .home: request = home.apply(key)
        case .browser: request = browser?.apply(key) ?? .back
        case .results: request = results?.apply(key) ?? .back
        case .cleanup: request = cleanupScreen.apply(key)
        case .table: request = tableScreen?.apply(key) ?? .back
        }
        return handle(request)
    }

    private func applyInOverlay(_ key: TerminalKey) -> Bool {
        switch overlay {
        case .help, .note:
            overlay = nil
        case .failure:
            overlay = nil
            if nothingWasRead { closeScan() }
        case .menu(var menu):
            switch key {
            case .up, .char("k"): menu.selected = max(0, menu.selected - 1)
            case .down, .char("j"): menu.selected = min(menu.items.count - 1, menu.selected + 1)
            case .enter, .right, .char("l"):
                overlay = nil
                return handle(menu.items[menu.selected].request)
            case .escape, .char("q"), .char("m"), .left: overlay = nil
            case .char(let c):
                // The menu is also a key legend: typing the shortcut runs it.
                if let item = menu.items.first(where: { $0.key == (c == " " ? "space" : String(c)) }) {
                    overlay = nil
                    return handle(item.request)
                }
            default: break
            }
            if case .menu = overlay { overlay = .menu(menu) }
        case .confirm(var confirm):
            switch key {
            // An answer to a question nobody has seen yet is no answer.
            case .char("y") where questionShown, .char("Y") where questionShown:
                overlay = nil
                confirm.action()
            case .enter where questionShown && !confirm.requiresYes:
                overlay = nil
                confirm.action()
            case .up, .down, .pageUp, .pageDown, .char("k"), .char("j"):
                let page = key == .pageUp || key == .pageDown ? 5 : 1
                let delta = [.up, .pageUp, .char("k")].contains(key) ? -page : page
                confirm.scroll = min(max(0, confirm.scroll + delta), questionScrollLimit)
                overlay = .confirm(confirm)
            case .escape, .char("n"), .char("N"), .char("q"):
                overlay = nil
                note = "Cancelled — nothing was touched"
            default: break
            }
        case .prompt(var prompt):
            switch key {
            case .enter:
                overlay = nil
                let value = prompt.value.trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { prompt.submit(value) }
            case .escape: overlay = nil
            case .backspace:
                if !prompt.value.isEmpty { prompt.value.removeLast() }
                overlay = .prompt(prompt)
            case .char(let c):
                prompt.value.append(c)
                overlay = .prompt(prompt)
            default: break
            }
        case nil:
            break
        }
        return true
    }

    // MARK: Requests

    private func handle(_ request: TUIRequest) -> Bool {
        switch request {
        case .none:
            break

        case .quit:
            return confirmQuitIfBusy()

        case .back:
            switch route {
            case .home: return confirmQuitIfBusy()
            case .browser:
                confirmCloseScan()
            case .results:
                results = nil
                route = .browser
            case .cleanup, .table:
                goHome()
            }

        case .help:
            overlay = .help

        case .menu:
            overlay = .menu(menu(for: route))

        case .info(let target):
            overlay = .note(title: TextCell.sanitize(target.name), lines: describe(target))

        case .confirmDelete(let target, let permanently):
            confirmDelete(target, permanently: permanently)

        case .rescan(let path):
            guard status.canDelete else { return noteRefusal() }
            host.rescan(path)

        case .rescanAll:
            host.rescanAll()
            browser = nil
            failureShown = false
            note = "Rescanning…"

        case .cancelScan:
            host.cancelScan()

        case .copyBriefing:
            host.copyBriefing()

        case .reveal(let target):
            guard status.isHostScan else { return noteRefusal() }
            host.reveal(target.path)

        case .open(let target):
            guard status.isHostScan else { return noteRefusal() }
            host.open(target.path)

        case .goTo(let path):
            goTo(path)

        case .showTypes:
            browser?.openTypes()

        case .find:
            overlay = .prompt(Prompt(
                title: "Find folders by name",
                hint: "glob — node_modules, *.xcarchive, .venv",
                value: "",
                submit: { [weak self] pattern in self?.runFind(pattern) }))

        case .top:
            show(.top) { TreeQuery.top(of: $0, limit: 200) }

        case .aged:
            let days = 180.0
            show(.aged(days: days)) { TreeQuery.aged(in: $0, olderThanDays: days, minBytes: 10 << 20) }

        case .start(let source):
            start(source)

        case .promptPath:
            overlay = .prompt(Prompt(
                title: "Scan a path",
                hint: "absolute path, or ~ for your home folder",
                value: "",
                submit: { [weak self] path in self?.startPath(path) }))

        case .reloadSources:
            host.reloadSources()

        case .toggle(let id):
            host.toggleCleanup(id)

        case .toggleAll:
            host.toggleAllCleanup()

        case .confirmClean:
            confirmClean()

        case .reloadCleanup:
            host.loadCleanup()

        case .stopCleaning:
            host.stopCleaning()

        case .reloadTable:
            if let kind = tableScreen?.kind { host.loadTable(kind) }
        }
        return true
    }

    /// Route to a source and ask the host to begin. Internal rather than
    /// private so a test can land on a screen without replaying the menu.
    func start(_ source: TUISource) {
        switch source {
        case .cleanup:
            route = .cleanup
            cleanupScreen = TUICleanupScreen()
            host.loadCleanup()
        case .kubernetes(let context):
            tableScreen = TUITableScreen(kind: .kubernetes(context: context))
            route = .table
            host.start(source)
        case .containers(let id):
            tableScreen = TUITableScreen(kind: .containers(engineID: id))
            route = .table
            host.start(source)
        case .volume, .path, .vm:
            browser = nil
            results = nil
            failureShown = false
            route = .browser
            host.start(source)
        }
    }

    private func startPath(_ raw: String) {
        var path = raw
        if path == "~" { path = NSHomeDirectory() }
        if path.hasPrefix("~/") { path = NSHomeDirectory() + String(path.dropFirst(1)) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            note = "No folder at \(path)"
            return
        }
        start(.path(path))
    }

    private func runFind(_ pattern: String) {
        // A bare word means "a folder called that", which is what people type.
        let glob = pattern.contains("*") || pattern.contains("?") ? pattern : "*\(pattern)*"
        show(.find(pattern: glob)) { TreeQuery.find(in: $0, pattern: glob) }
    }

    /// Run a query over the folder being browsed and show what it found.
    private func show(_ kind: TUIResults.Kind, _ query: (FSNode) -> [FSNode]) {
        guard let scope = browser?.current, let path = browser?.currentPath else { return }
        let found = query(scope)
        let paths = Self.paths(of: found, under: scope, at: path)
        let hits = found.compactMap { node in
            paths[ObjectIdentifier(node)].map { TUIResults.Hit(node: node, path: $0) }
        }
        results = TUIResults(kind: kind, scope: path, hits: hits,
                             scanTotal: host.root?.sizeOnDisk ?? status.onDisk)
        resultsVersion = status.treeVersion
        route = .results
    }

    /// The path of each node, read on the way down from `folder`.
    ///
    /// Not by climbing from each node: the live watcher may drop a folder between
    /// the query and this line, and from then on it leads nowhere. One that is not
    /// found any more has no path, and no row.
    private static func paths(of nodes: [FSNode], under folder: FSNode, at path: String) -> [ObjectIdentifier: String] {
        var wanted = Set(nodes.map(ObjectIdentifier.init))
        var paths: [ObjectIdentifier: String] = [:]
        var names: [String] = []
        func walk(_ node: FSNode) {
            for child in node.children where !wanted.isEmpty {
                names.append(child.name)
                if wanted.remove(ObjectIdentifier(child)) != nil {
                    paths[ObjectIdentifier(child)] = TUIBrowser.path(names.joined(separator: "/"), in: path)
                }
                walk(child)
                names.removeLast()
            }
        }
        walk(folder)
        return paths
    }

    /// Walk the browser to a folder found elsewhere (a search hit).
    private func goTo(_ path: String) {
        if let root = host.root, browser?.root !== root { makeBrowser(root: root) }
        guard host.root != nil, browser?.walk(to: path) == true else {
            note = "That folder is no longer in the scan"
            return
        }
        browser?.refreshListing()
        results = nil
        route = .browser
    }

    // MARK: Destructive paths

    private func confirmDelete(_ target: TUITarget, permanently: Bool) {
        guard status.isHostScan else {
            note = "This scan is read-only — its paths are not this machine's"
            return
        }
        guard !status.isScanning else {
            note = "Wait for the scan to finish — the tree is still being written"
            return
        }
        guard status.busy == nil else {
            note = "Something is already running"
            return
        }
        guard target.path != status.rootPath else {
            note = "That is the root of the scan — pick something inside it"
            return
        }
        let name = TextCell.sanitize(target.name)
        // Resolved now: what the question names is what the answer removes.
        guard let victim = host.deletion(of: target) else {
            note = "\(name) is not where the scan found it any more — r reads this folder again"
            return
        }
        // A folder the scanner never read has no size: its 0 B means "unknown",
        // and a prompt saying "0 B on disk" reads as "it is empty".
        var neverRead = false
        if case .folder(let node, _) = target { neverRead = node.isUnreadable || !node.isScanned }
        if neverRead && permanently {
            note = "\(name) was never read, so its size is unknown — re-read it (r), "
                + "or send it to the Trash (d)"
            return
        }

        let size: String
        if neverRead {
            size = "Size unknown — this folder was never read"
        } else if status.phase == .cancelled, victim.isDirectory {
            size = "At least \(Format.bytes(victim.bytes)) on disk — the scan was stopped before the end"
        } else {
            size = "\(Format.bytes(victim.bytes)) on disk"
        }
        ask(Confirm(
            title: permanently ? "Delete \(name) permanently?" : "Move \(name) to the Trash?",
            // The whole path: the start of it is what tells two `node_modules` apart.
            facts: [.prose(size), .path(victim.path)],
            details: [.prose(permanently
                ? "Deleted for good. There is no Trash to fish it out of, and no undo."
                : "It goes to the Trash — put it back from Finder if you picked the wrong one.")],
            keys: permanently ? "Press y to delete, esc to cancel." : "Press ⏎ to move it, esc to cancel.",
            danger: permanently,
            requiresYes: permanently,
            action: { [host] in host.delete(victim, permanently: permanently) }))
    }

    private func ask(_ question: Confirm) {
        overlay = .confirm(question)
        questionShown = false
        questionScrollLimit = 0
    }

    /// More locations than this, per target, are counted rather than listed: a
    /// discovered one can hold thousands of build folders.
    private static let listedPathsPerTarget = 40

    private func confirmClean() {
        guard status.busy == nil else {
            note = "Something is already running"
            return
        }
        let state = host.cleanup
        let picked = state.selected
        guard state.phase != .cleaning else {
            note = "Already emptying"
            return
        }
        guard !picked.isEmpty else {
            note = state.phase == .ready
                ? "Nothing picked — space ticks a row, a selects the regenerable ones"
                : "Still measuring — nothing picked yet"
            return
        }
        // What is ticked has to be measured; the rest of the list need not be.
        guard state.waitsFor == nil, picked.allSatisfy(\.isSelectable) else {
            note = (state.waitsFor ?? "Still measuring what is picked") + " — the sizes have to be real first"
            return
        }
        let targets = Format.plural(Int64(picked.count), "target")
        var facts: [Paragraph] = [
            .prose("\(Format.bytes(state.totalSelected)) across \(targets)"),
            .prose("Deleted for good: nothing goes through the Trash, and there is no undo."),
        ]
        let lost = picked.filter { !$0.regenerable }.map { TextCell.visible($0.name) }
        if !lost.isEmpty {
            facts.append(.prose("NOT regenerable, these bytes do not come back: " + lost.joined(separator: ", ")))
        }
        var list: [Paragraph] = []
        for row in picked {
            let how = row.nativeLabel.map { ", by \($0)" } ?? ""
            list.append(.prose("· \(TextCell.visible(row.name)) — \(Format.bytes(row.bytes))\(how)"))
            list += row.paths.prefix(Self.listedPathsPerTarget).map { .path("  " + $0) }
            let unlisted = row.paths.count - Self.listedPathsPerTarget
            if unlisted > 0 { list.append(.prose("  and \(Format.plural(Int64(unlisted), "more location"))")) }
        }
        ask(Confirm(
            title: "Empty \(targets)?",
            facts: facts,
            list: list,
            keys: "Press y to empty them, esc to cancel.",
            danger: true,
            requiresYes: true,
            action: { [host] in host.cleanSelected() }))
    }

    /// One "up" too many at the root must not throw away a scan that took
    /// minutes — it is the most-used key, and the `h` of a paste.
    private func confirmCloseScan() {
        guard host.root != nil else {
            browser = nil
            goHome()
            return
        }
        let what = status.isScanning
            ? "The scan is still running — closing it stops it."
            : "Read in \(Format.seconds(status.elapsed)) — closing it means scanning again to come back."
        ask(Confirm(
            title: "Close this scan?",
            facts: [.path(status.rootPath), .prose(what)],
            keys: "Press ⏎ to close it, esc to stay.",
            danger: false,
            requiresYes: false,
            action: { [weak self] in self?.closeScan() }))
    }

    private func closeScan() {
        host.goHome()
        browser = nil
        goHome()
    }

    /// Back to the menu, with what it lists: `--tui <path>` skipped the probes.
    private func goHome() {
        route = .home
        if !host.sources.loaded { host.reloadSources() }
    }

    /// A paste, as a text field takes it: one line, no control characters.
    private static func pastable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) && $0 != "\u{FFFD}"
        }))
    }

    /// Quitting mid-job would stop a deletion halfway; say so and ask.
    private func confirmQuitIfBusy() -> Bool {
        guard let busy = status.busy else { return false }
        ask(Confirm(
            title: "Quit while this is running?",
            facts: [.prose(busy), .prose("Quitting now stops it where it stands.")],
            keys: "Press y to quit anyway, esc to stay.",
            danger: true,
            requiresYes: true,
            action: { [weak self] in self?.wantsToQuit = true }))
        return true
    }

    /// Set by the quit confirmation; the frame loop checks it.
    private(set) var wantsToQuit = false

    /// Ctrl-Z, where no shell would bring the app back.
    func cannotSuspend() {
        note = "No shell to come back from here — Ctrl-Z ignored, q quits"
    }

    private func noteRefusal() -> Bool {
        if !status.isHostScan {
            note = "This scan is read-only"
        } else {
            note = status.isScanning ? "Not while the scan is running" : "Something is already running"
        }
        return true
    }

    private func describe(_ target: TUITarget) -> [Paragraph] {
        var lines: [String] = []
        switch target {
        case .folder(let node, _):
            lines.append("\(Format.bytes(node.sizeOnDisk)) on disk")
            lines.append(Format.plural(node.fileCount.load(ordering: .relaxed), "file")
                         + " · " + Format.plural(Int64(node.childCount), "sub-folder"))
            if node.isUnreadable {
                lines.append("This folder could not be opened, so its size reads as 0 "
                             + "and is not one. If macOS privacy protection is why, Full "
                             + "Disk Access for the terminal this runs in would let the "
                             + "scanner in.")
            }
            if let written = node.newestWrite {
                lines.append("newest write \(Format.age(written))")
            } else if !status.isHostScan {
                lines.append("newest write unknown (streamed scan)")
            } else if !node.isUnreadable && node.fileCount.load(ordering: .relaxed) == 0 {
                lines.append("no files in here")
            }
            if let divergence = node.divergence { lines.append(divergence.summary) }
            if !node.isScanned { lines.append("still being read by the scanner") }
        case .file(let file, _):
            lines.append("\(Format.bytes(file.bytes)) on disk")
            if file.apparent != file.bytes {
                lines.append("\(Format.bytes(file.apparent)) apparent")
            }
            if let divergence = file.divergence { lines.append(divergence.summary) }
        }
        return lines.map(Paragraph.prose) + [.prose(""), .path(target.path)]
    }

    // MARK: Menu & help

    private func menu(for route: Route) -> Menu {
        switch route {
        case .home:
            return Menu(title: "SpaceMatters", items: [
                .init(key: "⏎", label: "Analyse what is selected", request: home.selectedRequest),
                .init(key: "/", label: "Scan a path…", request: .promptPath),
                .init(key: "", label: "Low-Hanging Fruits — safe cleanup", request: .start(.cleanup)),
                .init(key: "r", label: "Look for disks and machines again", request: .reloadSources),
                .init(key: "?", label: "Keys", request: .help),
                .init(key: "q", label: "Quit", request: .quit),
            ])
        case .browser:
            guard let current = browser?.current, let path = browser?.currentPath else {
                return Menu(title: "Browse", items: [.init(key: "q", label: "Back to the home menu", request: .back)])
            }
            let target = browser?.target
            let name = TextCell.sanitize(target?.name ?? "")
            var items: [Menu.Item] = [
                .init(key: "t", label: "File types across the whole scan", request: .showTypes),
                .init(key: "/", label: "Find folders by name…", request: .find),
                .init(key: "T", label: "Largest folders in here", request: .top),
                .init(key: "A", label: "Cold folders — untouched for 6 months", request: .aged),
                .init(key: "c", label: "Copy a briefing for an assistant", request: .copyBriefing),
            ]
            if let target {
                items.insert(.init(key: "i", label: "What is \(name)?", request: .info(target)), at: 0)
                items.append(.init(key: "o", label: "Reveal in Finder", request: .reveal(target)))
                items.append(.init(key: "d", label: "Move \(name) to the Trash",
                                   request: .confirmDelete(target, permanently: false)))
                items.append(.init(key: "D", label: "Delete \(name) permanently",
                                   request: .confirmDelete(target, permanently: true)))
            }
            items.append(.init(key: "r", label: "Re-read this folder from disk", request: .rescan(path)))
            items.append(.init(key: "R", label: "Rescan everything", request: .rescanAll))
            if status.isScanning { items.append(.init(key: "", label: "Stop the scan", request: .cancelScan)) }
            items.append(.init(key: "q", label: "Back to the home menu", request: .back))
            return Menu(title: TextCell.sanitize(current.name), items: items)
        case .results:
            var items: [Menu.Item] = []
            if let target = results?.target {
                let name = TextCell.sanitize(target.name)
                items.append(.init(key: "⏎", label: "Go to \(name)", request: .goTo(target.path)))
                items.append(.init(key: "i", label: "What is \(name)?", request: .info(target)))
                items.append(.init(key: "d", label: "Move \(name) to the Trash",
                                   request: .confirmDelete(target, permanently: false)))
            }
            items.append(.init(key: "esc", label: "Back to the browser", request: .back))
            return Menu(title: results?.title ?? "Results", items: items)
        case .cleanup:
            return Menu(title: "Low-Hanging Fruits", items: [
                .init(key: "space", label: "Pick the row under the cursor",
                      request: cleanupScreen.selected.map { .toggle($0.id) } ?? .none),
                .init(key: "a", label: "Pick every regenerable target", request: .toggleAll),
                .init(key: "⏎", label: "Empty what is picked", request: .confirmClean),
                .init(key: "r", label: "Measure again", request: .reloadCleanup),
                .init(key: "esc", label: "Back to the home menu", request: .back),
            ])
        case .table:
            return Menu(title: tableScreen?.title ?? "Table", items: [
                .init(key: "r", label: "Query again", request: .reloadTable),
                .init(key: "esc", label: "Back to the home menu", request: .back),
            ])
        }
    }

    private var helpLines: [String] {
        var lines = [
            "MOVE      ↑↓ / j k · PgUp PgDn · g G (top, bottom)",
            "OPEN      → or ⏎ · ← or ⌫ goes back up",
            "",
        ]
        switch route {
        case .browser:
            lines += [
                "LOOK      t file types · i what is this · s change sort",
                "FIND      / by name · T largest · A cold (6 months+)",
                "DELETE    d to the Trash · D permanently (asks first)",
                "REFRESH   r re-read this folder · R rescan everything",
                "SHARE     c copy a briefing for an assistant",
                "FINDER    o reveal · e open",
            ]
        case .results:
            lines += [
                "⏎         go to that folder in the browser",
                "d / D     Trash it · delete it permanently",
                "i         size, age and full path",
            ]
        case .cleanup:
            lines += [
                "space     tick the target under the cursor",
                "a         tick every regenerable target",
                "⏎ or c    empty what is ticked (asks first)",
                "r         measure everything again",
                "s         stop while it is emptying — what is gone stays gone",
            ]
        case .home:
            lines += [
                "⏎         analyse the selected disk, VM or context",
                "/         type a path to scan",
                "r         look for disks and machines again",
            ]
        case .table:
            lines += ["r         run the query again"]
        }
        lines += ["", "m         the action menu · q back · Ctrl-C quit"]
        return lines
    }

    // MARK: Rendering

    func render(width: Int, height: Int) -> [String] {
        let width = max(width, 1)
        let height = max(height, 1)
        if case .confirm(let question) = overlay {
            questionShown = layout(question, width: width, height: height) != nil
            if !questionShown {
                overlay = nil
                note = "This terminal is too small to show the whole question — enlarge it and ask again"
            }
        }
        var lines = [header(width: width), contextLine(width: width)]
        let footer = self.footer(width: width, rows: max(1, min(3, height - 6)))
        let bodyHeight = max(0, height - 2 - footer.count)
        // A screen that returns more (or fewer) lines than it was given must
        // not push the footer off the terminal.
        var rendered = body(width: width, height: bodyHeight)
        rendered = Array(rendered.prefix(bodyHeight))
        lines += rendered + Array(repeating: "", count: bodyHeight - rendered.count)
        lines += footer
        lines = Array(lines.prefix(height))
        if let overlay { lines = draw(overlay, over: lines, width: width) }
        while lines.count < height { lines.append("") }
        // The selected row is the one drawn in reverse video, wherever it is —
        // a list row, or an entry in the menu on top of it.
        cursorRow = lines.firstIndex { $0.contains("\u{1B}[7m") }
        return Glyphs.ascii ? lines.map { Glyphs.asciify($0) } : lines
    }

    private func body(width: Int, height: Int) -> [String] {
        switch route {
        case .home: return home.body(width: width, height: height)
        case .browser:
            guard browser != nil else {
                return [Style.dim(TextCell.fit("  starting the scan…", width))]
                    + Array(repeating: "", count: max(0, height - 1))
            }
            return browser!.body(width: width, height: height, types: status.types)
        case .results:
            guard results != nil else { return Array(repeating: "", count: height) }
            return results!.body(width: width, height: height)
        case .cleanup: return cleanupScreen.body(width: width, height: height)
        case .table:
            guard tableScreen != nil else { return Array(repeating: "", count: height) }
            return tableScreen!.body(width: width, height: height)
        }
    }

    private func header(width: Int) -> String {
        let title = "SpaceMatters"
        var facts: String
        if let busy = status.busy {
            facts = "\(Style.spinner(tick)) \(busy)"
        } else {
            switch route {
            case .home:
                facts = "disks, machines and clusters on this Mac"
            case .cleanup, .table:
                facts = screenTitle
            case .browser, .results:
                let time = Format.seconds(status.elapsed)
                switch status.phase {
                case .scanning: facts = "scanning… \(time)"
                case .cancelled: facts = "stopped after \(time)"
                case .failed: facts = "failed after \(time)"
                case .idle, .ready: facts = "scanned in \(time)"
                }
                // The caveat comes *before* the counts, not after: on an 80
                // column terminal the tail is what gets cut, and "every total
                // here is a floor" is the line that must survive. Same wording
                // the MCP server carries, for the same reason.
                if status.skipped > 0 {
                    facts += " · \(Format.plural(status.skipped, "location")) unreadable — totals are a lower bound"
                }
                facts += " · \(Format.plural(status.files, "file")) · \(Format.plural(status.folders, "folder"))"
            }
        }
        guard width > TextCell.width(title) else { return Style.bold(TextCell.fit(title, width)) }
        return Style.bold(title) + TextCell.fit("  " + TextCell.oneLine(facts), width - TextCell.width(title))
    }

    private var screenTitle: String {
        switch route {
        case .home: return home.title
        case .browser: return browser?.title ?? "Browse"
        case .results: return results?.title ?? "Results"
        case .cleanup: return cleanupScreen.title
        case .table: return tableScreen?.title ?? ""
        }
    }

    private func contextLine(width: Int) -> String {
        switch route {
        case .home: return Style.dim(TextCell.fit(home.subtitle(width: width), width))
        case .browser:
            return browser.map { TextCell.fit($0.subtitle(width: width, typeCount: status.types.count), width) } ?? ""

        case .results: return results.map { TextCell.fit($0.subtitle(width: width), width) } ?? ""
        case .cleanup: return TextCell.fit(cleanupScreen.subtitle(width: width), width)
        case .table: return Style.dim(tableScreen.map { TextCell.fit($0.subtitle(width: width), width) } ?? "")
        }
    }

    /// The key legend, or the last note — over a few lines when it is long: the
    /// end of "could not be moved to the Trash: …" is the reason.
    private func footer(width: Int, rows: Int) -> [String] {
        if let note {
            var lines = TextCell.wrap("▸ " + TextCell.oneLine(note), width)
            if lines.count > rows {
                lines = Array(lines.prefix(rows))
                lines[rows - 1] += "…"
            }
            return lines.map { Style.yellow(TextCell.fit($0, width)) }
        }
        let hints: [String]
        switch route {
        case .home: hints = home.hints
        case .browser: hints = browser?.hints ?? []
        case .results: hints = results?.hints ?? []
        case .cleanup: hints = cleanupScreen.hints
        case .table: hints = tableScreen?.hints ?? []
        }
        return [Style.dim(TextCell.fit(hints.joined(separator: "   "), width))]
    }

    // MARK: Overlays

    /// Under ~24 cells a frame costs more room than it gives.
    private static let minimumFrameWidth = 24
    /// Comfortable to read; more only when that saves the frame.
    private static let proseWidth = 56

    private func draw(_ overlay: Overlay, over lines: [String], width: Int) -> [String] {
        let height = lines.count
        let widest = max(1, width - 6) // what fits inside a frame
        switch overlay {
        case .help:
            return draw(title: "Keys", helpLines.map(Paragraph.prose), over: lines, width: width)
        case .note(let title, let paragraphs):
            return draw(title: title, paragraphs, over: lines, width: width)
        case .failure(let paragraphs):
            return draw(title: "That scan could not run", paragraphs, over: lines, width: width)
        case .confirm(let question):
            // `render` has just closed the ones that do not fit.
            return layout(question, width: width, height: height).map { place($0, over: lines) } ?? lines
        case .menu(let menu):
            // Fitted here, before the selection style goes on: a styled string
            // cannot be cut afterwards without cutting an escape sequence.
            let framed = width >= Self.minimumFrameWidth && height >= 5
            let room = framed ? widest : width
            let shown = min(menu.items.count, max(1, height - (framed ? 3 : 1)))
            let first = min(max(0, menu.selected - shown / 2), menu.items.count - shown)
            var rows: [String] = []
            for index in first..<(first + shown) {
                let item = menu.items[index]
                let key = item.key.isEmpty ? "   " : TextCell.padRight(item.key, 3)
                let text = TextCell.fit(" \(key) \(TextCell.visible(item.label))", room)
                rows.append(index == menu.selected ? Style.reverse(text) : text)
            }
            let title = TextCell.visible(menu.title)
                + (shown < menu.items.count ? " (\(menu.selected + 1)/\(menu.items.count))" : "")
            return place(framed ? boxed(title: title, rows: rows, width: width, accent: Style.cyan)
                                : fullScreen([Style.bold(TextCell.fit(title, width))] + rows, height: height), over: lines)
        case .prompt(let prompt):
            let framed = width >= Self.minimumFrameWidth && height >= 6
            let room = framed ? widest : width
            // The end of it: that is where the typing happens.
            let field = "› " + TextCell.fitLeading(TextCell.visible(prompt.value) + "█", max(1, room - 2))
            let hints = [TextCell.fit(prompt.hint, room), TextCell.fit("⏎ go · esc cancel", room)]
            guard framed else {
                let rows = [Style.bold(TextCell.fit(prompt.title, width)), TextCell.fit(field, width)] + hints
                return place(fullScreen(rows, height: height), over: lines)
            }
            let rows = height > 8 ? ["", field, "", hints[0], "", hints[1]] : [field] + hints
            return place(boxed(title: prompt.title, rows: rows, width: width, accent: Style.cyan), over: lines)
        }
    }

    /// Something to read. Framed where it fits, over the whole screen where it
    /// does not — never left out, with the next key closing a box nobody saw.
    private func draw(title: String, _ paragraphs: [Paragraph], over lines: [String], width: Int) -> [String] {
        let widest = max(1, width - 6)
        if width >= Self.minimumFrameWidth {
            for columns in [min(Self.proseWidth, widest), widest] {
                let rows = wrapped(paragraphs, columns)
                if rows.count + 2 < lines.count {
                    return place(boxed(title: TextCell.oneLine(title), rows: rows, width: width, accent: Style.cyan), over: lines)
                }
            }
        }
        var rows = [Style.bold(TextCell.fit(TextCell.oneLine(title), width))]
            + wrapped(paragraphs, width).map { TextCell.fit($0, width) }
        if rows.count > lines.count, lines.count > 1 {
            rows = rows.prefix(lines.count - 1) + [Style.dim(TextCell.fit("… enlarge the terminal for the rest", width))]
        }
        return place(fullScreen(rows, height: lines.count), over: lines)
    }

    /// The question as this terminal can show it: explained and framed, then
    /// without the explanations, then over the whole screen. `nil` when even
    /// that would leave out part of what is being answered.
    private func layout(_ question: Confirm, width: Int, height: Int) -> [String]? {
        let accent = question.danger ? Style.boldRed : Style.yellow
        let widest = max(1, width - 6)
        let title = TextCell.oneLine(question.title)
        for (columns, framed, explained) in [(min(Self.proseWidth, widest), true, true), (widest, true, true),
                                             (widest, true, false), (width, false, false)] {
            if framed, width < Self.minimumFrameWidth { continue }
            // A name too long for the frame's top line is written out inside.
            let titled = framed && TextCell.width(title) + 2 <= widest
            let asked = titled ? [] : TextCell.wrap(title, columns)
            let facts = wrapped(question.facts, columns)
            let details = explained && !question.details.isEmpty ? [""] + wrapped(question.details, columns) : []
            let keys = (framed ? [""] : []) + TextCell.wrap(question.keys, columns)
            var rows = facts + details + keys
            guard (asked + rows).allSatisfy({ TextCell.width($0) <= columns }) else { continue }
            let room = (framed ? height - 3 : height) - asked.count - rows.count
            guard room >= 0 else { continue }

            if !question.list.isEmpty {
                let list = wrapped(question.list, columns)
                var shown = list
                questionScrollLimit = 0
                if list.count + 1 > room {
                    // Two lines go to the blank above and the count below.
                    guard room >= 5 else { continue }
                    questionScrollLimit = list.count - (room - 2)
                    let first = min(question.scroll, questionScrollLimit)
                    shown = Array(list[first..<(first + room - 2)])
                    shown.append(TextCell.fit("↑↓ lines \(first + 1)–\(first + room - 2) of \(list.count)", columns))
                }
                rows = facts + [""] + shown + details + keys
            }
            guard framed else { return fullScreen(asked.map(accent) + rows, height: height) }
            return boxed(title: titled ? title : "Confirm", rows: asked + rows, width: width, accent: accent)
        }
        return nil
    }

    /// Box text is untrusted: it quotes folder names back at the user, and tools'
    /// messages. Written out before it is wrapped, or the wrapping would measure
    /// something else than what is drawn.
    private func wrapped(_ paragraphs: [Paragraph], _ columns: Int) -> [String] {
        paragraphs.flatMap { paragraph -> [String] in
            switch paragraph {
            case .prose(let text):
                return text.components(separatedBy: .newlines).flatMap { TextCell.wrap(TextCell.visible($0), columns) }
            case .path(let path):
                return TextCell.wrapPath(TextCell.sanitize(path), columns)
            }
        }
    }

    /// Without a frame, nothing may show around it: rows of the list underneath
    /// would read as part of the question.
    private func fullScreen(_ rows: [String], height: Int) -> [String] {
        rows + Array(repeating: "", count: max(0, height - rows.count))
    }

    /// Whole lines replace whole lines of the screen underneath — overlaying
    /// *part* of a line would mean reasoning about the SGR state already on it.
    /// A frame is centred; what is too tall for one takes the screen.
    private func place(_ rows: [String], over lines: [String]) -> [String] {
        guard rows.count < lines.count else { return Array(rows.prefix(lines.count)) }
        var out = lines
        let top = max(1, (lines.count - rows.count) / 2)
        for (index, row) in rows.enumerated() where top + index < out.count { out[top + index] = row }
        return out
    }

    /// A centred frame around rows already cut to fit it. Never drawn wider than
    /// the terminal: that is the one thing that would corrupt the screen.
    private func boxed(title: String, rows: [String], width: Int, accent: (String) -> String) -> [String] {
        let inner = min(max(TextCell.width(title) + 2, rows.map(TextCell.displayWidth).max() ?? 0), max(8, width - 6))
        let left = String(repeating: " ", count: max(0, (width - inner - 4) / 2))
        let shown = TextCell.fit(title, inner - 1)
        var out = [left + accent("┌─ " + shown + " "
                                 + String(repeating: "─", count: max(0, inner - TextCell.width(shown) - 1)) + "┐")]
        for row in rows {
            let padding = String(repeating: " ", count: max(0, inner - TextCell.displayWidth(row)))
            out.append(left + accent("│") + " " + row + padding + " " + accent("│"))
        }
        out.append(left + accent("└" + String(repeating: "─", count: inner + 2) + "┘"))
        return out
    }
}
