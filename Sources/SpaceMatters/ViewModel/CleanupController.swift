import Foundation
import Observation

/// Drives the Low-Hanging Fruits mode: detects the known-safe cleanup targets,
/// sizes them one at a time (each walk drives the scanner's whole worker pool,
/// so rows still fill in live — in order rather than all at once), and empties
/// the selected ones. Nothing is pre-selected — cleaning is always an explicit
/// choice, of rows whose size is known, and one batch at a time. It need not wait
/// for the rest: a search can take seconds, and the Trash is measured long before.
///
/// Two things have a life of their own. What is on screen belongs to one `load`,
/// and leaving ends it. A confirmed batch does not: `progress` and `outcome` are
/// there on the way back, however the list was reloaded meanwhile.
///
/// Every row the mode can show is on screen from the first frame: targets that
/// discovery is still looking for stand in as `.searching` rows in their final
/// section, and each search swaps its stand-ins for what it found as soon as it
/// lands. Nothing appears or vanishes once the list is up: a target that turns
/// out empty, or a search that finds nothing, stays in place and says so.
@MainActor
@Observable
final class CleanupController {
    enum State: Equatable { case idle, sizing, ready, cleaning }

    enum SizeState: Equatable {
        /// A target discovery may still find — a stand-in, with no paths yet.
        case searching
        case pending
        case sized(Int64)
        /// Exists but unreadable — typically the Trash without Full Disk Access.
        case denied
        /// Cleaning this target on this machine would break things (uv in
        /// `link-mode=symlink`) — never sized, never selectable, reason shown.
        case blocked(String)
    }

    struct Row: Identifiable, Sendable {
        let item: Cleanable
        /// Set when the vendor's own cleaner will run instead of file removal.
        var nativeLabel: String?
        var size: SizeState = .pending
        var selected = false
        var id: String { item.id }
    }

    /// The batch being cleaned: which target, its rank, and how many there are.
    struct Progress: Equatable, Sendable {
        var name = ""
        var rank = 0
        let count: Int
        /// The user asked to stop; the item being removed goes first.
        var isStopping = false
    }

    /// What became of a batch, one target at a time.
    struct Outcome: Equatable, Sendable {
        struct Target: Identifiable, Equatable, Sendable {
            let id: String
            let name: String
            var freed: Int64 = 0
            /// What stays, and why — one line per reason. Empty when all of it went.
            var problems: [String] = []
        }
        var targets: [Target] = []
        /// Ticked, and never reached: the user stopped before them.
        var notReached: [String] = []

        var freed: Int64 { targets.reduce(0) { $0 + $1.freed } }
        var isComplete: Bool { notReached.isEmpty && targets.allSatisfy(\.problems.isEmpty) }
    }

    /// Worked out rather than kept: rows are measured, searches land and batches
    /// end in any order.
    var state: State {
        if progress != nil { return .cleaning }
        if !hasLoaded { return .idle }
        let unsettled = isPreparing || searchesInFlight > 0
            || rows.contains { $0.size == .pending || $0.size == .searching }
        return unsettled ? .sizing : .ready
    }
    private(set) var rows: [Row] = []
    /// Set while a batch runs — whether or not the mode is on screen.
    private(set) var progress: Progress?
    /// Kept until the user has seen it (see `stop`), or starts another batch.
    private(set) var outcome: Outcome?
    private var hasLoaded = false
    /// The first look at the disk has not come back yet: `rows` are none, or those
    /// from before the refresh.
    private var isPreparing = false
    /// Bytes freed by the last clean (before/after sizing difference).
    private(set) var lastFreed: Int64 = 0
    /// Children that could not be removed during the last clean (locked files…).
    private(set) var lastFailures = 0
    /// Paths the safety fence refused during the last clean — a bug indicator
    /// (detect and clean disagreeing), surfaced distinctly from plain failures.
    private(set) var lastRefused = 0
    /// Native cleaners that exited non-zero during the last clean ("Homebrew —
    /// brew cleanup: …"), and targets skipped because they became blocked since
    /// the list was loaded. Told in `outcome` too; never retried as file removal
    /// — the failure may be the vendor's lock doing its job.
    private(set) var lastNativeIssues: [String] = []

    private let catalog: [Cleanable]
    private let allowedRoot: String
    /// The temporary folders the stale-temporary-files target is fenced to.
    private let temporaryRoots: [String]
    @ObservationIgnored private var loadID = 0 // invalidates in-flight sizing (same pattern as Kubernetes mode)
    /// A reload asked for mid-clean is remembered and honoured when the batch
    /// lands, instead of being dropped (or worse, resetting rows under it).
    @ObservationIgnored private var pendingReload = false
    /// Searches of the current load that have not landed yet. Sizing the rows
    /// already known can finish long before them, and `.ready` must not be
    /// announced while rows are still on their way.
    private var searchesInFlight = 0
    /// The load whose sizing loop is running, if any: one loop per load, so
    /// its walks never overlap — rows that land mid-loop just join its queue.
    @ObservationIgnored private var sizingLoad: Int?
    /// Raised when the current load is over, for the walks still under way.
    @ObservationIgnored private var loadStop = StopFlag()
    /// Raised to end the running batch between two items.
    @ObservationIgnored private var batchStop = StopFlag()
    /// The vendor's cleaner being run: cancelling it ends the tool.
    @ObservationIgnored private var nativeRun: Task<ProcessResult, Never>?

    /// Which native cleaner (if any) handles a target, how one is executed, and
    /// which targets are blocked outright on this machine. All injectable:
    /// cleaning is destructive, tests must be able to observe every path
    /// without spawning a real tool or depending on this machine's config.
    private let nativeLookup: @Sendable (String, String) -> NativeCleaner?
    private let nativeRunner: @Sendable (NativeCleaner) async -> ProcessResult
    /// Takes the whole target, not just its id: the app-liveness rule reads
    /// `ownerBundleID`, so a target declares its own gate instead of every new
    /// app needing a case added here.
    private let blockedReason: @Sendable (Cleanable, String) -> String?
    /// Targets whose paths depend on what is on the disk (build output,
    /// orphaned workspace state, browser profiles, temporary leftovers), as
    /// searches with their stand-ins. Injectable.
    private let discovery: @Sendable (String) -> [CleanupDiscovery.Pass]
    /// Called on the main actor with one entry per cleaned target — the
    /// forensic trail behind field reports. Injectable so tests can collect.
    private let journal: (CleanupJournal.Entry) -> Void
    /// How long the window may be held for the first rows (see `load`).
    private let patience: TimeInterval

    /// `catalog`/`allowedRoot` are injectable so tests can run against fixtures;
    /// the app uses the built-in catalog fenced to the user's home.
    ///
    /// `temporaryRoots` defaults to the account's own temporary folders — but
    /// only when the fence *is* the account's home. They belong to the same
    /// account: a controller fenced to anything else (a test fixture) has none,
    /// rather than reaching for the real `/tmp` behind its fixture's back.
    init(catalog: [Cleanable] = CleanupEngine.catalog(),
         allowedRoot: String = NSHomeDirectory(),
         temporaryRoots: [String]? = nil,
         nativeLookup: @escaping @Sendable (String, String) -> NativeCleaner? =
            { NativeCleaner.available(for: $0, home: $1) },
         nativeRunner: @escaping @Sendable (NativeCleaner) async -> ProcessResult = { native in
            await ProcessRunner.run(native.binary, native.arguments,
                                    timeout: native.timeout, environment: native.environment)
         },
         blockedReason: @escaping @Sendable (Cleanable, String) -> String? = {
            CleanupEngine.blockedReason(for: $0, home: $1)
         },
         discovery: (@Sendable (String) -> [CleanupDiscovery.Pass])? = nil,
         patience: TimeInterval = 0.1,
         journal: @escaping (CleanupJournal.Entry) -> Void = { CleanupJournal.append($0) }) {
        let temporaryRoots = temporaryRoots
            ?? (allowedRoot == NSHomeDirectory() ? TemporaryFiles.roots() : [])
        self.catalog = catalog
        self.allowedRoot = allowedRoot
        self.temporaryRoots = temporaryRoots
        self.nativeLookup = nativeLookup
        self.nativeRunner = nativeRunner
        self.blockedReason = blockedReason
        self.discovery = discovery ?? { CleanupDiscovery.passes(home: $0, temporaryRoots: temporaryRoots) }
        self.patience = patience
        self.journal = journal
    }

    /// The first look at the disk: which targets exist, and which searches to run.
    private struct Draft: Sendable {
        let rows: [Row]
        let passes: [CleanupDiscovery.Pass]
    }

    func load() {
        // The model guards itself (same philosophy as DeletionGuardTests): a
        // reload during a clean would reset rows/state under the operation —
        // remember the intent and run it once the batch lands.
        guard progress == nil else {
            pendingReload = true
            return
        }
        endLoad()
        let id = loadID
        lastFreed = 0
        lastFailures = 0
        lastRefused = 0
        lastNativeIssues = []
        // Keep existing selections across a refresh; drop ones that vanished
        // (or got blocked meanwhile).
        let previouslySelected = Set(rows.filter(\.selected).map(\.id))

        // The hand-picked catalog is a pure list, so its rows can be shown and
        // sized immediately: a few `stat`s each, over before the next frame, and
        // the list is complete the first time it is drawn. But one of those paths
        // may lead to a disk that has to spin up, or to a server that is gone, and
        // then nothing on screen may wait for it — so they are asked on a thread
        // of their own, and the window only waits as long as nobody would notice.
        let ready = DispatchGroup()
        ready.enter()
        let (catalog, root, temporaryRoots) = (catalog, allowedRoot, temporaryRoots)
        let makeRows = rowMaker(selected: previouslySelected)
        let discovery = self.discovery
        let box = DraftBox()
        OwnThread.start("cleanup") {
            box.draft = Draft(
                rows: makeRows(CleanupEngine.detect(catalog, allowedRoot: root, temporaryRoots: temporaryRoots)),
                passes: discovery(root))
            ready.leave()
        }
        hasLoaded = true
        if ready.wait(timeout: .now() + patience) == .success {
            begin(box.draft, id: id, makeRows: makeRows)
        } else {
            isPreparing = true
            ready.notify(queue: .main) { [weak self] in
                MainActor.assumeIsolated { self?.begin(box.draft, id: id, makeRows: makeRows) }
            }
        }
    }

    /// Put up what was found, and start looking for the rest. Each search walks
    /// the disk — seconds, on a developer's home or a long-lived /tmp — so its
    /// targets stand in right away, and the search swaps them for what it found
    /// the moment it lands: not after the catalog is sized, since a search that
    /// finished in a second must not wait behind a 30 GiB build cache.
    private func begin(_ draft: Draft?, id: Int, makeRows: @escaping RowMaker) {
        guard id == loadID, let draft else { return }
        isPreparing = false
        rows = draft.rows + draft.passes.flatMap { $0.placeholders.map { Row(item: $0, size: .searching) } }
        searchesInFlight = draft.passes.count
        let (root, temporaryRoots) = (allowedRoot, temporaryRoots)
        for pass in draft.passes {
            loadStop.whenRaised { pass.stop.raise() }
            let standIns = Set(pass.placeholders.map(\.id))
            Task {
                // Readdir-only walks: they cost little next to the sizing
                // walks, so they all run alongside them rather than before.
                let found = await OwnThread.run("cleanup") {
                    makeRows(CleanupEngine.detect(pass.run(), allowedRoot: root, temporaryRoots: temporaryRoots))
                }
                guard id == self.loadID else { return }
                self.join(found, replacing: standIns)
                self.searchesInFlight -= 1
                self.sizeRemaining(id: id)
            }
        }
        sizeRemaining(id: id)
    }

    /// Whatever the current load still has under way is of no use any more.
    private func endLoad() {
        loadID += 1
        loadStop.raise()
        loadStop = StopFlag()
        isPreparing = false
        searchesInFlight = 0
    }

    /// Size the pending rows one at a time, in list order. Each sizing walk
    /// drives the full scanner worker pool, so running the targets
    /// concurrently would multiply threads rather than work. Rows a search adds
    /// while the loop runs simply join its queue; once the loop has run dry,
    /// the next search to land starts it again.
    private func sizeRemaining(id: Int) {
        guard sizingLoad != id else { return }
        sizingLoad = id
        let stop = loadStop
        Task {
            while id == loadID, let item = rows.first(where: { $0.size == .pending })?.item {
                let measure = await OwnThread.run("cleanup") { CleanupEngine.size(of: item, stop: stop) }
                guard id == loadID else { break }
                apply(measure, to: item.id)
            }
            if sizingLoad == id { sizingLoad = nil }
        }
    }

    /// Swap each of a search's stand-ins for the row it found, in place. A
    /// stand-in whose target was not found stays too, reading "none found":
    /// nothing on screen moves or vanishes when a search lands.
    private func join(_ found: [Row], replacing standIns: Set<String>) {
        var unplaced = found
        rows = rows.map { row in
            guard standIns.contains(row.id), row.size == .searching else { return row }
            if let match = unplaced.firstIndex(where: { $0.id == row.id }) {
                return unplaced.remove(at: match)
            }
            return Row(item: row.item.placeholder("none found"), size: .sized(0))
        }
        // A target the search found without having stood in for it — only
        // possible when a stand-in hint missed. Late is better than never.
        rows += unplaced
    }

    private typealias RowMaker = @Sendable ([Cleanable]) -> [Row]

    /// Rows for a detected batch, with the blocked reasons resolved and the
    /// pre-refresh selection carried over. Shared by the catalog and the
    /// discovered batch so both get identical treatment. It reads the disk, so it
    /// runs where the detection does.
    private func rowMaker(selected: Set<String>) -> RowMaker {
        let (blockedReason, nativeLookup, root) = (blockedReason, nativeLookup, allowedRoot)
        return { items in
            items.map { item in
                let blocked = blockedReason(item, root)
                return Row(item: item,
                           nativeLabel: nativeLookup(item.id, root)?.label,
                           size: blocked.map(SizeState.blocked) ?? .pending,
                           selected: selected.contains(item.id) && blocked == nil)
            }
        }
    }

    /// Written by the thread that looks, read once it is done.
    private final class DraftBox: @unchecked Sendable { var draft: Draft? }

    /// Asked for by the user, who has read what the last batch did.
    func refresh() {
        if progress == nil { outcome = nil }
        load()
    }

    /// Leaving the mode ends the searches and the sizing, and detaches the list
    /// from a running batch — it never aborts deletions the user confirmed. What
    /// they came to is told on the way back, unless it was on screen already.
    func stop() {
        endLoad()
        pendingReload = false
        if progress == nil { outcome = nil }
    }

    /// The model guards itself: a pending/denied/blocked row cannot be selected
    /// however the call arrives, not just because the checkbox is disabled. Nor
    /// does the selection move under a running batch.
    func toggle(_ id: String) {
        guard progress == nil, let idx = rows.firstIndex(where: { $0.id == id }),
              rows[idx].size.isSelectable else { return }
        rows[idx].selected.toggle()
    }

    // MARK: Select all (tri-state)

    enum SelectAllState { case none, some, all }

    /// Select-all drives the *regenerable* rows only. The Trash and orphaned
    /// editor state are user data whose bytes never come back — they are
    /// selected row by row, never swept up in momentum, and the header checkbox
    /// ignores them both ways.
    private func isBulkSelectable(_ row: Row) -> Bool {
        row.size.isSelectable && row.item.regenerable
    }

    /// Select-all checkbox state over the bulk-selectable rows (denied/pending/
    /// blocked rows have no trustworthy size and never count; nor do the
    /// non-regenerable ones).
    var selectAllState: SelectAllState {
        let selectable = rows.filter(isBulkSelectable)
        let selected = selectable.filter(\.selected).count
        if selected == 0 { return .none }
        return selected == selectable.count ? .all : .some
    }

    /// Standard macOS cycle: all → none; none or mixed → all.
    func toggleAll() {
        guard progress == nil else { return }
        let target = selectAllState != .all
        for idx in rows.indices where isBulkSelectable(rows[idx]) {
            rows[idx].selected = target
        }
    }

    // MARK: Derived totals

    var selectedRows: [Row] { rows.filter(\.selected) }

    /// Rows that hold something, or may: empty ones and stand-ins still
    /// searching are on screen but are not locations to clean.
    var locationCount: Int { rows.filter { !$0.size.isEmpty && $0.size != .searching }.count }

    /// Sum of the sized rows (the "found" total in the summary strip).
    var totalFound: Int64 { rows.reduce(0) { $0 + $1.size.bytes } }
    var totalSelected: Int64 { selectedRows.reduce(0) { $0 + $1.size.bytes } }

    var categories: [String] {
        var seen: Set<String> = []
        return rows.map(\.item.category).filter { seen.insert($0).inserted }
    }

    func rows(in category: String) -> [Row] {
        rows.filter { $0.item.category == category }
    }

    // MARK: Cleaning

    /// Whether the ticked rows can be cleaned now: all of them measured, whatever
    /// is still being looked for elsewhere in the list.
    var canClean: Bool { !selectedRows.isEmpty && cleanWaitsFor == nil }

    /// Why ticked rows cannot be cleaned yet, when they cannot.
    var cleanWaitsFor: String? {
        if progress != nil { return "Another clean is still running" }
        if isPreparing { return "Still looking at what is on the disk" }
        // A selection carried over a refresh is measured again first: the
        // confirmation states a size.
        let unmeasured = selectedRows.filter { !$0.size.isSelectable }.map(\.item.name)
        return unmeasured.isEmpty ? nil : "Still measuring \(unmeasured.joined(separator: ", "))"
    }

    /// Empty the selected targets, then re-size them so the freed bytes shown
    /// are measured, not assumed.
    /// A confirmed batch runs to completion unless the user stops it
    /// (`stopCleaning`): leaving the mode detaches the UI (`loadID` guards the
    /// writes), never the deletions, and `progress` always ends — an abandoned
    /// one would brick the mode (`load()` refuses under it).
    ///
    /// Each target is asked again whether it may be cleaned at all, right
    /// before it is: the list can have been on screen for hours, and the app
    /// that owns a cache may have been opened since.
    func cleanSelected() async {
        guard canClean else { return }
        let id = loadID
        let targets = selectedRows
        let (root, temporaryRoots) = (allowedRoot, temporaryRoots)
        let (blockedReason, nativeLookup) = (blockedReason, nativeLookup)
        let stop = StopFlag()
        batchStop = stop
        progress = Progress(count: targets.count)
        outcome = nil

        var done = Outcome()
        var failures = 0
        var refused = 0
        var issues: [String] = []
        let active = ToolActivity.activeTools(for: Set(targets.map(\.id)))
        for (index, row) in targets.enumerated() {
            if stop.isRaised {
                done.notReached = targets[index...].map(\.item.name)
                break
            }
            let item = row.item
            progress?.name = item.name
            progress?.rank = index + 1
            var target = Outcome.Target(id: item.id, name: item.name)
            var entry = CleanupJournal.Entry(targetID: item.id, engine: "file", paths: item.paths,
                                             bytesBefore: row.size.bytes)
            entry.activeTools = active[item.id]?.sorted() ?? []
            // Availability is resolved at clean time, not load time: the label
            // shown is a promise, the decision here is the truth.
            let (reason, native) = await OwnThread.run("cleanup") {
                (blockedReason(item, root), nativeLookup(item.id, root))
            }
            if let reason {
                entry.refused = item.paths.count
                entry.bytesAfter = entry.bytesBefore // still there: not part of what was freed
                entry.diagnostic = reason
                journal(entry)
                issues.append("\(item.name) — \(reason)")
                target.problems = [reason]
                done.targets.append(target)
                if id == loadID, let idx = rows.firstIndex(where: { $0.id == item.id }) {
                    rows[idx].size = .blocked(reason)
                    rows[idx].selected = false
                }
                continue
            }
            if let native {
                entry.engine = native.label
                journal(entry.started)
                let result = await run(native, unless: stop)
                if !result.ok {
                    entry.diagnostic = stop.isRaised ? "stopped by the user" : result.diagnostic
                    target.problems = ["\(native.label): \(entry.diagnostic ?? "")"]
                    if !stop.isRaised { issues.append("\(item.name) — \(native.label): \(result.diagnostic)") }
                }
            } else {
                journal(entry.started)
                let (result, kept) = await OwnThread.run("cleanup") {
                    var kept = KeptPaths()
                    let result = CleanupEngine.clean(
                        item, allowedRoot: root, temporaryRoots: temporaryRoots, stop: stop) { kept.add($0, $1) }
                    return (result, kept)
                }
                entry.removed = result.removed
                entry.failed = result.failed
                entry.refused = result.refused
                failures += result.failed
                refused += result.refused
                target.problems = kept.lines
                if stop.isRaised {
                    entry.diagnostic = "stopped by the user"
                    target.problems.append("stopped part-way, what is left was not touched")
                }
            }
            let measure = await OwnThread.run("cleanup") { CleanupEngine.size(of: item) }
            if case .sized(let bytes) = measure {
                entry.bytesAfter = bytes
                target.freed = max(0, entry.bytesBefore - bytes)
            }
            entry.timestamp = .init()
            journal(entry)
            done.targets.append(target)
            if id == loadID { // UI only — the batch continues
                apply(measure, to: item.id)
                if let idx = rows.firstIndex(where: { $0.id == item.id }) { rows[idx].selected = false }
            }
        }

        if id == loadID { // results belong to the session that confirmed them
            lastFailures = failures
            lastRefused = refused
            lastNativeIssues = issues
            lastFreed = done.freed
        }
        outcome = done
        progress = nil
        if pendingReload {
            pendingReload = false
            load()
        }
    }

    /// End the running batch: the vendor's cleaner is told to wind up, a removal
    /// ends between two items. What is gone stays gone.
    func stopCleaning() {
        guard progress != nil else { return }
        progress?.isStopping = true
        batchStop.raise()
        nativeRun?.cancel()
    }

    func dismissOutcome() { outcome = nil }

    private func run(_ native: NativeCleaner, unless stop: StopFlag) async -> ProcessResult {
        guard !stop.isRaised else {
            return ProcessResult(stdout: Data(), stderr: Data("cancelled".utf8), exitCode: -1, timedOut: false)
        }
        let nativeRunner = self.nativeRunner
        let run = Task { await nativeRunner(native) }
        nativeRun = run
        defer { nativeRun = nil }
        return await run.value
    }

    /// The paths a removal left, by reason: a target can have thousands, and what
    /// is worth reading is why, how many, and where to look.
    struct KeptPaths: Sendable {
        private var reasons: [String] = []
        private var paths: [String: (count: Int, first: String)] = [:]

        mutating func add(_ path: String, _ reason: String) {
            if let known = paths[reason] {
                paths[reason] = (known.count + 1, known.first)
            } else {
                reasons.append(reason)
                paths[reason] = (1, path)
            }
        }

        var lines: [String] {
            reasons.compactMap { reason in
                paths[reason].map { kept in
                    let home = NSHomeDirectory()
                    let path = kept.first.hasPrefix(home + "/") ? "~" + kept.first.dropFirst(home.count) : kept.first
                    return kept.count == 1 ? "\(path): \(reason)" : "\(kept.count) items: \(reason) — \(path)…"
                }
            }
        }
    }

    // MARK: Private

    private func apply(_ measure: CleanupEngine.Measure, to id: String) {
        guard let idx = rows.firstIndex(where: { $0.id == id }) else { return }
        switch measure {
        // An empty target stays where it is and says so. Dropping it was
        // tidier on paper, but on screen it is a row vanishing under the
        // pointer — half the list rearranging itself while the user reads it.
        case .sized(let bytes): rows[idx].size = .sized(bytes)
        case .denied: rows[idx].size = .denied
        }
    }
}

extension CleanupController.SizeState {
    var bytes: Int64 {
        if case .sized(let value) = self { return value }
        return 0
    }

    /// Only measured rows with something in them can be selected — a denied or
    /// still-sizing row has no trustworthy size to confirm against, and an
    /// empty one has nothing to clean.
    var isSelectable: Bool {
        if case .sized(let bytes) = self { return bytes > 0 }
        return false
    }

    /// Measured, and nothing there — or a search that found nothing.
    var isEmpty: Bool { self == .sized(0) }
}
