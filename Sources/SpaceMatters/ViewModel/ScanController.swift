import Foundation
import Observation
import AppKit
import CoreServices
import Synchronization

/// Bridges the background scanner to SwiftUI. Owns the scan lifecycle and
/// publishes throttled snapshots: scalar stats and a monotonically increasing
/// `version` the views observe to re-read live atomic sizes from the tree.
@MainActor
@Observable
final class ScanController {
    enum Phase { case idle, scanning, finished, cancelled, failed }

    private(set) var phase: Phase = .idle
    /// Human-readable reason when `phase == .failed` (e.g. VM scan couldn't run).
    private(set) var failureMessage: String?
    private(set) var root: FSNode?
    private(set) var rootPath: String = ""
    private(set) var rootName: String = ""

    // Throttled live stats.
    private(set) var totalLogical: Int64 = 0
    private(set) var totalPhysical: Int64 = 0
    private(set) var fileCount: Int64 = 0
    private(set) var dirCount: Int64 = 0
    private(set) var errorCount: Int64 = 0
    private(set) var filesPerSecond: Double = 0
    private(set) var elapsed: TimeInterval = 0

    /// Bumped when sizes, structure or a file listing changed, so the views that
    /// draw them recompute. After a scan that is at most a few times a second.
    private(set) var version: UInt64 = 0
    /// Bumped when only the outline has something new to show — search results,
    /// changed-on-disk dots, the order of the rows. The maps don't read it.
    private(set) var listVersion: UInt64 = 0
    private(set) var extRows: [ExtRow] = []
    /// Only the heaviest types are kept; past that the list says so.
    static let typeRowLimit = 250

    /// Exact vs attribution counting. Dedup happens at scan time, so flipping this
    /// re-scans the same target with the new semantics (host scans only; VM scans
    /// are always attribution).
    var countingMode: CountingMode = .attribution {
        didSet { if countingMode != oldValue { rescan() } }
    }

    /// The node currently focused in the treemap / selected in the list.
    var selection: FSNode?
    /// The directory the treemap is focused on (defaults to root). SPEC-10: this
    /// is a *derived* value while the camera roams (`cameraDidFocus`), and an
    /// explicit request when navigation asks for it (`zoomRequestID` bumps).
    var zoomRoot: FSNode?
    /// Bumped by every explicit navigation (double-click, outline, breadcrumb,
    /// ⌘↑…) — the treemap answers with an animated camera fit. Camera-derived
    /// focus updates change `zoomRoot` without bumping this.
    private(set) var zoomRequestID: Int = 0

    /// Which directories are expanded in the outline (central, so the treemap can
    /// programmatically expand ancestors to reveal a selection).
    var expanded: Set<FSNode> = []
    /// Set to ask the outline to scroll a node into view; cleared once handled.
    var revealTarget: FSNode?

    /// A file type picked in the breakdown panel → its tiles are spotlighted in
    /// the treemap (everything else dims). `nil` = no type filter.
    var selectedExt: ExtKey?
    /// Bumped whenever the treemap highlight (type filter) changes, so the cached
    /// treemap canvas knows to redraw.
    private(set) var highlightVersion: Int = 0

    func toggleExt(_ ext: ExtKey) {
        selectedExt = (selectedExt == ext) ? nil : ext
        if selectedExt != nil { stopSearching(); listVersion &+= 1 }
        highlightVersion &+= 1
    }

    // MARK: Search

    var searchQuery = ""
    /// What the last search to end found. Until the next one does, the outline
    /// and the maps keep showing it: an answer a second old beats an empty list.
    @ObservationIgnored private var found: SearchResults?
    /// A search is walking the tree right now.
    private(set) var searchInProgress = false

    /// Folders whose name matched, and the part of the tree that leads to them.
    struct SearchResults {
        let query: String
        /// Every match (bright in the maps).
        let matches: Set<ObjectIdentifier>
        /// The pruned tree of the outline: for each folder on the way to a match
        /// that is shown, the sub-folders to list. Only the biggest matches are.
        let branches: [ObjectIdentifier: [FSNode]]
        /// How many of `matches` that leaves out.
        let hidden: Int
    }
    /// Matches the outline lists. One letter can match half of the disk, and a
    /// list of 150,000 rows is neither read nor scrolled: it just freezes.
    nonisolated static let maxSearchRows = 2000

    var isSearching: Bool { !searchQuery.isEmpty }
    func isSearchMatch(_ node: FSNode) -> Bool { searchMatchIDs.contains(ObjectIdentifier(node)) }
    var searchMatchIDs: Set<ObjectIdentifier> { found?.matches ?? [] }
    /// The current search ended without a match — said in place of the list.
    var searchFoundNothing: Bool {
        _ = listVersion // `found` isn't observed
        return isSearching && found?.query == searchQuery && found?.matches.isEmpty == true
    }

    @ObservationIgnored private var searchWalk: Task<SearchResults?, Never>?
    @ObservationIgnored private var searchGeneration = 0
    /// The tree changed under the walk in progress: another one follows it.
    @ObservationIgnored private var searchIsStale = false

    func setSearch(_ query: String) {
        searchQuery = query
        selectedExt = nil
        guard !query.isEmpty else {
            stopSearching()
            highlightVersion &+= 1
            listVersion &+= 1
            return
        }
        searchInProgress = false // of other words
        search()
    }

    /// Drop the search and its results, without a word to the views.
    private func stopSearching() {
        searchGeneration += 1
        searchWalk?.cancel()
        searchWalk = nil
        searchInProgress = false
        searchQuery = ""
        found = nil
    }

    /// Look for `searchQuery` in the tree as it is now, off the main thread. A
    /// newer keystroke cancels the walk this one started; a change in the tree
    /// waits for its end, or a busy disk would never let one finish.
    private func search() {
        guard let root, isSearching else { return }
        guard !searchInProgress else { searchIsStale = true; return }
        searchIsStale = false
        searchWalk?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        let query = searchQuery
        let walk = Task.detached(priority: .userInitiated) { Self.matches(for: query, in: root) }
        searchWalk = walk
        searchInProgress = true
        Task { @MainActor in
            let results = await walk.value
            guard generation == self.searchGeneration else { return }
            self.searchWalk = nil
            self.searchInProgress = false
            guard let results else { return }
            self.found = results
            self.highlightVersion &+= 1
            self.listVersion &+= 1
            if self.searchIsStale { self.search() }
        }
    }

    /// `nil` when cancelled on the way.
    nonisolated static func matches(for query: String, in root: FSNode) -> SearchResults? {
        let isMatch = nameMatcher(query)
        var matches: [FSNode] = []
        var stack = [root]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited & 0xFFF == 0, Task.isCancelled { return nil }
            if isMatch(node.name) { matches.append(node) }
            stack.append(contentsOf: node.children)
        }
        let shown = TreeQuery.largest(matches, limit: maxSearchRows) { $0.sizeOnDisk }
        // Climbing on another thread than the one that modifies the tree: a node
        // that has just left it has no parent any more, and leads nowhere.
        var branches: [ObjectIdentifier: [FSNode]] = [:]
        var placed: Set<ObjectIdentifier> = []
        for match in shown {
            var node = match
            while placed.insert(ObjectIdentifier(node)).inserted, let parent = node.parentAcrossThreads {
                branches[ObjectIdentifier(parent), default: []].append(node)
                node = parent
            }
        }
        return SearchResults(query: query, matches: Set(matches.map { ObjectIdentifier($0) }),
                             branches: branches, hidden: matches.count - shown.count)
    }

    /// Whether a name contains `query`, whatever the case and the accents. Plain
    /// ASCII — nearly every folder — is compared byte by byte: the general way
    /// takes most of a second on a million names.
    nonisolated private static func nameMatcher(_ query: String) -> (String) -> Bool {
        let general = { (name: String) in
            name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        func lower(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }
        let wanted = query.utf8.map(lower)
        guard let first = wanted.first, wanted.allSatisfy({ $0 < 0x80 }) else { return general }
        return { name in
            var name = name
            let plain: Bool? = name.withUTF8 { bytes in
                guard bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
                guard bytes.count >= wanted.count else { return false }
                for start in 0...(bytes.count - wanted.count) where lower(bytes[start]) == first {
                    var length = 1
                    while length < wanted.count, lower(bytes[start + length]) == wanted[length] { length += 1 }
                    if length == wanted.count { return true }
                }
                return false
            }
            return plain ?? general(name)
        }
    }

    /// True for local host scans; false for VM scans (whose paths aren't host
    /// paths, so Finder/Trash actions and on-demand file listing don't apply).
    private(set) var isHostScan = true

    private var scanner: (any ScanBackend)?

    // MARK: Structural integrity

    /// Monotonic tree generation, bumped whenever the tree is replaced or torn
    /// down (`startBackend`, `goHome`). Structural operations (`remove`,
    /// `invalidate`) capture it before suspending and re-check it after every
    /// `await`: if it moved, the tree they were operating on is gone — abort
    /// without touching the one that replaced it.
    @ObservationIgnored private var treeEpoch: UInt64 = 0
    /// True while a `remove`/`invalidate` is suspended mid-flight. Structural
    /// operations are mutually exclusive — concurrent tree surgery would
    /// subtract aggregates out from under each other.
    @ObservationIgnored private var structuralOpActive = false
    /// Who waits for the operation in flight, first come first served. A
    /// deletion the user confirmed must not fail because a silent re-scan
    /// happens to be running.
    @ObservationIgnored private var structuralOpWaiters: [CheckedContinuation<Void, Never>] = []

    /// Take the exclusive right to modify the tree, waiting for it if needed.
    /// The tree may be another one by the time this returns: check the epoch.
    private func acquireStructuralOp() async {
        guard structuralOpActive else { structuralOpActive = true; return }
        // Woken by `releaseStructuralOp`, which leaves the flag up: the right is
        // handed over, so nobody can slip in between.
        await withCheckedContinuation { structuralOpWaiters.append($0) }
    }

    private func releaseStructuralOp() {
        if structuralOpWaiters.isEmpty { structuralOpActive = false }
        else { structuralOpWaiters.removeFirst().resume() }
    }

    /// True from Stop until the cancelled scanner's workers have actually
    /// exited. The cancel is cooperative — workers finish their current
    /// directory first — so until then they still mutate the tree and
    /// structural operations must stay refused.
    @ObservationIgnored private var drainingCancelledScan = false
    /// The sub-scanner of an in-flight `invalidate`, so a Rescan/Home can
    /// cancel it instead of letting it keep re-scanning a subtree nobody
    /// displays anymore.
    @ObservationIgnored private var activeSubScan: DirectoryScanner?
    /// The same, when it re-reads a folder of the tree: that one can be given up
    /// on, the folder keeps its previous figures. One that reads new folders can't.
    @ObservationIgnored private var activeReread: DirectoryScanner?

    /// Whether the tree can be modified at all: a finished (or stopped) scan of
    /// this Mac, with no scanner thread left on it.
    private var canModifyTree: Bool {
        isHostScan && root != nil && phase != .scanning && !drainingCancelledScan
    }

    /// Keep an outgoing tree and its scanner alive until the workers have
    /// exited, then let both go on a background thread. Workers propagate sizes
    /// up `unowned` parent chains, so freeing the old tree from under them
    /// would trap; releasing off-main also spares the UI the deallocation of a
    /// multi-million-node tree.
    private func releaseAfterDrain(scanner: (any ScanBackend)?, root: FSNode?) {
        guard scanner != nil || root != nil else { return }
        Task.detached(priority: .utility) {
            if let ds = scanner as? DirectoryScanner { ds.waitUntilFinished() }
            // A list row or a pending confirmation can outlive the tree: its
            // node must know it, or the first step up would trap.
            root?.detachSubtree()
            // …and a climb that began on the main actor before that must end
            // before the ancestors go.
            await MainActor.run {}
            withExtendedLifetime(root) {}
            withExtendedLifetime(scanner) {}
        }
    }

    /// Strong references to a node's ancestor chain. `parent` links are
    /// `unowned`; a structural operation holds this across its suspensions so a
    /// concurrent Rescan/Home can never free the ancestors it walks on resume.
    private static func retainedAncestors(of node: FSNode) -> [FSNode] {
        var chain: [FSNode] = []
        var p = node.parent
        while let n = p { chain.append(n); p = n.parent }
        return chain
    }

    // MARK: Live disk watching (SPEC-04)

    /// True once the disk has changed *enough* under the scanned tree to be worth
    /// surfacing — drives the "disk changed" banner and the Refresh affordance.
    /// Gated by `diskChangeBudget` so ordinary per-second churn doesn't keep it
    /// lit (issue #14).
    private(set) var diskChanged = false
    /// A targeted refresh (`refreshDirty`) is re-scanning dirty subtrees right
    /// now — the banner shows progress instead of vanishing, and incoming
    /// FSEvents keep marking paths without touching the (stale) banner state.
    private(set) var isRefreshing = false
    /// Signed sum of the physical deltas the tree actually absorbed since the
    /// scan (or the last consented refresh) — **exact**, not a statfs guess:
    /// positive means the mapped folders grew. Shown live in the stats strip.
    private(set) var changedBytes: Int64 = 0
    /// Free bytes on the scanned volume when the result was captured — the
    /// baseline the drift guard measures statfs movement against.
    @ObservationIgnored private var baselineFreeBytes: Int64?
    /// Minimum unexplained used-space swing before the drift banner appears.
    private let diskChangeBudget: Int64 = 128 * 1024 * 1024 // 128 MB
    /// When the current result finished scanning (for "scanned N ago", J5.2).
    private(set) var scanDate: Date?
    /// Paths of the nearest existing nodes touched since the scan — tracked by
    /// path (not identity), because `invalidate` rebuilds nodes as fresh objects.
    @ObservationIgnored private(set) var dirtyPaths: Set<String> = []
    /// What reconciliation each dirty path needs (SPEC-11). `.restat` — the
    /// event was precise: one non-recursive pass of that directory rebuilds its
    /// truth. `.subtree` — FSEvents admitted losing detail (`MustScanSubDirs`):
    /// only a re-scan of the whole subtree can. `.subtree` wins on merge.
    enum DirtyNeed { case restat, subtree }
    @ObservationIgnored private(set) var dirtyNeeds: [String: DirtyNeed] = [:]
    /// The watched root itself was renamed or deleted (`RootChanged`) — deltas
    /// can't reconcile that; the banner offers a full Rescan.
    private(set) var watchRootChanged = false
    @ObservationIgnored private var watcher: FSWatcher?
    @ObservationIgnored private var watchPaths: [String] = []
    /// Where the event history stood when the scan started. The watcher picks up
    /// from there: a folder that changed after a worker had read it, but before
    /// the scan ended, is wrong on the map and will not necessarily change again.
    @ObservationIgnored private var scanStartEventID: FSEventStreamEventId?
    /// How far the changes made *during* the scan have been folded in. Until
    /// they are, free space can't be compared with what the tree absorbed: part
    /// of it the scan has seen, part of it not, and nothing tells which.
    private enum ScanReplay { case none, delivering, applying }
    @ObservationIgnored private var scanReplay = ScanReplay.none
    /// Re-stats in a row that couldn't read a folder to the end, by path.
    @ObservationIgnored private var partialReads: [String: Int] = [:]
    /// After that many the folder keeps its dirty dot but is only read again
    /// when something happens to it, or on Refresh: a disk that keeps failing
    /// must not be polled for ever.
    private static let maxPartialReads = 3

    /// The directory listing behind the re-stats — a variable so that tests can
    /// make a read fail half-way, which no real folder does on demand.
    typealias DirectoryReader = @Sendable (
        _ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ size: Int, _ hardlinkAware: Bool, _ body: (BulkEntry) -> Void
    ) -> Int
    @ObservationIgnored var directoryReader: DirectoryReader = { fd, buffer, size, hardlinkAware, body in
        enumerateDirectory(fd: fd, buffer: buffer, bufferSize: size, hardlinkAware: hardlinkAware, body)
    }

    // SPEC-11 §3.3 knobs — instance-level so tests can tighten them.
    /// A run of at least this many dirty directories under one ancestor is
    /// cheaper to re-scan as one parallel subtree pass than one by one.
    @ObservationIgnored var clusterMinRun = 16
    /// Ceiling for a *silent* auto subtree re-scan (~1 s of parallel I/O).
    @ObservationIgnored var subtreeAutoMaxFiles: Int64 = 100_000
    /// Above this, a catch-up costs several seconds of full-tilt CPU — ask
    /// first (the banner's one remaining job).
    @ObservationIgnored var consentMaxFiles: Int64 = 500_000
    /// Precise re-stats per reconcile cycle; the excess stays dirty for the next,
    /// which follows at once and takes in what happened meanwhile.
    @ObservationIgnored var restatCapPerCycle = 2048
    /// Folders read together, in parallel, and applied to the tree together.
    private static let restatBatch = 64
    /// Minimum spacing between two auto re-scans of the same subtree — sustained
    /// churn (a build loop) marks dirty and waits instead of burning CPU.
    @ObservationIgnored var autoSubtreeCooldown: TimeInterval = 10

    /// Auto catch-ups too big to run without asking (SPEC-11 §3.4) — they stay
    /// dirty and light the banner; the Refresh button is the consent.
    private(set) var pendingConsentPaths: Set<String> = []
    /// Total files under the pending catch-ups, for the banner text.
    private(set) var pendingConsentFiles: Int64 = 0

    // Reconciler instrumentation (tests assert on these; cheap to keep).
    @ObservationIgnored private(set) var autoRestatCount = 0
    @ObservationIgnored private(set) var autoSubtreeScanCount = 0

    // SPEC-11 M4 — exact File-types diffs and the honest drift guard.

    /// Per-directory extension tables from past re-stats: the "old" side of an
    /// exact File-types diff. Keyed by path (survives node rebuilds), bounded
    /// FIFO. A directory is exact from its second delta on; the first one (no
    /// stored table, no complete `fileCache` listing) marks `typesDrifted`.
    @ObservationIgnored private var extSnapshots: [String: [ExtKey: ExtStat]] = [:]
    @ObservationIgnored private var extSnapshotOrder: [String] = []
    private static let extSnapshotCap = 4096

    /// The File-types panel absorbed a delta without its old per-extension
    /// table — it drifts by that delta until the next full Rescan.
    private(set) var typesDrifted = false
    /// Exact counting mode: part of the tree holding hardlinked files was
    /// re-read or removed on its own. Their dedup can't be re-verified
    /// incrementally (the scan's inode set is gone) — sizes were attributed
    /// locally; Rescan re-syncs.
    private(set) var exactDrifted = false

    /// Physical bytes the tree has absorbed since the statfs baseline — the
    /// *explained* side of the drift guard, and the exact `changedBytes`.
    @ObservationIgnored private var appliedPhysicalDelta: Int64 = 0
    /// Used-space movement statfs reports that no applied delta explains —
    /// something changed that the watcher didn't see (another user, an
    /// unscannable area…). Above the budget, the banner proposes a Refresh.
    private(set) var driftBytes: Int64 = 0
    /// The drift reason currently holds the banner up (see `updateDriftLatch`).
    @ObservationIgnored private var driftLatched = false
    /// When the drift first crossed the budget without falling back under it.
    @ObservationIgnored private var driftOverBudgetSince: Date?
    @ObservationIgnored private var driftSettleScheduled = false
    /// How long an unexplained drift must hold before it's worth a banner —
    /// long enough to outlive a reconcile cycle and APFS's lazy free-space
    /// accounting. Instance-level so tests don't have to wait it out.
    @ObservationIgnored var driftSettleDelay: TimeInterval = 5

    /// Record a physical-bytes change the tree now reflects (either sign).
    private func noteAppliedPhysical(_ delta: Int64) { appliedPhysicalDelta += delta }

    /// Restart the drift accounting from the disk's current state (scan end,
    /// consented refresh) — everything before it is considered reconciled.
    private func rebaselineDrift() {
        baselineFreeBytes = nil
        appliedPhysicalDelta = 0
        changedBytes = 0
        driftBytes = 0
        driftLatched = false
        driftOverBudgetSince = nil
        baselineGeneration += 1
        let (path, generation) = (rootPath, baselineGeneration)
        Task { @MainActor in
            let free = await OwnThread.run("tree", within: 10) { Self.volumeFreeBytes(at: path) } ?? nil
            guard generation == self.baselineGeneration, let free else { return }
            // What was applied meanwhile was on the disk when it was measured.
            self.baselineFreeBytes = free + self.appliedPhysicalDelta
        }
    }
    @ObservationIgnored private var baselineGeneration = 0

    // MARK: Showing what changed

    /// What was applied to the finished tree and isn't on screen yet.
    private struct TreeChanges {
        var any = false
        /// Folders came or went.
        var structure = false
        /// The File-types table moved.
        var types = false
    }
    @ObservationIgnored private var treeChanges = TreeChanges()
    @ObservationIgnored private var lastPublication = ContinuousClock.now
    /// Every publication redraws the list and the map. One per folder re-read
    /// would redraw them two thousand times for one `npm install`.
    private static let publicationInterval: Duration = .milliseconds(250)

    /// Show what was applied to the tree. `ifDue` spaces it out, for whoever will
    /// call again.
    private func publish(ifDue: Bool = false) {
        guard treeChanges.any || treeChanges.structure || treeChanges.types else { return }
        if ifDue, ContinuousClock.now - lastPublication < Self.publicationInterval { return }
        lastPublication = .now
        let changes = treeChanges
        treeChanges = TreeChanges()
        refreshTotals()
        changedBytes = appliedPhysicalDelta
        if changes.types { extRows = scanner?.snapshotExtensions(limit: Self.typeRowLimit) ?? extRows }
        bump()
        // The folders found may be gone, and new ones match.
        if changes.structure, isSearching { search() }
    }

    @ObservationIgnored private var reconcileRunning = false
    @ObservationIgnored private var reconcileAgain = false
    @ObservationIgnored private var reconcileRetryScheduled = false
    @ObservationIgnored private var lastAutoSubtreeScan: [String: Date] = [:]

    /// Whether a node sits on a changed path (drives the per-row "dirty" dot).
    func isDirty(_ node: FSNode) -> Bool {
        guard !shownDirtyPaths.isEmpty, let p = path(for: node) else { return false }
        return shownDirtyPaths.contains(p)
    }

    /// What is still dirty once the reconciler has done what it could. Nearly
    /// every change is applied within milliseconds: a dot for each would only
    /// make the list flicker.
    @ObservationIgnored private var shownDirtyPaths: Set<String> = []
    private func showDirtyPaths() {
        guard shownDirtyPaths != dirtyPaths else { return }
        shownDirtyPaths = dirtyPaths
        listVersion &+= 1
    }

    private var timer: Timer?
    private var scanActivity: NSObjectProtocol?
    private var startTime = Date()
    private var lastSampleTime = Date()
    private var lastSampleCount: Int64 = 0
    private var tickIndex = 0

    /// Everything the app displays is on-disk (allocated) size — the number that
    /// matches what deleting frees. The logical total survives only as the
    /// "apparent" annotation (`totalDivergence`).
    var totalSize: Int64 { totalPhysical }

    /// Root-level apparent-vs-on-disk gap (sparse VM images, compressed system
    /// files) — the stats strip surfaces it so a huge apparent size is explained
    /// instead of silently dropped.
    var totalDivergence: SizeDivergence? { root?.divergence }

    var isScanning: Bool { phase == .scanning }

    // MARK: Full Disk Access

    private(set) var hasFullDiskAccess = FullDiskAccess.isGranted
    func refreshFullDiskAccess() { hasFullDiskAccess = FullDiskAccess.isGranted }

    // MARK: Lifecycle

    func chooseFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        panel.message = "Choose a folder to analyze"
        if panel.runModal() == .OK, let url = panel.url {
            scan(url: url)
        }
    }

    /// What was asked for, whole: the one thing Rescan needs. `rootPath` is a
    /// label — for an SSH scan it even names a path on another machine.
    private enum ScanTarget {
        case folder(URL)
        case volumes([Volume])
        case vm(VMMachine, VMScope)
        case remote(SSHTarget)
    }
    private var scanTarget: ScanTarget?

    /// The disks of the current scan, when it is a scan of whole disks.
    var lastVolumes: [Volume] {
        if case .volumes(let volumes) = scanTarget { return volumes }
        return []
    }

    func scan(url: URL) {
        scanTarget = .folder(url)
        let node = FSNode(name: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent, parent: nil)
        begin(root: node, seeds: [.init(path: url.path, node: node)], displayPath: url.path)
    }

    /// Scan one or several whole disks. A single disk becomes the root; multiple
    /// disks hang under a virtual root that aggregates their totals.
    func scan(volumes: [Volume]) {
        guard !volumes.isEmpty else { return }
        scanTarget = .volumes(volumes)

        if volumes.count == 1 {
            let v = volumes[0]
            let node = FSNode(name: v.name, parent: nil)
            begin(root: node, seeds: [.init(path: v.url.path, node: node)], displayPath: v.url.path)
            return
        }

        let root = FSNode(name: "\(volumes.count) disks", parent: nil)
        var children: [FSNode] = []
        var seeds: [DirectoryScanner.Seed] = []
        for v in volumes {
            let node = FSNode(name: v.name, parent: root)
            children.append(node)
            seeds.append(.init(path: v.url.path, node: node))
        }
        root.finishScan(children: children, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        begin(root: root, seeds: seeds, displayPath: "")
    }

    private func begin(root: FSNode, seeds: [DirectoryScanner.Seed], displayPath: String) {
        // Skip network volumes and the APFS Data firmlink mount (avoids double
        // counting), unless one of those is itself a chosen root.
        let skip = DirectoryScanner.recommendedSkipPaths(seedPaths: seeds.map(\.path))
        let scanner = DirectoryScanner(root: root, seeds: seeds, skipPaths: skip, exact: countingMode == .exact)
        var paths: [ObjectIdentifier: String] = [:]
        for seed in seeds { paths[ObjectIdentifier(seed.node)] = seed.path }
        startBackend(root: root, scanner: scanner, displayPath: displayPath, isHost: true, nodePaths: paths)
    }

    /// Scan inside a Podman/Colima VM (streamed `find` over SSH).
    func scanVM(machine: VMMachine, scope: VMScope) {
        guard machine.running else {
            // The route already switched to the result view: a silent return
            // would show an unexplained empty screen if the VM stopped between
            // detection and the click.
            failureMessage = "\(machine.runtime.rawValue) “\(machine.name)” is not running — start it and scan again."
            phase = .failed
            return
        }
        // Same machine, same scope: a rescan, which keeps the verdicts — and
        // they are only kept while the path doesn't change, not even for the
        // moment it takes to find it again.
        var knownPath = ""
        if case .vm(let previous, let previousScope) = scanTarget,
           previous.id == machine.id, previousScope == scope { knownPath = rootPath }
        scanTarget = .vm(machine, scope)
        let name = "\(machine.runtime.rawValue) — \(scope == .full ? "VM" : "Containers")"
        startBackend(root: FSNode(name: name, parent: nil), scanner: PendingScan(source: .vm(name)),
                     displayPath: knownPath, isHost: false, nodePaths: [:])
        let epoch = treeEpoch
        Task { @MainActor in
            // Asks the runtime where it stores containers: seconds on a busy VM,
            // and up to a timeout on a stuck one.
            let answer: Result<VMProbe.ScanCommand, any Error>
            do { answer = .success(try await VMProbe.scanCommand(machine: machine, scope: scope)) } catch { answer = .failure(error) }
            // Home, Stop or another scan in the meantime.
            guard epoch == self.treeEpoch, self.phase == .scanning else { return }
            let cmd: VMProbe.ScanCommand
            switch answer {
            case .success(let command): cmd = command
            case .failure(let error):
                // Better no scan than one of a folder the images are not in.
                self.cancel()
                self.failureMessage = "Could not find where \(machine.runtime.rawValue) keeps its containers: "
                    + "\(VMProbe.reason(error)). Scan the full disk of “\(machine.name)”, or try again."
                self.phase = .failed
                return
            }
            let node = FSNode(name: name, parent: nil)
            let scanner = CommandScanner(
                root: node, rootPath: cmd.rootPath, executable: cmd.executable, arguments: cmd.arguments,
                source: .vm(name))
            self.startBackend(
                root: node,
                scanner: scanner,
                displayPath: cmd.rootPath,
                isHost: false,
                nodePaths: [ObjectIdentifier(node): cmd.rootPath]
            )
        }
    }

    /// Scan an arbitrary host over SSH (streamed `find`, read-only) — SPEC-06.
    func scanRemote(_ target: SSHTarget) {
        scanTarget = .remote(target)
        let cmd = target.command()
        let node = FSNode(name: target.host.isEmpty ? "Remote" : target.host, parent: nil)
        let scanner = CommandScanner(
            root: node, rootPath: cmd.rootPath, executable: cmd.executable, arguments: cmd.arguments,
            source: .remote(target.label))
        startBackend(
            root: node,
            scanner: scanner,
            displayPath: target.label,
            isHost: false,
            nodePaths: [ObjectIdentifier(node): cmd.rootPath]
        )
    }

    /// Shared entry for every scan flavor (host, VM, SSH). Internal — not
    /// private — so controller-level tests can drive it with a stub backend.
    func startBackend(
        root: FSNode,
        scanner: any ScanBackend,
        displayPath: String,
        isHost: Bool,
        nodePaths: [ObjectIdentifier: String]
    ) {
        // Verdicts belong to the analysis that produced them. A rescan of the
        // same root keeps them — the user is refreshing what they are working
        // on, and the marks are the work. Anything else (another disk, another
        // folder, a fresh pick after Home) is a different analysis, and carrying
        // stale colours into it would assert conclusions nobody drew about it.
        // Checked here, before `rootPath` is overwritten below.
        if displayPath.isEmpty || displayPath != rootPath { discardVerdicts() }

        // The old tree is being replaced: abort in-flight structural operations
        // (they re-check the epoch after each await), stop a sub-scan that would
        // otherwise keep re-scanning an orphaned subtree, and keep the outgoing
        // tree alive until its workers have exited.
        treeEpoch &+= 1
        activeSubScan?.cancel()
        let oldScanner = self.scanner
        let oldRoot = self.root
        cancel()
        drainingCancelledScan = false // the new tree isn't the one draining
        releaseAfterDrain(scanner: oldScanner, root: oldRoot)

        self.root = root
        self.zoomRoot = root
        self.selection = root
        self.selectedRowID = .dir(ObjectIdentifier(root))
        self.selectedRowIDs = [.dir(ObjectIdentifier(root))]
        self.expanded = [root]
        self.revealTarget = nil
        self.selectedExt = nil
        stopSearching()
        self.rootPath = displayPath
        self.rootName = root.name
        self.scanner = scanner
        self.isHostScan = isHost

        forgetOutline()
        self.nodePaths = nodePaths
        self.seedBases = Self.seedBases(root: root, nodePaths: nodePaths)
        seedsUnresolved = false
        resolveSeeds()
        stopWatching()
        self.watchPaths = isHost ? Array(nodePaths.values) : []
        self.scanStartEventID = isHost ? FSWatcher.currentEventID() : nil
        self.scanDate = nil

        totalLogical = 0; totalPhysical = 0; fileCount = 0; dirCount = 0; errorCount = 0
        filesPerSecond = 0; elapsed = 0; extRows = []
        startTime = Date(); lastSampleTime = startTime; lastSampleCount = 0; tickIndex = 0
        failureMessage = nil
        phase = .scanning

        scanner.start()
        startTimer()
        bump()
    }

    func cancel() {
        guard phase == .scanning else { stopTimer(); return }
        scanner?.cancel()
        phase = .cancelled
        refresh(final: true)
        stopTimer()
        // The cancel is cooperative: workers finish their current directory
        // before exiting. Keep structural ops refused until they all have.
        if let ds = scanner as? DirectoryScanner, !ds.isDrained {
            drainingCancelledScan = true
            let epoch = treeEpoch
            Task { @MainActor [weak self] in
                await OwnThread.run("tree") { ds.waitUntilFinished() }
                if let self, self.treeEpoch == epoch { self.drainingCancelledScan = false }
            }
        }
    }

    func rescan() {
        switch scanTarget {
        case .folder(let url): scan(url: url)
        case .volumes(let volumes): scan(volumes: volumes)
        case .vm(let machine, let scope): scanVM(machine: machine, scope: scope)
        case .remote(let target): scanRemote(target)
        case nil: break
        }
    }

    /// Discard the current scan and return to the disk-selection splash.
    func goHome() {
        // Leaving the analysis ends it: re-picking the same disk from the splash
        // starts a fresh one, not a resumption of the last session's verdicts.
        discardVerdicts()
        treeEpoch &+= 1
        activeSubScan?.cancel()
        let oldScanner = scanner
        let oldRoot = root
        oldScanner?.cancel()
        stopTimer()
        stopWatching()
        scanDate = nil
        scanner = nil
        root = nil
        zoomRoot = nil
        selection = nil
        selectedRowID = nil
        selectedRowIDs = []
        revealTarget = nil
        expanded = []
        stopSearching()
        rootPath = ""
        rootName = ""
        scanTarget = nil
        isHostScan = true
        failureMessage = nil
        phase = .idle

        totalLogical = 0; totalPhysical = 0; fileCount = 0; dirCount = 0; errorCount = 0
        filesPerSecond = 0; elapsed = 0; extRows = []
        forgetOutline(); nodePaths.removeAll()
        seedBases = [] // don't retain the whole old tree on the splash
        drainingCancelledScan = false
        releaseAfterDrain(scanner: oldScanner, root: oldRoot)
        bump()
    }

    // MARK: Outline rows (directories + lazily-listed files)

    /// A file inside a directory. Files aren't kept in the tree (RAM), so they're
    /// listed on demand per expanded folder and cached.
    struct FileItem: Equatable {
        let name: String
        let logical: Int64
        let physical: Int64
        /// UF_COMPRESSED was set — with the two sizes, enough to classify.
        let compressed: Bool
        /// The content was left in the cloud (`FSAttr.sfDataless`): a gap
        /// between the sizes that is no hole.
        var dataless = false

        var sparseExcess: Int64 { compressed || dataless ? 0 : max(0, logical - physical) }
        var compressedExcess: Int64 { compressed ? max(0, logical - physical) : 0 }
        /// Non-nil when this file's declared length dwarfs its footprint — the
        /// 512 GiB sparse snapshot that occupies 75 MiB.
        var divergence: SizeDivergence? {
            SizeDivergence.notable(onDisk: physical, apparent: logical,
                                   sparseExcess: sparseExcess, compressedExcess: compressedExcess)
        }
    }

    enum RowID: Hashable {
        case dir(ObjectIdentifier)
        case file(ObjectIdentifier, String) // parent + file name
        case note(ObjectIdentifier) // about the content of that folder
    }

    /// A flattened outline row: a directory or a file.
    struct OutlineRow: Identifiable {
        enum Kind {
            case directory(FSNode)
            case file(FileItem, parent: FSNode)
            /// What the list leaves out, in words, and its size. Nothing can be
            /// done with such a row: it isn't an item, it isn't selectable.
            case note(String, bytes: Int64?)
        }
        let kind: Kind
        let depth: Int
        let siblingMax: Int64
        let isExpandable: Bool
        let isExpanded: Bool
        let id: RowID
    }

    /// Highlighted row (dirs or files). The treemap separately uses `selection`.
    /// This is the *primary* (focused) row — the one that drives the treemap.
    var selectedRowID: RowID?
    /// Full list selection (native table multi-select), for mass actions like
    /// ⌘⌫. Always contains `selectedRowID` when non-nil. List-only; the treemap
    /// and breadcrumb track only the primary `selection`.
    var selectedRowIDs: Set<RowID> = []

    // Caches (not observed). Each entry holds its folder, so that a key can't
    // come to stand for another object while the entry is there.
    @ObservationIgnored private var sortCache: [ObjectIdentifier: (node: FSNode, sorted: [FSNode])] = [:]
    /// What the outline lists under each open folder, in order.
    @ObservationIgnored private var openFolders: [ObjectIdentifier: OpenFolder] = [:]
    /// Cached file listing per directory, tagged with the directory's direct-file
    /// count so it stays valid during a live scan and only re-enumerates the disk
    /// when that directory's contents actually changed. Items are sorted by
    /// on-disk size, and only the biggest are kept.
    private struct FileListing {
        let node: FSNode
        let count: Int64
        let items: [FileItem]
        /// Tells two listings of one folder apart without comparing them.
        let stamp = UUID()
        var lastUse = ContinuousClock.now
    }
    @ObservationIgnored private var fileCache: [ObjectIdentifier: FileListing] = [:]
    /// Folders re-read by the live refresh have their listing kept up to this many…
    private static let spareListings = 512
    /// …and beyond this many, the ones nothing has shown for a while are dropped.
    private static let maxListings = 2048
    /// Directories whose file listing is being enumerated off-main right now
    /// (prevents duplicate walks while `visibleRows()` polls at 10 Hz).
    @ObservationIgnored private var fileListingsInFlight: Set<ObjectIdentifier> = []
    /// Resolved paths for seed (root/volume) nodes, so any node's full path can be
    /// rebuilt on demand without storing a path on every node.
    @ObservationIgnored private var nodePaths: [ObjectIdentifier: String] = [:]
    /// The way back: every spelling a seed's path has, as given and with its
    /// symlinks resolved.
    @ObservationIgnored private var seedBases: [TreeQuery.Resolver.Base] = []
    /// Their symlinks are still being resolved: the scan isn't over before, since
    /// changes are reported by the resolved path.
    @ObservationIgnored private var seedsUnresolved = false

    nonisolated static let maxFilesPerFolder = 2000
    /// Rows the outline lists under one open folder, files and sub-folders
    /// together. The rest is counted in a last one.
    static let maxRowsPerFolder = 2000

    /// The sub-folders of `node` are others than before.
    private func subfoldersChanged(of node: FSNode) {
        openFolders[ObjectIdentifier(node)] = nil
        forgetOrder()
        treeChanges.structure = true
    }

    /// Paths of the folders taken out of the tree since the last `purgeCaches`.
    @ObservationIgnored private var goneFolders: Set<Substring> = []

    /// Forget what the caches hold about folders that left the tree. The others
    /// keep their files on screen instead of losing them for the time of a read.
    /// Goes through all of them: once for a batch, not for each folder in it.
    private func purgeCaches() {
        guard !goneFolders.isEmpty else { return }
        pruneExtSnapshots(under: goneFolders)
        goneFolders.removeAll()
        openFolders = openFolders.filter { isInTree($0.value.node) }
        fileCache = fileCache.filter { isInTree($0.value.node) }
        if let folder = revealed, !isInTree(folder) { revealed = nil }
    }

    private func isInTree(_ node: FSNode) -> Bool {
        var current = node
        while let parent = current.parent { current = parent }
        return current === root
    }

    /// The tree is another one, or none: hold on to nothing of the last.
    private func forgetOutline() {
        sortCache.removeAll(); fileCache.removeAll(); openFolders.removeAll()
        rowsCache = nil
        revealed = nil
        goneFolders.removeAll()
        treeChanges = TreeChanges()
    }

    /// Sizes changed: every order made from them is out of date.
    private func forgetOrder() {
        sortCache.removeAll()
        rowOrder &+= 1
    }

    func isExpanded(_ node: FSNode) -> Bool { expanded.contains(node) }

    func toggleExpanded(_ node: FSNode) {
        if expanded.contains(node) { expanded.remove(node) } else { expanded.insert(node) }
    }

    func selectDirectory(_ node: FSNode) {
        selection = node
        selectedRowID = .dir(ObjectIdentifier(node))
        selectedRowIDs = [selectedRowID!]
    }

    func selectFile(_ file: FileItem, parent: FSNode) {
        selection = parent
        selectedRowID = .file(ObjectIdentifier(parent), file.name)
        selectedRowIDs = [selectedRowID!]
    }

    /// Apply a multi-row selection coming from the native list. `primary` (the
    /// focused/last-clicked row) drives the treemap selection; the full set drives
    /// mass actions (⌘⌫). Kept distinct from `selectDirectory` so a multi-select
    /// isn't collapsed to a single row.
    func setListSelection(_ ids: Set<RowID>, primary: OutlineRow?) {
        selectedRowIDs = ids
        guard let primary else { selection = nil; selectedRowID = nil; return }
        switch primary.kind {
        case .directory(let node):
            selection = node
            selectedRowID = .dir(ObjectIdentifier(node))
        case .file(_, let parent):
            selection = parent
            selectedRowID = primary.id
        case .note:
            break
        }
    }

    /// Children sorted by on-disk size, cached after the scan so repeated
    /// outline rebuilds are O(1) lookups, not sorts.
    func sortedChildren(_ node: FSNode) -> [FSNode] {
        let children = node.children
        if phase == .scanning {
            return TreeQuery.largest(children, limit: children.count) { $0.sizeOnDisk }
        }
        let key = ObjectIdentifier(node)
        if let cached = sortCache[key], cached.sorted.count == children.count { return cached.sorted }
        let sorted = TreeQuery.largest(children, limit: children.count) { $0.sizeOnDisk }
        sortCache[key] = (node, sorted)
        return sorted
    }

    /// Files directly inside `node`, enumerated on demand and cached (capped to
    /// the largest N so a giant folder can't blow up memory or the row count).
    func filesIn(_ node: FSNode) -> [FileItem] {
        // VM scans enumerate over SSH; we don't re-shell per expanded folder.
        guard isHostScan else { return [] }
        let key = ObjectIdentifier(node)
        let count = node.directFileCount
        // Valid as long as the folder's file count is unchanged — true across the
        // 10 Hz refresh during a scan (a folder's files are set once, atomically)
        // and forever after it.
        if let cached = fileCache[key], cached.count == count {
            fileCache[key]?.lastUse = .now
            return cached.items
        }

        // Cache miss: enumerate off the main actor — a 100k-file folder or a slow
        // network volume must not beach-ball the UI — and repaint when it lands.
        // Callers get an empty placeholder for the frame or two it takes.
        guard count > 0 else {
            fileCache[key] = FileListing(node: node, count: count, items: [])
            return []
        }
        guard let dirPath = path(for: node) else { return [] } // no longer in the tree
        guard !fileListingsInFlight.contains(key) else { return [] }
        fileListingsInFlight.insert(key)
        let epoch = treeEpoch
        Task { @MainActor in
            let items = await OwnThread.run("tree") {
                Self.biggest(DatalessPolicy.withoutDownloading { Self.enumerateFiles(dirPath: dirPath) })
            }
            self.fileListingsInFlight.remove(key)
            guard epoch == self.treeEpoch, !node.isDetached else { return }
            // The folder changed while it was being listed: these items describe
            // neither state. The repaint asks again.
            if node.directFileCount == count {
                self.dropOldListings()
                self.fileCache[key] = FileListing(node: node, count: count, items: items)
            }
            self.showListings()
        }
        return []
    }

    /// Listings land one by one, dozens at a time when a map zooms in: they are
    /// shown together.
    private func showListings() {
        guard !listingsToShow else { return }
        listingsToShow = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(20))
            self.listingsToShow = false
            self.bump()
        }
    }
    @ObservationIgnored private var listingsToShow = false

    private func dropOldListings() {
        guard fileCache.count >= Self.maxListings else { return }
        let limit = ContinuousClock.now - .seconds(30)
        fileCache = fileCache.filter { $0.value.lastUse > limit || openFolders[$0.key] != nil }
    }

    /// The part of a listing that is kept, biggest first.
    nonisolated private static func biggest(_ items: [FileItem]) -> [FileItem] {
        TreeQuery.largest(items, limit: maxFilesPerFolder) { $0.physical }
    }

    /// Blocking directory read behind `filesIn` — runs on a detached task.
    nonisolated private static func enumerateFiles(dirPath: String) -> [FileItem] {
        var items: [FileItem] = []
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { return items }
        let bufSize = 64 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        enumerateDirectory(fd: fd, buffer: buf, bufferSize: bufSize) { entry in
            guard !entry.isDirectory else { return }
            let name = String(decoding: UnsafeRawBufferPointer(start: entry.name, count: entry.nameLength), as: UTF8.self)
            items.append(FileItem(name: name, logical: entry.logicalSize, physical: entry.physicalSize,
                                  compressed: entry.isCompressed, dataless: entry.isDataless))
        }
        buf.deallocate()
        close(fd)
        return items
    }

    /// Full filesystem path of a node, rebuilt from the nearest seed path.
    func path(for node: FSNode) -> String? {
        var components: [String] = []
        var cur: FSNode? = node
        while let n = cur {
            if let base = nodePaths[ObjectIdentifier(n)] {
                var p = base
                for c in components.reversed() {
                    p = (p == "/" ? "/" : p + "/") + c
                }
                return p
            }
            components.append(n.name)
            cur = n.parent
        }
        return nil
    }

    func path(forFile file: FileItem, parent: FSNode) -> String? {
        guard let base = path(for: parent) else { return nil }
        return (base == "/" ? "/" : base + "/") + file.name
    }

    // MARK: LLM verdicts (SPEC-14 §3.5)

    /// Verdicts keyed by node, for the renderers — rebuilt from `verdictPaths`
    /// whenever the tree changes.
    @ObservationIgnored private(set) var verdictsByNode: [ObjectIdentifier: VerdictNote] = [:]
    /// The source of truth. Paths survive what node identity does not: SPEC-02
    /// `invalidate` rebuilds a subtree as *fresh objects*, and a verdict that
    /// silently migrated to the wrong node would be worse than losing it.
    @ObservationIgnored private var verdictPaths: [String: VerdictNote] = [:]
    /// Bumped so views redraw; separate from `version`, which means "the tree
    /// changed" and would re-run layout for a recolour.
    private(set) var verdictVersion = 0
    /// Observable so the menu can enable "Clear" without reaching into the map.
    private(set) var verdictCount = 0
    /// Every ancestor of an annotated node — what the outline needs to place a
    /// mark that sits eight levels down without listing everything in between.
    @ObservationIgnored private var verdictAncestry: Set<ObjectIdentifier> = []
    /// Outline filter: show only what an assistant marked. Off whenever there is
    /// nothing marked, so the list can never come up mysteriously empty.
    var showVerdictsOnly = false
    /// Whether the first mark of this batch already switched the filter on.
    /// Without it, a user who turns the filter *off* mid-analysis would have it
    /// turned back on by the session's next mark — the app arguing with them.
    @ObservationIgnored private var didAutoFilter = false

    /// A node's verdict, inherited from the nearest annotated ancestor: marking
    /// `~/Library/Caches` has to paint the region, not one tile inside it.
    func verdict(for node: FSNode) -> VerdictNote? {
        guard !verdictsByNode.isEmpty else { return nil }
        var current: FSNode? = node
        while let n = current {
            if let note = verdictsByNode[ObjectIdentifier(n)] { return note }
            current = n.parent
        }
        return nil
    }

    /// Returns the resolved path, or `nil` when it isn't in the scanned tree —
    /// the caller reports that rather than annotating nothing silently.
    @discardableResult
    func annotate(path: String, verdict: Verdict, reason: String) -> String? {
        guard let node = node(at: path), let resolved = self.path(for: node) else { return nil }
        let wasEmpty = verdictPaths.isEmpty
        verdictPaths[resolved] = VerdictNote(verdict: verdict, reason: reason)
        rebindVerdicts()
        // The first mark of a run switches the outline to it. A session marks as
        // it goes, and one folder highlighted eight levels down a 335 k-folder
        // tree is a finding nobody sees — this makes the analysis visible while
        // it happens. Once only: after that the toggle is the user's.
        if wasEmpty, !didAutoFilter {
            didAutoFilter = true
            showVerdictsOnly = true
        }
        return resolved
    }

    func clearVerdicts() {
        guard !verdictPaths.isEmpty else { return }
        discardVerdicts()
    }

    /// Forget every mark. Unlike `rebindVerdicts` this touches no nodes, so it is
    /// safe to call mid-teardown, while the tree is being replaced.
    private func discardVerdicts() {
        guard !verdictPaths.isEmpty else { return }
        verdictPaths.removeAll()
        verdictsByNode = [:]
        verdictAncestry = []
        verdictCount = 0
        didAutoFilter = false // the next run gets the same courtesy
        showVerdictsOnly = false
        verdictVersion &+= 1
    }

    /// Re-resolve every annotated path against the current tree. Cheap — there
    /// are tens of verdicts, not thousands — so it runs on every tree bump
    /// rather than trying to detect which subtree moved.
    private func rebindVerdicts() {
        var resolved: [ObjectIdentifier: VerdictNote] = [:]
        var ancestry: Set<ObjectIdentifier> = []
        for (path, note) in verdictPaths {
            guard let node = node(at: path) else { continue }
            resolved[ObjectIdentifier(node)] = note
            var parent = node.parent
            while let n = parent {
                // Stop early where an ancestor is already recorded: with many
                // marks under one tree this turns a quadratic walk into a linear
                // one.
                if !ancestry.insert(ObjectIdentifier(n)).inserted { break }
                parent = n.parent
            }
        }
        verdictsByNode = resolved
        verdictAncestry = ancestry
        // Counts what actually resolved against *this* tree, not what is stored.
        // Scanning another disk leaves the paths behind — durable, so they come
        // back if the user returns — but a filter button offering to hide
        // everything down to nothing is a button that lies.
        verdictCount = resolved.count
        if resolved.isEmpty { showVerdictsOnly = false }
        verdictVersion &+= 1
    }

    // MARK: LLM briefing (SPEC-14 §3.7)

    /// Markdown digest of what the user is currently looking at — the zoom root,
    /// not necessarily the whole scan — budgeted to fit a chat context.
    ///
    /// `nil` when there is nothing scanned yet. Available mid-scan too: the tree
    /// is consistent at any tick (sizes are atomics propagated as directories
    /// complete), it is simply incomplete, which the header's timing line makes
    /// visible.
    /// Written off the main actor: a digest of a folder of a million others reads
    /// all of them.
    func llmBriefing(maxNodes: Int = 300) async -> String? {
        guard let root else { return nil }
        let target = zoomRoot ?? root
        let whole = target === root
        let title = whole ? rootName : target.name
        let path = self.path(for: target) ?? rootPath
        // Only the scan-wide directory count is tracked; a subtree's would be
        // a fresh walk for one header number.
        let folders = whole ? dirCount : nil
        // `extRows` is scanner-global and exact; a subtree gets the
        // reconstructed estimate instead, labelled as such by the renderer.
        // There is no exact third option — no per-directory extension table
        // survives the scan, by design.
        let types = whole ? extRows : nil
        let (skipped, counting, date, duration) = (errorCount, countingMode, scanDate, elapsed)
        // The whole tree is held: a folder replaced meanwhile is still whole.
        return await Task.detached(priority: .userInitiated) {
            defer { withExtendedLifetime(root) {} }
            let snapshot = TreeDigest.Snapshot(
                title: title,
                path: path,
                isWholeScan: whole,
                onDisk: target.sizeOnDisk,
                apparent: target.sizeApparent,
                files: target.fileCount.load(ordering: .relaxed),
                folders: folders,
                skipped: skipped,
                counting: counting,
                scanDate: date,
                elapsed: duration,
                types: types ?? TreeQuery.approximateTypes(of: target))
            return TreeDigest.briefing(root: target, snapshot: snapshot, options: .init(maxNodes: maxNodes))
        }.value
    }

    /// Puts `llmBriefing()` on the general pasteboard. Returns false when there
    /// was nothing to copy, so the caller can stay silent instead of clearing the
    /// user's clipboard for no reason.
    @discardableResult
    func copyLLMBriefing() async -> Bool {
        guard let text = await llmBriefing() else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return true
    }

    /// Resolve a filesystem path back to its directory node by walking from the
    /// nearest seed. Used to re-bind navigation state after `invalidate` rebuilds
    /// a subtree's nodes as fresh objects (their identities change, paths don't).
    func node(at target: String) -> FSNode? {
        guard let hit = resolveNode(toPath: target), hit.exact else { return nil }
        return hit.node
    }

    /// Deepest *existing* directory node on `target`'s path — the node to mark
    /// dirty / re-scan when a change lands anywhere under it. Unlike `node(at:)`,
    /// it returns the last matching ancestor instead of `nil` when the tail isn't
    /// in the tree (e.g. a change in a file, or in a folder created since the scan).
    func nearestNode(toPath target: String) -> FSNode? {
        resolveNode(toPath: target)?.node
    }

    /// The node whose path *is* `path`, spelled as the tree spells it. No
    /// symlink is followed: for a deletion, or a re-scan decided earlier, a
    /// folder since replaced by a link must not lead to the link's target.
    private func node(atTreePath path: String) -> FSNode? {
        var resolver = resolver
        guard let hit = resolver.lookUp(path), hit.exact, hit.path == path else { return nil }
        return hit.node
    }

    private func resolveNode(toPath target: String) -> TreeQuery.Resolver.Hit? {
        var resolver = resolver
        return resolver.resolve(target)
    }

    /// Path → node, over every spelling a starting point has.
    private var resolver: TreeQuery.Resolver { .init(bases: seedBases, followsLinks: isHostScan) }

    /// The starting points as they were given. What their symlinks resolve to is
    /// asked for off the main actor (`resolveSeeds`): it may be a network volume
    /// that no longer answers.
    private static func seedBases(root: FSNode, nodePaths: [ObjectIdentifier: String]) -> [TreeQuery.Resolver.Base] {
        ([root] + root.children).compactMap { node in
            nodePaths[ObjectIdentifier(node)].map { .init(node: node, path: $0, treePath: $0) }
        }
    }

    private func resolveSeeds() {
        let given = seedBases
        guard isHostScan, !given.isEmpty else { return }
        seedsUnresolved = true
        let epoch = treeEpoch
        Task { @MainActor in
            // Unanswered, the path as given has to do.
            let resolved = await OwnThread.run("tree", within: 10) {
                given.map { TreeQuery.canonicalPath($0.path) }
            } ?? given.map(\.path)
            guard epoch == self.treeEpoch else { return }
            for (base, path) in zip(given, resolved) where path != base.path {
                self.seedBases.append(.init(node: base.node, path: path, treePath: base.treePath))
            }
            self.seedsUnresolved = false
        }
    }

    // MARK: Outline rows

    /// What the outline lists under one open folder.
    private struct OpenFolder {
        enum Entry { case folder(FSNode), file(FileItem) }
        let node: FSNode
        /// What it was made from, to know when it has to be made again.
        let children: Int
        let files: UUID?
        let pinned: Set<ObjectIdentifier>
        let order: Int
        var entries: [Entry]
        /// Items that aren't listed: too many, or files nobody could read.
        var hiddenFolders: Int64
        var hiddenFiles: Int64
    }

    /// Bumped when the rows may take the order their sizes give them now. Sizes
    /// move ten times a second during a scan; rows that did too would slip away
    /// from under the pointer.
    @ObservationIgnored private var rowOrder = 0
    @ObservationIgnored private var lastReorder = ContinuousClock.now
    @ObservationIgnored private var listInUseUntil = ContinuousClock.now
    @ObservationIgnored private var reorderScheduled = false
    /// How often the rows are put in order during a scan…
    private static let reorderInterval: Duration = .seconds(1)
    /// …and for how long they stay where they are once the outline was used.
    @ObservationIgnored var listUseDelay: Duration = .seconds(3)

    /// Someone is pointing at the outline, or moving in it: rows keep their place
    /// until that stops.
    func noteListUse() { listInUseUntil = .now + listUseDelay }
    private var listIsInUse: Bool { ContinuousClock.now < listInUseUntil }

    /// Folder last revealed from a map: listed even among the ones too small to be.
    @ObservationIgnored private var revealed: FSNode?

    private func contents(of node: FSNode) -> OpenFolder {
        let key = ObjectIdentifier(node)
        let children = node.children
        let fileCount = node.directFileCount
        let files = filesIn(node)
        let listing = fileCache[key].flatMap { $0.count == fileCount ? $0.stamp : nil }
        // Someone opened it, or came to it from a map: it can't be left out.
        var pinned: Set<ObjectIdentifier> = []
        if children.count + files.count > Self.maxRowsPerFolder {
            for folder in expanded.union([revealed].compactMap { $0 }) where folder.parent === node {
                pinned.insert(ObjectIdentifier(folder))
            }
        }
        if var known = openFolders[key], known.node === node, known.files == listing, known.pinned == pinned {
            let sameItems = known.children == children.count
            if sameItems, known.order == rowOrder || listIsInUse {
                if known.order != rowOrder { scheduleReorder() }
                return known
            }
            // Sub-folders that came in since (a streamed scan lists them one by
            // one) go at the end until the rows are put in order.
            if !sameItems, children.count > known.children, known.order == rowOrder || listIsInUse,
               known.entries.count + children.count - known.children <= Self.maxRowsPerFolder {
                known.entries += TreeQuery.largest(Array(children[known.children...]), limit: Self.maxRowsPerFolder) {
                    $0.sizeOnDisk
                }.map { .folder($0) }
                known = OpenFolder(node: node, children: children.count, files: listing,
                                   pinned: pinned, order: known.order, entries: known.entries,
                                   hiddenFolders: known.hiddenFolders, hiddenFiles: known.hiddenFiles)
                openFolders[key] = known
                return known
            }
        }
        let made = Self.openFolder(node, children: children, files: files, fileCount: fileCount,
                                   listing: listing, pinned: pinned, order: rowOrder)
        openFolders[key] = made
        return made
    }

    private static func openFolder(_ node: FSNode, children: [FSNode], files: [FileItem], fileCount: Int64,
                                   listing: UUID?, pinned: Set<ObjectIdentifier>, order: Int) -> OpenFolder {
        // Files occupying zero blocks are dropped — a space tool has nothing to
        // say about them (macOS marker files like `.localized`, empty locks…).
        // Sorted descending → the zero tail is a prefix cut, not a filter pass.
        let shownFiles = files.prefix { $0.physical > 0 }
        var folders = TreeQuery.largest(children, limit: maxRowsPerFolder) { $0.sizeOnDisk }
        if !pinned.isEmpty {
            let listed = Set(folders.map { ObjectIdentifier($0) })
            folders += children.filter { pinned.contains(ObjectIdentifier($0)) && !listed.contains(ObjectIdentifier($0)) }
        }
        // Merge folders + files by size, biggest first, sizes read once.
        let sizes = folders.map(\.sizeOnDisk)
        var entries: [OpenFolder.Entry] = []
        entries.reserveCapacity(min(maxRowsPerFolder, folders.count + shownFiles.count))
        var (folder, file, listedFiles) = (0, 0, 0)
        while folder < folders.count || file < shownFiles.count {
            if file >= shownFiles.count || (folder < folders.count && sizes[folder] >= shownFiles[file].physical) {
                if entries.count < maxRowsPerFolder || pinned.contains(ObjectIdentifier(folders[folder])) {
                    entries.append(.folder(folders[folder]))
                }
                folder += 1
            } else {
                if entries.count < maxRowsPerFolder { entries.append(.file(shownFiles[file])); listedFiles += 1 }
                file += 1
            }
        }
        // A listing holds every file or the biggest ones. The empty ones are left
        // out on purpose, and not worth a word.
        let empty = files.count == Int(fileCount) ? files.count - shownFiles.count : 0
        return OpenFolder(
            node: node, children: children.count, files: listing, pinned: pinned, order: order,
            entries: entries,
            hiddenFolders: Int64(children.count - (entries.count - listedFiles)),
            hiddenFiles: listing != nil ? max(0, fileCount - Int64(listedFiles + empty)) : 0)
    }

    /// Rows were left where they are for someone using the outline: put them in
    /// order once that is over. During a scan the next tick does it.
    private func scheduleReorder() {
        guard phase != .scanning, !reorderScheduled else { return }
        reorderScheduled = true
        Task { @MainActor [weak self] in
            while let self, self.listIsInUse { try? await Task.sleep(until: self.listInUseUntil) }
            guard let self else { return }
            self.reorderScheduled = false
            self.listVersion &+= 1
        }
    }

    /// What `visibleRows` depends on. Moving the selection isn't in there: the
    /// arrow keys must not cost a walk through every open folder.
    private struct RowsKey: Equatable {
        let version, listVersion: UInt64
        let verdictVersion: Int
        let verdictsOnly, searching: Bool
        let expanded: Set<FSNode>
        let revealed: ObjectIdentifier?
    }
    @ObservationIgnored private var rowsCache: (key: RowsKey, rows: [OutlineRow])?

    /// Visible outline rows (root + descendants of expanded nodes), with each
    /// expanded folder's files mixed in, biggest-first. O(visible), not O(tree).
    func visibleRows() -> [OutlineRow] {
        guard let root else { rowsCache = nil; return [] }
        let key = RowsKey(version: version, listVersion: listVersion, verdictVersion: verdictVersion,
                          verdictsOnly: showVerdictsOnly, searching: isSearching, expanded: expanded,
                          revealed: revealed.map { ObjectIdentifier($0) })
        if let rowsCache, rowsCache.key == key { return rowsCache.rows }
        let rows = makeRows(root)
        rowsCache = (key, rows)
        return rows
    }

    private func makeRows(_ root: FSNode) -> [OutlineRow] {
        // Search mode: show only the pruned path tree (matches + ancestors),
        // fully expanded, directories only.
        if isSearching, let found {
            guard !found.matches.isEmpty else { return [] }
            var rows = prunedRows(root) { found.branches[ObjectIdentifier($0)] ?? [] }
            if found.hidden > 0 {
                rows.append(OutlineRow(
                    kind: .note("\(Format.count(Int64(found.hidden))) smaller folders match too — type more to narrow",
                                bytes: nil),
                    depth: 0, siblingMax: 1, isExpandable: false, isExpanded: false, id: .note(ObjectIdentifier(root))))
            }
            return rows
        }

        // Verdicts-only: the same pruned-tree shape search uses — the marked
        // folders plus the ancestors needed to place them, fully expanded, and
        // nothing below a mark (its contents are not the finding, it is).
        if showVerdictsOnly, !verdictsByNode.isEmpty {
            return prunedRows(root) { node in
                guard verdictsByNode[ObjectIdentifier(node)] == nil else { return [] }
                return node.children.filter {
                    verdictAncestry.contains(ObjectIdentifier($0)) || verdictsByNode[ObjectIdentifier($0)] != nil
                }
            }
        }

        var out: [OutlineRow] = []
        out.reserveCapacity(256)
        var open: Set<ObjectIdentifier> = []

        func walk(_ node: FSNode, depth: Int, siblingMax: Int64) {
            let isOpen = expanded.contains(node)
            let hasContent = node.childCount > 0 || node.directFileCount > 0
            out.append(OutlineRow(
                kind: .directory(node),
                depth: depth,
                siblingMax: siblingMax,
                isExpandable: node.isDirectory && hasContent,
                isExpanded: isOpen,
                id: .dir(ObjectIdentifier(node))
            ))
            guard isOpen else { return }

            open.insert(ObjectIdentifier(node))
            let folder = contents(of: node)
            var childMax: Int64 = 1
            var listed: Int64 = 0
            for entry in folder.entries {
                let size = switch entry {
                case .folder(let child): child.sizeOnDisk
                case .file(let file): file.physical
                }
                childMax = max(childMax, size)
                listed += size
            }
            for entry in folder.entries {
                switch entry {
                case .folder(let child): walk(child, depth: depth + 1, siblingMax: childMax)
                case .file(let file):
                    out.append(OutlineRow(
                        kind: .file(file, parent: node),
                        depth: depth + 1,
                        siblingMax: childMax,
                        isExpandable: false,
                        isExpanded: false,
                        id: .file(ObjectIdentifier(node), file.name)
                    ))
                }
            }
            if folder.hiddenFolders + folder.hiddenFiles > 0 {
                out.append(OutlineRow(
                    kind: .note(Self.omission(folders: folder.hiddenFolders, files: folder.hiddenFiles),
                                bytes: max(0, node.sizeOnDisk - listed)),
                    depth: depth + 1, siblingMax: childMax, isExpandable: false, isExpanded: false,
                    id: .note(ObjectIdentifier(node))))
            }
        }
        walk(root, depth: 0, siblingMax: max(root.sizeOnDisk, 1))
        if openFolders.count > open.count { openFolders = openFolders.filter { open.contains($0.key) } }
        return out
    }

    /// A tree cut down to some branches, all of them open.
    private func prunedRows(_ root: FSNode, branches: (FSNode) -> [FSNode]) -> [OutlineRow] {
        var out: [OutlineRow] = []
        func walk(_ node: FSNode, depth: Int, siblingMax: Int64) {
            // Results are a little older than the tree: what left it isn't listed.
            let kids = branches(node).filter { !$0.isDetached }
            out.append(OutlineRow(
                kind: .directory(node), depth: depth, siblingMax: siblingMax,
                isExpandable: false, isExpanded: !kids.isEmpty, id: .dir(ObjectIdentifier(node))))
            let sorted = TreeQuery.largest(kids, limit: kids.count) { $0.sizeOnDisk }
            let childMax = max(sorted.first?.sizeOnDisk ?? 1, 1)
            for kid in sorted { walk(kid, depth: depth + 1, siblingMax: childMax) }
        }
        walk(root, depth: 0, siblingMax: max(root.sizeOnDisk, 1))
        return out
    }

    private static func omission(folders: Int64, files: Int64) -> String {
        let what = files == 0 ? "folder" : (folders == 0 ? "file" : "item")
        return "\(Format.count(folders + files)) more \(what)\(folders + files == 1 ? "" : "s")"
    }

    func expandAncestors(of node: FSNode) {
        var parent = node.parent
        while let cur = parent {
            expanded.insert(cur)
            parent = cur.parent
        }
    }

    /// Select a node coming from the treemap; expand its ancestors and scroll it
    /// into view in the outline.
    func reveal(_ node: FSNode) {
        expandAncestors(of: node)
        selection = node
        selectedRowID = .dir(ObjectIdentifier(node))
        selectedRowIDs = [selectedRowID!]
        revealed = node
        revealTarget = node
    }

    // MARK: File operations (context menu)

    func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func openItem(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Rows whose on-disk removal is in flight (the list dims them meanwhile).
    private(set) var deletingRows: Set<RowID> = []
    func isDeleting(_ id: RowID) -> Bool { deletingRows.contains(id) }
    /// Something is being deleted, or waiting to be: quitting now would stop it
    /// where it stands.
    var isRemoving: Bool { !deletingRows.isEmpty }

    /// What a confirmation was asked about, by path: the tree may be reconciled
    /// while the dialog is open.
    struct DeletionTarget: Equatable, Sendable {
        let path: String
        let name: String
        let isDirectory: Bool
        let bytes: Int64
    }

    /// How a deletion ended. The text is a sentence to show as it is.
    enum RemovalOutcome: Equatable, Sendable {
        case removed
        /// Nothing was touched.
        case refused(String)
        case failed(String)
    }

    /// Where a deletion was asked for, as the journal records it.
    enum DeletionOrigin: String, Sendable { case window, terminal }

    /// Where deletions are recorded. Tests replace it: the real one is the
    /// user's log.
    @ObservationIgnored var journal: (CleanupJournal.Entry) -> Void = { CleanupJournal.append($0) }

    /// `nil` when there is nothing to delete behind the row: the root of the
    /// scan, a disk of a multi-disk scan, a folder of another machine, or one
    /// that is no longer in the tree.
    func deletionTarget(directory: FSNode) -> DeletionTarget? {
        guard isHostScan, !isScanRoot(directory), let path = path(for: directory) else { return nil }
        return DeletionTarget(path: path, name: directory.name, isDirectory: true, bytes: directory.sizeOnDisk)
    }

    func deletionTarget(file: FileItem, parent: FSNode) -> DeletionTarget? {
        guard isHostScan, let path = path(forFile: file, parent: parent) else { return nil }
        return DeletionTarget(path: path, name: file.name, isDirectory: false, bytes: file.physical)
    }

    func deletionTarget(for row: OutlineRow) -> DeletionTarget? {
        switch row.kind {
        case .note: return nil
        case .directory(let node): return deletionTarget(directory: node)
        case .file(let file, let parent): return deletionTarget(file: file, parent: parent)
        }
    }

    private func isScanRoot(_ node: FSNode) -> Bool {
        node === root || nodePaths[ObjectIdentifier(node)] != nil
    }

    /// A deletion under way, for whoever is waiting for it.
    struct RemovalProgress: Equatable, Sendable {
        let permanently: Bool
        /// The item being dealt with, its rank, and how many there are.
        var name: String
        var rank = 1
        let count: Int
        /// Files and folders deleted so far, out of how many, for a folder that is
        /// deleted for good. A move to the Trash is over in one step.
        var done: Int64 = 0
        var total: Int64 = 0
        var isStopping = false
    }
    private(set) var removal: RemovalProgress?
    @ObservationIgnored private var removalWatch: RemovalWatch?

    /// Stop after the item being moved, or in the middle of a folder being deleted
    /// for good: what is gone is gone, the rest stays.
    func stopRemoval() {
        removal?.isStopping = true
        removalWatch?.stop()
    }

    /// Trash or delete what the user confirmed. Waits for a refresh in progress
    /// instead of failing because of it, then looks the item up again: what was
    /// confirmed is a path, and only that path, still holding the same kind of
    /// thing, is touched. Recorded in the journal before and after.
    func remove(_ target: DeletionTarget, permanently: Bool,
                origin: DeletionOrigin = .window) async -> RemovalOutcome {
        await remove([target], permanently: permanently, origin: origin).first
            ?? .refused(Self.interrupted(target.name))
    }

    /// The same for several items, as one operation that can be stopped: there is
    /// one outcome for each item that was dealt with.
    func remove(_ targets: [DeletionTarget], permanently: Bool,
                origin: DeletionOrigin = .window) async -> [RemovalOutcome] {
        guard isHostScan else {
            return targets.map { .refused("“\($0.name)” is on another machine: this scan is read-only.") }
        }
        guard let first = targets.first else { return [] }
        let epoch = treeEpoch
        // Dimmed from now on: the wait is part of the deletion.
        let rows = rowIDs(of: targets)
        deletingRows.formUnion(rows)
        defer { deletingRows.subtract(rows) }

        await acquireStructuralOp()
        defer { releaseStructuralOp() }
        let next = neighbour(of: rows)
        removal = RemovalProgress(permanently: permanently, name: first.name, count: targets.count)
        defer { removal = nil }
        var aftermath = RemovalAftermath()
        var outcomes: [RemovalOutcome] = []
        for (index, target) in targets.enumerated() {
            if removal?.isStopping == true { break }
            removal?.rank = index + 1
            removal?.name = target.name
            outcomes.append(await remove(target, permanently: permanently, origin: origin,
                                         epoch: epoch, aftermath: &aftermath))
            publish(ifDue: true)
        }
        guard epoch == treeEpoch else { return outcomes }
        await settle(aftermath)
        guard epoch == treeEpoch else { return outcomes }
        if selectedRowIDs.isEmpty, let next { select(next) }
        publish()
        return outcomes
    }

    /// What deletions leave to put right in the tree, once for all of them.
    private struct RemovalAftermath {
        /// Files deleted, by the path of their folder: it is read again, once.
        var files: [String: [FileItem]] = [:]
        /// Folders whose content is still to be taken out of the File-types table,
        /// by where they are now.
        var folders: [(path: String?, booked: SizeDelta)] = []
    }

    /// One of the items of `remove`, the structural operation being held.
    private func remove(_ target: DeletionTarget, permanently: Bool, origin: DeletionOrigin,
                        epoch: UInt64, aftermath: inout RemovalAftermath) async -> RemovalOutcome {
        let name = "“\(target.name)”"
        guard epoch == treeEpoch, root != nil else { return .refused(Self.interrupted(target.name)) }
        guard canModifyTree else {
            return .refused("\(name) can't be deleted before the scan has stopped. Try again in a moment.")
        }
        let folder = target.isDirectory
            ? node(atTreePath: target.path).flatMap { isScanRoot($0) ? nil : $0 }
            : node(atTreePath: Self.parentPath(of: target.path))
        guard let folder else {
            return .refused("\(name) is no longer in the scan: it was moved or deleted in the meantime.")
        }
        let kind = await OwnThread.run("tree") { Self.kindOnDisk(target.path) }
        guard epoch == treeEpoch else { return .refused(Self.interrupted(target.name)) }
        guard let kind else {
            return .refused("\(name) is no longer on the disk: it was moved or deleted in the meantime.")
        }
        guard kind.isDirectory == target.isDirectory else {
            return .refused("\(name) is no longer a \(target.isDirectory ? "folder" : "file"): "
                + "something else took its place, and nothing was deleted.")
        }

        var entry = CleanupJournal.Entry(
            targetID: "\(origin.rawValue)-\(permanently ? "delete" : "trash")",
            engine: permanently ? "unlink" : "trash", paths: [target.path], bytesBefore: target.bytes)
        let started = entry.started
        let outcome: RemovalOutcome
        if target.isDirectory {
            outcome = await removeDirectory(folder, permanently: permanently, aftermath: &aftermath) { journal(started) }
        } else {
            let file = FileItem(name: target.name, logical: target.bytes, physical: target.bytes, compressed: false)
            outcome = await removeFile(file, parent: folder, permanently: permanently, aftermath: &aftermath) {
                journal(started)
            }
        }
        switch outcome {
        case .refused: return outcome // before the disk was touched: nothing to record
        case .removed: entry.removed = 1
        case .failed(let reason):
            entry.failed = 1
            entry.diagnostic = reason
            // A folder can have been deleted in part, and was read again if so.
            entry.bytesAfter = target.isDirectory && permanently && epoch == treeEpoch
                ? (node(atTreePath: target.path)?.sizeOnDisk ?? 0)
                : entry.bytesBefore
        }
        entry.timestamp = .init()
        journal(entry)
        return outcome
    }

    private func rowIDs(of targets: [DeletionTarget]) -> Set<RowID> {
        var resolver = resolver
        return Set(targets.compactMap { target in
            let folder = target.isDirectory ? target.path : Self.parentPath(of: target.path)
            guard let hit = resolver.lookUp(folder), hit.exact else { return nil }
            let id = ObjectIdentifier(hit.node)
            return target.isDirectory ? .dir(id) : .file(id, target.name)
        })
    }

    /// The row to move to once `gone` are: the one after them in the same folder,
    /// or the one before. Never the folder they were in — pressing ⌘⌫ once too
    /// often must not take the whole of it.
    private func neighbour(of gone: Set<RowID>) -> OutlineRow? {
        guard let rows = rowsCache?.rows, let last = rows.lastIndex(where: { gone.contains($0.id) }) else { return nil }
        let depth = rows[last].depth
        func fits(_ row: OutlineRow) -> Bool {
            if case .note = row.kind { return false }
            return row.depth == depth && !gone.contains(row.id)
        }
        return rows[(last + 1)...].prefix { $0.depth >= depth }.first(where: fits)
            ?? rows[..<last].reversed().prefix { $0.depth >= depth }.first(where: fits)
    }

    private func select(_ row: OutlineRow) {
        switch row.kind {
        case .directory(let node): if isInTree(node) { selectDirectory(node) }
        case .file(let file, let parent): if isInTree(parent) { selectFile(file, parent: parent) }
        case .note: break
        }
    }

    private static func parentPath(of path: String) -> String {
        guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    private static func interrupted(_ name: String) -> String {
        "The scan was closed or restarted before “\(name)” could be deleted. Nothing was deleted."
    }

    /// What is at `path` right now, links not followed. `nil` when nothing is.
    nonisolated private static func kindOnDisk(_ path: String) -> (isDirectory: Bool, links: Int)? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return (st.st_mode & S_IFMT == S_IFDIR, Int(st.st_nlink))
    }

    /// Trash or delete a directory. The disk I/O runs off the main thread (a big
    /// `node_modules` no longer beach-balls the UI); the tree/aggregate updates
    /// are applied back on the main actor once it succeeds.
    ///
    /// Refuses on non-host scans — the node's path is a *remote* path, and
    /// FileManager would hit whatever sits at that same path on the local disk —
    /// mid-scan (J4.4: the scanner's thread pool is still mutating these nodes;
    /// totals would corrupt), while another deletion runs, and for a node that is
    /// no longer in the tree — before or after waiting for a refresh in progress.
    /// The UI disables these cases, but the model must not rely on every entry
    /// point remembering to. Interfaces call `remove(_:permanently:origin:)`,
    /// which queues, checks and records.
    @discardableResult
    func remove(directory node: FSNode, permanently: Bool) async -> Bool {
        await removeAlone(.dir(ObjectIdentifier(node))) { controller, aftermath in
            await controller.removeDirectory(node, permanently: permanently, aftermath: &aftermath)
        }
    }

    /// Same safety guards as `remove(directory:)`.
    @discardableResult
    func remove(file: FileItem, parent: FSNode, permanently: Bool) async -> Bool {
        await removeAlone(.file(ObjectIdentifier(parent), file.name)) { controller, aftermath in
            await controller.removeFile(file, parent: parent, permanently: permanently, aftermath: &aftermath)
        }
    }

    private func removeAlone(
        _ row: RowID,
        _ body: @MainActor (ScanController, inout RemovalAftermath) async -> RemovalOutcome
    ) async -> Bool {
        guard deletingRows.isEmpty else { return false }
        await acquireStructuralOp()
        defer { releaseStructuralOp() }
        deletingRows.insert(row)
        defer { deletingRows.remove(row) }
        let epoch = treeEpoch
        var aftermath = RemovalAftermath()
        let outcome = await body(self, &aftermath)
        if epoch == treeEpoch { await settle(aftermath) }
        if epoch == treeEpoch { publish() }
        return outcome == .removed
    }

    /// A folder with more files than this goes to the Trash before its content is
    /// looked at.
    private static let filesReadBeforeTrash: Int64 = 20_000

    /// `remove(directory:)`, for a caller that holds the structural operation.
    private func removeDirectory(_ node: FSNode, permanently: Bool, aftermath: inout RemovalAftermath,
                                 willTouchDisk: () -> Void = {}) async -> RemovalOutcome {
        guard canModifyTree, let parent = node.parent, !isScanRoot(node), let path = path(for: node) else {
            return .refused("“\(node.name)” is not a folder this scan can delete.")
        }
        // Hold the ancestors strongly and re-check the epoch after every
        // suspension: a Rescan/Home while we're off-actor must neither free the
        // chain we walk on resume nor let us mutate the tree that replaced ours.
        let epoch = treeEpoch
        let ancestors = Self.retainedAncestors(of: node)
        defer { release(ancestors, of: epoch) }

        // A6: what is in there by type, to take it out of the File-types table.
        // The scan doesn't keep that by folder: unless re-reads have learnt it, it
        // is read from the disk — before, while it exists. A move to the Trash is
        // only a rename: a big folder goes first, and is read where it went.
        let exact = countingMode == .exact
        let booked = node.subtreeTotals
        var content = exact ? nil : storedExtTable(ofSubtree: node, at: path).map { (table: $0, sawHardlinks: false) }
        let readLater = !permanently && booked.count > Self.filesReadBeforeTrash
        let mustRead = content == nil && !readLater
        let (read, census) = await OwnThread.run("tree") {
            (mustRead ? DirectoryScanner.subtreeExtensions(path: path, hardlinkAware: exact) : nil, Self.census(of: node))
        }
        guard epoch == treeEpoch else { return .refused(Self.interrupted(node.name)) }
        content = content ?? read

        willTouchDisk()
        let result = await diskRemove(path: path, permanently: permanently, items: booked.count + census.folders)
        if let reason = result.failure {
            guard epoch == treeEpoch else { return .failed(reason) }
            // A permanent deletion stops at the first item it can't delete, with
            // part of the folder already gone: only the disk knows which.
            if result.isGone { _ = await restatContents(of: [parent]) }
            else if permanently { _ = await rescanSubtree(node) }
            return .failed(reason)
        }
        // Disk removal happened, but the tree it belonged to is gone — the
        // replacement scan observes the deletion by itself.
        guard epoch == treeEpoch else { return .removed }
        detachFolders([node], from: parent, at: Self.parentPath(of: path), census: census)
        purgeCaches()
        if let content { takeOut(content, booked: booked) }
        else { aftermath.folders.append((path: result.trashed, booked: booked)) }
        return .removed
    }

    /// The File-types side of a folder that was deleted.
    private func takeOut(_ content: (table: [ExtKey: ExtStat], sawHardlinks: Bool), booked: SizeDelta) {
        // The other names of these files may be elsewhere in the scan, and the
        // blocks still in use through them.
        if content.sawHardlinks { exactDrifted = true }
        // What was in there is not what the scan had counted: the table is off by
        // the difference.
        var found = ExtStat()
        for stat in content.table.values { found.merge(stat) }
        if found != ExtStat(logical: booked.logical, physical: booked.physical, count: booked.count) {
            typesDrifted = true
        }
        guard !content.table.isEmpty else { return }
        scanner?.subtractExtensions(content.table)
        treeChanges.types = true
    }

    /// Put the tree right after deletions, the structural operation being held.
    private func settle(_ aftermath: RemovalAftermath) async {
        let epoch = treeEpoch
        for (path, files) in aftermath.files {
            // The listed size is not what comes off the totals: the file may have
            // changed since the scan counted it. The folder is read again, and the
            // difference with what it is booked at applied.
            guard let folder = node(atTreePath: path) else { continue }
            _ = await restatContents(of: [folder], removed: files)
            guard epoch == treeEpoch else { return }
            let gone = files.map { RowID.file(ObjectIdentifier(folder), $0.name) }
            if let selectedRowID, gone.contains(selectedRowID) { self.selectedRowID = nil }
            if !selectedRowIDs.isDisjoint(with: gone) { selectedRowIDs.subtract(gone) }
        }
        guard !aftermath.folders.isEmpty else { return }
        publish() // the rows are gone; what follows is bookkeeping
        let exact = countingMode == .exact
        for folder in aftermath.folders {
            let content = await OwnThread.run("tree") {
                folder.path.map { DirectoryScanner.subtreeExtensions(path: $0, hardlinkAware: exact) }
            }
            guard epoch == treeEpoch else { return }
            // Without Full Disk Access the Trash can't be read: the table then says
            // that it is off, as after any change it couldn't follow.
            takeOut(content ?? (table: [:], sawHardlinks: false), booked: folder.booked)
            if exact, (scanner as? DirectoryScanner)?.sawHardlinks == true { exactDrifted = true }
        }
    }

    /// Take folders that are gone from disk out of the tree, all from the same one.
    /// The caller has `purgeCaches` to call once it is done with all of them.
    private func detachFolders(_ gone: [FSNode], from survivor: FSNode, at path: String, census: Census) {
        guard !gone.isEmpty else { return }
        let booked = gone.reduce(SizeDelta()) { $0 + $1.subtreeTotals }
        survivor.propagate(-booked)
        noteAppliedPhysical(-booked.physical)

        // Lift any navigation state that points into what we're about to free onto
        // the surviving parent, and drop expanded/reveal references to it. Must run
        // *before* detaching, while the parent chain is intact — this is what
        // prevents the use-after-free through dangling `parent` pointers.
        let doomed = Set(gone.map { ObjectIdentifier($0) })
        func leaves(_ node: FSNode) -> Bool {
            var current: FSNode? = node
            while let n = current, n !== survivor {
                if doomed.contains(ObjectIdentifier(n)) { return true }
                current = n.parent
            }
            return false
        }
        let kept = selectedRows { !leaves($0) }
        if let z = zoomRoot, leaves(z) { zoomRoot = survivor }
        if let s = selection, leaves(s) {
            selection = survivor
            // Deleted by hand: `remove` moves on to a neighbour.
            selectedRowID = removal == nil ? .dir(ObjectIdentifier(survivor)) : nil
        }
        selectedRowIDs = kept.union([selectedRowID].compactMap { $0 })
        if let r = revealTarget, leaves(r) { revealTarget = nil }
        if expanded.contains(where: leaves) { expanded = expanded.filter { !leaves($0) } }

        // Keep the "folders" stat honest (A7): drop the whole deleted subtree —
        // and what couldn't be read in there is no longer missing from the total.
        dirCount = max(0, dirCount - census.folders)
        errorCount = max(0, errorCount - census.unreadable)
        let prefix = path == "/" ? "/" : path + "/"
        goneFolders.formUnion(gone.map { (prefix + $0.name)[...] })

        survivor.removeChildren(doomed)
        survivor.settleNewestMTime()
        letGo(gone)
        subfoldersChanged(of: survivor)
        treeChanges.any = true
    }

    /// The selected rows whose folder `stays`, as far as the outline has been drawn.
    private func selectedRows(where stays: (FSNode) -> Bool) -> Set<RowID> {
        guard selectedRowIDs.count > 1, let rows = rowsCache?.rows else { return [] }
        var kept: Set<RowID> = []
        for row in rows where selectedRowIDs.contains(row.id) {
            switch row.kind {
            case .directory(let node), .file(_, let node): if stays(node) { kept.insert(row.id) }
            case .note: break
            }
        }
        return kept
    }

    /// Folders that left the tree. Whoever still holds one of their nodes finds it
    /// cut off right away; marking each of them, and freeing them, takes a while
    /// for a big folder and happens elsewhere.
    private func letGo(_ nodes: [FSNode]) {
        for node in nodes { node.detach() }
        Task.detached(priority: .utility) {
            for node in nodes { node.detachSubtree() }
            // A climb that began on the main actor before that must end first.
            await MainActor.run {}
            withExtendedLifetime(nodes) {}
        }
    }

    /// End of a structural operation that held `nodes`. If the tree was replaced
    /// meanwhile they may be all that keeps it: not to be freed on this thread.
    private func release(_ nodes: [FSNode], of epoch: UInt64) {
        guard epoch != treeEpoch else { return }
        Task.detached(priority: .utility) {
            await MainActor.run {}
            withExtendedLifetime(nodes) {}
        }
    }

    struct Census: Equatable, Sendable {
        var folders: Int64 = 0
        var unreadable: Int64 = 0
        static func += (a: inout Census, b: Census) { a.folders += b.folders; a.unreadable += b.unreadable }
    }

    /// How many folders a subtree holds, itself included, and how many of them
    /// could not be opened.
    nonisolated private static func census(of node: FSNode) -> Census {
        var total = Census()
        var stack = [node]
        while let node = stack.popLast() {
            if node.isDirectory { total.folders += 1 }
            if node.isUnreadable { total.unreadable += 1 }
            stack.append(contentsOf: node.children)
        }
        return total
    }

    /// Whether `node` lies strictly below `ancestor` in the tree.
    private static func isDescendant(_ node: FSNode, of ancestor: FSNode) -> Bool {
        var cur = node.parent
        while let n = cur {
            if n === ancestor { return true }
            cur = n.parent
        }
        return false
    }

    /// `remove(file:parent:)`, for a caller that holds the structural operation.
    private func removeFile(_ file: FileItem, parent: FSNode, permanently: Bool, aftermath: inout RemovalAftermath,
                            willTouchDisk: () -> Void = {}) async -> RemovalOutcome {
        guard canModifyTree, let folder = self.path(for: parent), let path = path(forFile: file, parent: parent) else {
            return .refused("“\(file.name)” is not a file this scan can delete.")
        }
        let epoch = treeEpoch
        let ancestors = [parent] + Self.retainedAncestors(of: parent)
        defer { release(ancestors, of: epoch) }

        // The blocks of a file with several names stay in use through the others.
        var shared = false
        if countingMode == .exact {
            shared = await OwnThread.run("tree") { (Self.kindOnDisk(path)?.links ?? 1) > 1 }
            guard epoch == treeEpoch else { return .refused(Self.interrupted(file.name)) }
        }
        willTouchDisk()
        if let reason = await diskRemove(path: path, permanently: permanently, items: 1).failure { return .failed(reason) }
        guard epoch == treeEpoch else { return .removed } // deleted on disk; tree is gone
        if shared { exactDrifted = true }
        aftermath.files[folder, default: []].append(file)
        return .removed
    }

    /// What is mounted on this Mac. Injectable: a test cannot mount a disk.
    @ObservationIgnored var mountPoints: @Sendable () -> [String]? = { CleanupEngine.mountPoints() }

    /// The blocking filesystem call, kept off the main actor.
    private func diskRemove(path: String, permanently: Bool, items: Int64) async
        -> (failure: String?, isGone: Bool, trashed: String?) {
        let watch = RemovalWatch()
        if permanently, removal != nil {
            removalWatch = watch
            if removal?.isStopping == true { watch.stop() }
        }
        defer { removalWatch = nil }
        let mountPoints = self.mountPoints
        let remove = { @Sendable () -> (failure: String?, isGone: Bool, trashed: String?) in
            // What is mounted inside was never counted, and is not this folder's to take.
            if let obstacle = CleanupEngine.mountObstacle(path, mountPoints()) {
                return ("“\((path as NSString).lastPathComponent)” was left in place: \(obstacle).", false, nil)
            }
            var failure: String?
            var trashed: NSURL?
            do {
                if permanently {
                    // One of its own: the delegate is what counts, and stops.
                    let manager = FileManager()
                    manager.delegate = watch
                    try manager.removeItem(atPath: path)
                } else {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &trashed)
                }
            } catch { failure = error.localizedDescription }
            let isGone = Self.kindOnDisk(path) == nil
            // An item the delegate held back may not count as an error.
            if watch.isStopped, !isGone {
                failure = "“\((path as NSString).lastPathComponent)” was "
                    + (watch.count > 0 ? "only deleted in part" : "not deleted") + ": you stopped it."
            }
            return (failure, isGone, trashed?.path)
        }
        guard permanently, removal != nil, items > 1 else { return await OwnThread.run("removal", remove) }
        removal?.done = 0
        removal?.total = items
        let ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled { self?.removal?.done = min(items, watch.count) }
            }
        }
        defer {
            ticker.cancel()
            removal?.total = 0
        }
        return await OwnThread.run("removal", remove)
    }

    /// Re-scan a directory's subtree from disk and reconcile it into the live tree:
    /// ancestor aggregates, the global File-types table, the folder count and the
    /// node identities are all brought back in sync with what's actually on disk.
    /// This is the shared "re-scan de sous-arbre" brick (SPEC-02) reused by the
    /// FSEvents live refresh (SPEC-04). Only meaningful for host scans, and only
    /// while no full scan is running (its atomics would collide). Waits for its
    /// turn; false when, by then, the node is no longer in the tree.
    @discardableResult
    func invalidate(subtree node: FSNode) async -> Bool {
        await acquireStructuralOp()
        defer { releaseStructuralOp() }
        let done = await rescanSubtree(node)
        publish()
        return done
    }

    /// `invalidate(subtree:)`, for a caller that holds the structural operation.
    private func rescanSubtree(_ node: FSNode) async -> Bool {
        guard canModifyTree, node.isDirectory, let path = path(for: node) else { return false }
        // Same epoch/ancestor discipline as `remove(directory:)`. The strong
        // ancestors additionally keep the sub-scan's upward propagation safe on
        // its worker threads if a Rescan replaces the tree mid-flight.
        let epoch = treeEpoch
        let ancestors = [node] + Self.retainedAncestors(of: node)
        defer { release(ancestors, of: epoch) }

        // Read aside: the tree keeps its nodes and its figures until all of the new
        // ones are there. A folder emptied to be filled again would shrink to
        // nothing on the map, and take the size of everything above it along.
        let exact = countingMode == .exact
        let sub = await Task.detached(priority: .userInitiated) {
            DirectoryScanner(rereading: node, at: path,
                             skipPaths: DirectoryScanner.recommendedSkipPaths(seedPaths: [path]), exact: exact)
        }.value
        guard epoch == treeEpoch else { return false }
        activeSubScan = sub
        activeReread = sub
        sub.start()
        let (before, after) = await OwnThread.run("tree") {
            sub.waitUntilFinished()
            return (Self.census(of: node), Self.census(of: sub.root))
        }
        activeSubScan = nil
        activeReread = nil
        // Torn down mid-re-scan (Rescan/Home), or stopped by the user.
        guard epoch == treeEpoch, !sub.isCancelled else {
            Task.detached(priority: .utility) { withExtendedLifetime(sub) {} }
            return false
        }

        // From here on without a pause: nobody sees the tree in between.
        //
        // OLD subtree: aggregates, and per-extension bytes where they are known.
        // They can't be read back from the disk, which has already changed.
        let booked = node.subtreeTotals
        let oldExt = node === root
            ? (scanner as? DirectoryScanner)?.snapshotRawExtensions()
            : storedExtTable(ofSubtree: node, at: path)

        // Navigation state that points *into* the subtree, by path: its nodes are
        // about to be replaced by fresh objects.
        func pathInside(_ inner: FSNode?) -> String? {
            inner.flatMap { Self.isDescendant($0, of: node) ? self.path(for: $0) : nil }
        }
        let selected = pathInside(selection)
        let zoomed = pathInside(zoomRoot)
        let toReveal = pathInside(revealTarget)
        let lastRevealed = pathInside(revealed)
        let expandedInside = expanded.compactMap { pathInside($0) }
        let selectedOutside = selectedRows { $0 !== node && !Self.isDescendant($0, of: node) }
        let selectedInside = selectedRowIDs.count > 1 ? (rowsCache?.rows ?? []).compactMap { row -> (String, String?)? in
            guard selectedRowIDs.contains(row.id) else { return nil }
            switch row.kind {
            case .directory(let folder): return folder === node ? (path, nil) : pathInside(folder).map { ($0, nil) }
            case .file(let file, let parent):
                return (parent === node ? path : pathInside(parent)).map { ($0, file.name) }
            case .note: return nil
            }
        } : []
        expanded = expanded.filter { !Self.isDescendant($0, of: node) }

        letGo(node.adopt(sub.root))

        // Re-bind it to the rebuilt nodes, or to what is left above them.
        if let zoomed { zoomRoot = survivor(of: zoomed, in: node) }
        if let selected {
            let folder = survivor(of: selected, in: node)
            selection = folder
            if case .file(_, let name) = selectedRowID, self.path(for: folder) == selected {
                selectedRowID = .file(ObjectIdentifier(folder), name)
            } else {
                selectedRowID = .dir(ObjectIdentifier(folder))
            }
        }
        if let toReveal { revealTarget = self.node(atTreePath: toReveal) }
        if let lastRevealed { revealed = self.node(atTreePath: lastRevealed) }
        expanded.formUnion(expandedInside.compactMap { self.node(atTreePath: $0) })
        selectedRowIDs = selectedOutside.union([selectedRowID].compactMap { $0 })
            .union(selectedInside.compactMap { folder, file in
                self.node(atTreePath: folder).map { n in
                    file.map { .file(ObjectIdentifier(n), $0) } ?? .dir(ObjectIdentifier(n))
                }
            })

        // Reconcile the global File-types table. Exact when every folder of the
        // old subtree had its table stored (or when the subtree is the whole
        // scan). Otherwise the old sub-contribution is unknown (not stored per
        // node: the low-RAM design): new extensions show up, but nothing can be
        // taken out, and the panel is marked as off until the next full Rescan.
        // Sizes, counts and folder count are always exact.
        let fresh = node.subtreeTotals
        if let ds = scanner as? DirectoryScanner {
            if let oldExt {
                ds.subtractExtensions(oldExt)
                ds.mergeExtensions(sub.snapshotRawExtensions())
            } else {
                ds.raiseExtensions(toAtLeast: sub.snapshotRawExtensions())
                if fresh != booked { typesDrifted = true }
            }
        }
        // Files with several names are deduplicated within one pass only: one
        // whose other name is outside this subtree was just counted again.
        if sub.sawHardlinks { exactDrifted = true }
        if node === root { typesDrifted = false; exactDrifted = false } // all of it re-read
        // The subtree's booking was re-derived: per-directory snapshots under
        // it no longer describe the table's "old" — drop them. And the tree now
        // reflects this subtree's new physical total (drift guard honesty).
        goneFolders.insert(path[...])
        noteAppliedPhysical(fresh.physical - booked.physical)

        // Folder count delta (A7 stays honest across the swap), and the folders
        // that can('t) be read any more.
        dirCount += after.folders - before.folders
        errorCount = max(0, errorCount + after.unreadable - before.unreadable)

        fileCache[ObjectIdentifier(node)] = nil
        subfoldersChanged(of: node)
        purgeCaches()
        treeChanges = TreeChanges(any: true, structure: true, types: true)
        return true
    }

    /// The folder at `path`, or the nearest one above it that is still there —
    /// `node` at the furthest, `path` being below it.
    private func survivor(of path: String, in node: FSNode) -> FSNode {
        var resolver = resolver
        return resolver.lookUp(path)?.node ?? node
    }

    // MARK: Live disk watching (SPEC-04)

    /// Live watching pinned off. The incremental-refresh tests forge FSEvents
    /// batches straight into `handleDiskChanges` to assert *exactly* which
    /// reconcile decision a batch produces; a real stream on the same fixture
    /// echoes their own writes back one `FSWatcher` latency later and adds
    /// re-stats nobody asked for. A flag rather than a bare `stopWatching()`
    /// because a rescan re-arms the stream.
    @ObservationIgnored private(set) var liveWatchingSuspended = false

    /// Detach from the disk for good — tests that drive `handleDiskChanges`
    /// themselves need the forged batches to be the only input.
    func suspendLiveWatching() {
        liveWatchingSuspended = true
        stopWatching()
    }

    private func startWatching() {
        stopWatching()
        guard !liveWatchingSuspended, isHostScan, !watchPaths.isEmpty else { return }
        let epoch = treeEpoch
        let resolver = resolver
        let handler: ([FSChange]) -> Void = { [weak self] changes in
            // On the watcher's own queue: a batch can name thousands of paths.
            let batch = Self.resolve(changes, with: resolver)
            Task { @MainActor in
                // A batch already on its way when the tree was replaced is about
                // the previous one.
                guard let self, self.treeEpoch == epoch else { return }
                self.absorb(batch)
            }
        }
        let w: FSWatcher
        if let start = scanStartEventID {
            w = FSWatcher(paths: watchPaths, since: start, handler: handler)
            scanReplay = .delivering
        } else {
            w = FSWatcher(paths: watchPaths, handler: handler)
        }
        w.start()
        watcher = w
    }

    private func stopWatching() {
        watcher?.stop()
        watcher = nil
        dirtyPaths.removeAll()
        dirtyNeeds.removeAll()
        partialReads.removeAll()
        scanReplay = .none
        watchRootChanged = false
        pendingConsentPaths.removeAll()
        pendingConsentFiles = 0
        lastAutoSubtreeScan.removeAll()
        extSnapshots.removeAll()
        extSnapshotOrder.removeAll()
        typesDrifted = false
        exactDrifted = false
        diskChanged = false
        changedBytes = 0
        driftBytes = 0
        driftLatched = false
        driftOverBudgetSince = nil
        appliedPhysicalDelta = 0
        baselineFreeBytes = nil
        baselineGeneration += 1
        shownDirtyPaths = []
    }

    /// Free bytes on the scanned volume, best-effort. Uses raw `statfs(2)`
    /// (`f_bavail`, what `df` reports) rather than `volumeAvailableCapacityKey`,
    /// which folds in macOS "purgeable" space and so doesn't track a write of a
    /// few hundred MB. `nil` when the root path can't be read.
    /// Off the main actor: a network volume that no longer answers keeps the call.
    nonisolated private static func volumeFreeBytes(at path: String) -> Int64? {
        guard !path.isEmpty else { return nil }
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return Int64(s.f_bavail) * Int64(s.f_bsize)
    }

    /// FSEvents batch → mark the nearest existing node on each changed path dirty
    /// (remembering how precise the event was — SPEC-11), then decide whether the
    /// change is big enough to raise the banner. Internal so tests can forge
    /// events (flags included) without waiting on real FSEvents latency.
    ///
    /// The first batches after a scan replay what changed while it ran. On a busy
    /// disk they can name thousands of folders; they are nothing special for the
    /// reconciler, whose per-cycle cap, clustering and consent bound apply.
    func handleDiskChanges(_ changes: [FSChange]) { absorb(Self.resolve(changes, with: resolver)) }

    /// A batch of changes, in terms of the folders of the tree.
    private struct ResolvedChanges {
        var needs: [String: DirtyNeed] = [:]
        /// The keys of `needs`: a batch can be all there is, and is then taken whole.
        var paths: Set<String> = []
        var rootChanged = false
        var historyDone = false
    }

    nonisolated private static func resolve(
        _ changes: [FSChange], with resolver: TreeQuery.Resolver
    ) -> ResolvedChanges {
        var resolver = resolver
        var batch = ResolvedChanges()
        for change in changes {
            if change.historyDone { batch.historyDone = true; continue }
            if change.rootChanged { batch.rootChanged = true; continue }
            guard let hit = resolver.resolve(change.path) else { continue }
            // Lost detail about a folder the tree doesn't have: listing the one it
            // is in tells whether it appeared, and only then is it scanned — not
            // everything around it.
            if change.mustScanSubDirs, hit.exact { batch.needs[hit.path] = .subtree }
            else if batch.needs[hit.path] == nil { batch.needs[hit.path] = .restat }
        }
        batch.paths = Set(batch.needs.keys)
        return batch
    }

    private func absorb(_ batch: ResolvedChanges) {
        guard isHostScan, phase == .finished else { return }
        if batch.historyDone, scanReplay == .delivering { scanReplay = .applying }
        if batch.rootChanged { watchRootChanged = true }
        if dirtyNeeds.isEmpty { dirtyNeeds = batch.needs }
        else { for (path, need) in batch.needs { markDirty(path, need) } }
        if dirtyPaths.isEmpty { dirtyPaths = batch.paths } else { dirtyPaths.formUnion(batch.paths) }
        if !partialReads.isEmpty { partialReads = partialReads.filter { !batch.paths.contains($0.key) } }
        // Mid-refresh: keep collecting dirty paths, but reconcile only after —
        // the free-space baseline is stale until the refresh re-bases it.
        guard !isRefreshing else { return }
        endScanReplayIfApplied()
        updateBannerState()
        // Live by default (SPEC-11): apply what just changed, silently.
        guard dirtyNeeds.isEmpty else { return scheduleReconcile() }
        Task { @MainActor in
            await refreshDriftBytes()
            updateBannerState()
        }
    }

    /// `.subtree` is sticky: a later precise event must not downgrade it.
    private func markDirty(_ path: String, _ need: DirtyNeed) {
        if need == .subtree || dirtyNeeds[path] == nil { dirtyNeeds[path] = need }
        dirtyPaths.insert(path)
    }

    /// The changes made during the scan are all in the tree: it now stands for
    /// one moment, and both "changed since the scan" and the drift guard count
    /// from there.
    private func endScanReplayIfApplied() {
        guard scanReplay == .applying, dirtyNeeds.isEmpty else { return }
        scanReplay = .none
        rebaselineDrift()
    }

    /// Coherence guard: used-space movement statfs reports minus what the tree
    /// already absorbed. What's left is change the watcher didn't see.
    private func refreshDriftBytes() async {
        guard scanReplay == .none, baselineFreeBytes != nil else { return }
        let (path, generation) = (rootPath, baselineGeneration)
        let free = await OwnThread.run("tree", within: 10) { Self.volumeFreeBytes(at: path) } ?? nil
        guard generation == baselineGeneration, scanReplay == .none, let base = baselineFreeBytes, let free else { return }
        driftBytes = (base - free) - appliedPhysicalDelta
    }

    /// Post-M3 the banner is a *last resort*: it appears only when the watched
    /// root is gone, an auto catch-up is big enough to need consent, or the
    /// drift guard trips (used space moved beyond the budget with nothing
    /// pending to explain it). Ordinary changes reconcile silently — the map
    /// just breathes.
    private func updateBannerState() {
        updateDriftLatch()
        let show = watchRootChanged || !pendingConsentPaths.isEmpty || driftLatched
        if show != diskChanged { diskChanged = show }
    }

    /// The drift condition is sampled twice per cycle — on every FSEvents batch
    /// (dirty set non-empty → "explained", banner off) and again when the
    /// reconciler drains it (dirty set empty → "unexplained", banner on). On a
    /// busy volume those two states alternate at FSEvents' cadence, which made
    /// the banner blink on and off continuously after a large delete (statfs
    /// hasn't handed the blocks back yet, so a real drift sits above the budget
    /// the whole time). So the drift reason is *latched* instead of sampled:
    ///
    /// - it lights only after the drift has held over the budget for
    ///   `driftSettleDelay` **and** nothing dirty is left to explain it — which
    ///   also gives APFS time to return the freed blocks, killing the delete
    ///   false-positive outright;
    /// - once lit it stays lit through incoming churn, and only drops when the
    ///   drift really collapses (hysteresis at a quarter of the budget) or a
    ///   refresh re-baselines the accounting.
    private func updateDriftLatch() {
        let before = driftOverBudgetSince
        (driftLatched, driftOverBudgetSince) = Self.driftLatch(
            latched: driftLatched,
            drift: driftBytes,
            budget: diskChangeBudget,
            dirtyPending: !dirtyNeeds.isEmpty,
            overBudgetSince: before,
            settleDelay: driftSettleDelay,
            now: Date()
        )
        // The clock just started: nothing else will re-measure the drift on a
        // quiet disk, so arm the one-shot that closes the window.
        if before == nil, driftOverBudgetSince != nil { scheduleDriftSettleCheck() }
    }

    /// Pure latch policy (see `updateDriftLatch`) — arm after `settleDelay` over
    /// the budget with nothing pending, disarm only under a quarter of it.
    static func driftLatch(
        latched: Bool,
        drift: Int64,
        budget: Int64,
        dirtyPending: Bool,
        overBudgetSince: Date?,
        settleDelay: TimeInterval,
        now: Date
    ) -> (latched: Bool, overBudgetSince: Date?) {
        guard abs(drift) >= budget else {
            return (latched && abs(drift) >= budget / 4, nil)
        }
        guard !latched else { return (true, overBudgetSince) }
        let since = overBudgetSince ?? now
        let settled = !dirtyPending && now.timeIntervalSince(since) >= settleDelay
        return (settled, since)
    }

    /// Re-measure the drift once the settle window has passed. Without it a
    /// drift that appears between two FSEvents batches would wait for the next
    /// batch to be re-evaluated — and on a quiet disk that batch never comes.
    private func scheduleDriftSettleCheck() {
        guard !driftSettleScheduled else { return }
        driftSettleScheduled = true
        let delay = driftSettleDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            self.driftSettleScheduled = false
            guard self.isHostScan, self.phase == .finished, !self.isRefreshing else { return }
            await self.refreshDriftBytes()
            self.updateBannerState()
        }
    }

    // MARK: Live reconciliation (SPEC-11 M3 — the default)

    /// What one reconcile cycle decided to do with the dirty set. Pure output of
    /// `planReconciliation` so the clustering/consent/cooldown policy is testable
    /// without a filesystem.
    struct ReconcilePlan: Equatable {
        /// Precise single-directory re-stats (milliseconds each).
        var restats: [String] = []
        /// Auto subtree re-scans: `MustScanSubDirs` targets and dense clusters.
        var subtrees: [String] = []
        /// Too big to run silently — stay dirty, light the banner, wait for the
        /// user's Refresh (SPEC-11 §3.4).
        var consent: [String] = []
        /// Cooldown or cap spill — stay dirty, retried on a later cycle.
        var deferred: [String] = []
        /// Some of `deferred` only waits for this cycle to end.
        var spilled = false
    }

    /// Decide how to reconcile the dirty set. Bursts coalesce by *common-prefix
    /// clustering*, never to the global common ancestor: a run of ≥
    /// `clusterMinRun` dirty directories under one ancestor becomes a single
    /// parallel subtree pass **iff** that ancestor is small enough to re-scan
    /// silently (`subtreeAutoMaxFiles`); scattered paths stay individual
    /// re-stats, capped per cycle. `fileCount` resolves a path to its subtree
    /// file count (`nil` = not in the tree, e.g. above the seed).
    ///
    /// Runs off the main actor, and stays linear in the number of dirty paths: a
    /// checkout or an uninstall dirties tens of thousands at once.
    nonisolated static func planReconciliation(
        needs: [String: DirtyNeed],
        fileCount: (String) -> Int64?,
        underCooldown: (String) -> Bool,
        clusterMinRun: Int,
        subtreeAutoMaxFiles: Int64,
        consentMaxFiles: Int64,
        restatCap: Int
    ) -> ReconcilePlan {
        // Subsumption: a `.subtree` ancestor covers everything below it. Shortest
        // first, so that it is met before what it covers.
        var subtreeTargets: [String] = []
        var covering: Set<Substring> = []
        var precise: [String] = []
        for p in needs.keys.sorted(by: { ($0.utf8.count, $0) < ($1.utf8.count, $1) }) {
            guard !TreeQuery.covers(covering, p) else { continue }
            if needs[p] == .subtree { subtreeTargets.append(p); covering.insert(p[...]) } else { precise.append(p) }
        }

        // Cluster dense runs of precise paths. Every proper ancestor prefix of a
        // dirty path is an existing node's path (dirty paths are node paths), so
        // counting per-prefix is exact. Deepest qualifying ancestors win —
        // tight clusters (node_modules) beat broad ones (the repo).
        if precise.count >= clusterMinRun {
            var counts: [Substring: Int] = [:]
            for p in precise {
                TreeQuery.forEachAncestor(of: p) { counts[$0, default: 0] += 1; return true }
            }
            let candidates = counts.filter { $0.value >= clusterMinRun && $0.key != "/" }.keys
                .sorted { ($1.utf8.count, $0) < ($0.utf8.count, $1) }
            var chosen: Set<Substring> = []
            var aboveChosen: Set<Substring> = []
            for cand in candidates where !aboveChosen.contains(cand) {
                let path = String(cand)
                guard !TreeQuery.covers(chosen, path), !TreeQuery.covers(covering, path),
                      let fc = fileCount(path), fc <= subtreeAutoMaxFiles
                else { continue }
                chosen.insert(cand)
                TreeQuery.forEachAncestor(of: path) { aboveChosen.insert($0).inserted }
                subtreeTargets.append(path)
            }
            if !chosen.isEmpty {
                precise.removeAll { TreeQuery.covers(chosen, $0) }
                // One that asked for a pass of its own is in the group's now.
                subtreeTargets.removeAll { path in
                    var isInside = false
                    TreeQuery.forEachAncestor(of: path) { isInside = chosen.contains($0); return !isInside }
                    return isInside
                }
            }
        }

        var plan = ReconcilePlan()
        for t in subtreeTargets {
            let fc = fileCount(t)
            if let fc, fc > consentMaxFiles { plan.consent.append(t) }
            else if underCooldown(t) { plan.deferred.append(t) }
            else { plan.subtrees.append(t) }
        }
        plan.restats = Array(precise.prefix(restatCap))
        plan.deferred += precise.dropFirst(restatCap)
        plan.spilled = precise.count > restatCap
        return plan
    }

    /// Kick (or re-kick) the reconciler. Coalesces re-entrant pokes: one runner
    /// at a time; a poke while running queues exactly one follow-up cycle.
    private func scheduleReconcile() {
        guard !dirtyNeeds.isEmpty else { return }
        guard !reconcileRunning else { reconcileAgain = true; return }
        reconcileRunning = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.reconcileRunning = false }
            repeat {
                self.reconcileAgain = false
                await self.reconcileNow()
            } while self.reconcileAgain
            self.scheduleDeferredRetry()
        }
    }

    /// Deferred paths (cooldown, cap spill, a refused op) stay dirty with no
    /// event to re-poke us — retry on a one-shot timer instead of spinning.
    private func scheduleDeferredRetry() {
        guard !dirtyNeeds.isEmpty, !reconcileRetryScheduled else { return }
        reconcileRetryScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            self.reconcileRetryScheduled = false
            self.scheduleReconcile()
        }
    }

    /// One reconcile cycle: plan against the current dirty set, execute, keep
    /// the leftovers dirty. Runs silently — no banner, no spinner; the treemap
    /// morphs on each applied delta (SPEC-10 absorbs the bumps).
    private func reconcileNow() async {
        guard isHostScan, phase == .finished, !isRefreshing, !dirtyNeeds.isEmpty else { return }
        let epoch = treeEpoch
        let now = Date()
        let (needs, resolver, recent) = (dirtyNeeds, resolver, lastAutoSubtreeScan)
        let (cooldown, minRun, cap) = (autoSubtreeCooldown, clusterMinRun, restatCapPerCycle)
        let (autoMax, consentMax) = (subtreeAutoMaxFiles, consentMaxFiles)
        let (plan, nodes) = await Task.detached(priority: .userInitiated) {
            var resolver = resolver
            let plan = Self.planReconciliation(
                needs: needs,
                fileCount: { path in
                    guard let hit = resolver.lookUp(path), hit.exact else { return nil }
                    return hit.node.fileCount.load(ordering: .relaxed)
                },
                underCooldown: { recent[$0].map { now.timeIntervalSince($0) < cooldown } ?? false },
                clusterMinRun: minRun, subtreeAutoMaxFiles: autoMax, consentMaxFiles: consentMax, restatCap: cap)
            return (plan, Self.nodes(at: plan.restats, &resolver))
        }.value
        guard epoch == treeEpoch, !isRefreshing else { return }

        // Consent + deferred paths stay dirty (and get their dot).
        await reconcile(restats: plan.restats, nodes: nodes, subtrees: plan.subtrees, silently: true)
        guard epoch == treeEpoch, !isRefreshing else { return }
        publish(ifDue: plan.spilled)
        if plan.spilled { reconcileAgain = true }

        endScanReplayIfApplied()
        // Re-measure the drift with everything just applied accounted for.
        if !plan.restats.isEmpty || !plan.subtrees.isEmpty {
            await refreshDriftBytes()
            guard epoch == treeEpoch else { return }
        }

        // Less what the re-stats above found gone.
        let consent = plan.consent.compactMap { p in node(atTreePath: p).map { (path: p, node: $0) } }
        pendingConsentPaths = Set(consent.map(\.path))
        pendingConsentFiles = consent.reduce(0) { $0 + $1.node.fileCount.load(ordering: .relaxed) }
        showDirtyPaths()
        updateBannerState()
    }

    /// Run the passes a plan came to. Each path leaves the dirty set right before
    /// it is read (an event that comes in from then on is news) and re-enters it
    /// if that failed. The tree is given back between two steps, so a deletion
    /// waits for one of them at most. `nodes` is where the paths led a moment ago.
    private func reconcile(restats: [String], nodes: [String: FSNode], subtrees: [String], silently: Bool) async {
        let epoch = treeEpoch
        for start in stride(from: 0, to: restats.count, by: Self.restatBatch) {
            await acquireStructuralOp()
            defer { releaseStructuralOp() }
            guard epoch == treeEpoch, isRefreshing != silently, !stopRefreshRequested else { return }
            let batch = restats[start..<min(start + Self.restatBatch, restats.count)]
            for path in batch { consume(path, .restat) }
            let folders = batch.map { path in
                nodes[path].flatMap { self.path(for: $0) == path ? $0 : nil } ?? nearestNode(toPath: path)
            }
            if silently { autoRestatCount += folders.filter { $0 != nil }.count }
            let outcomes = await restatContents(of: folders)
            // The paths belong to a tree that is no longer there.
            guard epoch == treeEpoch else { return }
            for (path, outcome) in zip(batch, outcomes) { settle(path, .restat, outcome) }
            publish(ifDue: true)
        }
        for path in subtrees {
            await acquireStructuralOp()
            defer { releaseStructuralOp() }
            guard epoch == treeEpoch, isRefreshing != silently, !stopRefreshRequested else { return }
            consume(path, .subtree)
            let outcome = await rescan(path, silently: silently)
            guard epoch == treeEpoch else { return }
            settle(path, .subtree, outcome)
            publish(ifDue: true)
        }
    }

    /// The folders at `paths`. Going through one with 100,000 others in it takes
    /// longer than a frame: not for the main actor.
    nonisolated private static func nodes(at paths: [String], _ resolver: inout TreeQuery.Resolver) -> [String: FSNode] {
        var nodes: [String: FSNode] = [:]
        for path in paths {
            if let hit = resolver.lookUp(path), hit.exact { nodes[path] = hit.node }
        }
        return nodes
    }

    /// Take what a pass over `path` covers out of the dirty set. A re-stat reads
    /// one folder: whatever is pending below keeps its own pass — including what
    /// waits for the user's consent, which would otherwise be forgotten with the
    /// banner still up.
    private func consume(_ path: String, _ need: DirtyNeed) {
        switch need {
        case .restat:
            dirtyNeeds[path] = nil
            dirtyPaths.remove(path)
        case .subtree:
            dirtyNeeds = dirtyNeeds.filter { !TreeQuery.covers(path, $0.key) }
            dirtyPaths = dirtyPaths.filter { !TreeQuery.covers(path, $0) }
        }
    }

    /// Re-read the subtree at `path`, the structural operation being held. The node
    /// is looked up now: an earlier pass may have rebuilt it (fresh identity, same
    /// path).
    private func rescan(_ path: String, silently: Bool) async -> ReadOutcome {
        guard let node = node(atTreePath: path) else {
            // Deleted since it was marked. The size limits were checked against
            // *that* folder: re-scanning the ancestor it leaves behind would
            // mean the whole home for one `rm -rf`. Listing it is enough.
            if let survivor = nearestNode(toPath: path), let p = self.path(for: survivor) {
                markDirty(p, .restat)
                reconcileAgain = true
            }
            return .applied
        }
        if silently {
            lastAutoSubtreeScan[path] = Date()
            autoSubtreeScanCount += 1
        }
        return await rescanSubtree(node) ? .applied : .refused
    }

    /// Put a path back in the dirty set when its pass didn't settle it.
    private func settle(_ path: String, _ need: DirtyNeed, _ outcome: ReadOutcome) {
        switch outcome {
        case .applied:
            partialReads[path] = nil
        case .refused:
            markDirty(path, need)
        case .partial:
            partialReads[path, default: 0] += 1
            if partialReads[path, default: 0] < Self.maxPartialReads { markDirty(path, need) }
            else { dirtyPaths.insert(path) }
        }
    }

    /// Reconcile the dirty directories and clear the badge. Precise events get a
    /// per-directory re-stat (`restatDirectory`, SPEC-11 — milliseconds); paths
    /// where FSEvents lost detail get the subtree re-scan (SPEC-02 `invalidate`).
    /// A `.subtree` ancestor subsumes everything below it; `.restat` subsumes
    /// nothing (it's non-recursive), so precise descendants keep their own pass.
    /// Post-M3 this is the *consent* path: the silent reconciler parks anything
    /// above `consentMaxFiles` and lights the banner; pressing Refresh runs it.
    func refreshDirty() async {
        guard !isRefreshing else { return }
        pendingConsentPaths.removeAll()
        pendingConsentFiles = 0
        guard !dirtyPaths.isEmpty else {
            diskChanged = false
            rebaselineDrift()
            return
        }
        // Shortest-first so subsuming subtree ancestors are seen before children.
        var covering: Set<Substring> = []
        var (restats, subtrees): ([String], [String]) = ([], [])
        for p in dirtyPaths.sorted(by: { ($0.utf8.count, $0) < ($1.utf8.count, $1) }) {
            guard !TreeQuery.covers(covering, p) else { continue }
            if dirtyNeeds[p] == .subtree { covering.insert(p[...]); subtrees.append(p) } else { restats.append(p) }
        }
        diskChanged = false
        isRefreshing = true
        stopRefreshRequested = false
        defer { isRefreshing = false; stopRefreshRequested = false }
        let epoch = treeEpoch
        let nodes = await Task.detached(priority: .userInitiated) { [resolver, restats] in
            var resolver = resolver
            return Self.nodes(at: restats, &resolver)
        }.value
        await reconcile(restats: restats, nodes: nodes, subtrees: subtrees, silently: false)
        guard epoch == treeEpoch else { return } // Rescan/Home mid-refresh
        publish()
        // Stopped: what wasn't read is still dirty, and the reconciler asks again.
        if !stopRefreshRequested {
            scanDate = Date()
            // Re-baseline the budget so the banner measures drift from *this*
            // refresh; events collected mid-refresh re-evaluate from here (dirty
            // dots stay, banner off until real drift crosses the budget again).
            scanReplay = .none
            rebaselineDrift()
        }
        diskChanged = false
        showDirtyPaths()
        // Trailing events collected mid-refresh: hand them to the reconciler
        // (it runs after `isRefreshing` drops on return).
        scheduleReconcile()
    }

    /// Stop the consented refresh. What it had read stays; a folder it was in the
    /// middle of keeps its previous figures.
    func stopRefreshing() {
        guard isRefreshing else { return }
        stopRefreshRequested = true
        activeReread?.cancel()
    }
    /// The user asked, and the pass being run hasn't ended yet.
    private(set) var stopRefreshRequested = false

    // MARK: Per-directory re-stat (SPEC-11)

    /// Absolute truth of one directory's direct contents, read in a single
    /// non-recursive `getattrlistbulk` pass. Absolute — never a delta: the delta
    /// is computed against the node *at apply time* on the main actor, so two
    /// re-stats in flight on the same directory converge last-writer-wins
    /// instead of applying a stale difference.
    private struct DirSnapshot {
        var files = SizeDelta()
        var dominantExt: ExtKey = .none
        /// Newest write among the direct files, `0` when unknown.
        var newestMTime: Int64 = 0
        /// Direct child directories, after the same skip rules as the scanner
        /// (skip paths, foreign mount points) — so a structural diff against the
        /// node's children compares like with like.
        var subdirNames: Set<String> = []
        /// Against the sub-folders the tree has: the names of the new ones, and
        /// the ones that are gone, with what they held.
        var arrived: [String] = []
        var gone: [FSNode] = []
        var census = Census()
        /// Direct files, the biggest — refreshes `fileCache` for free (the outline
        /// follows without extra I/O).
        var items: [FileItem] = []
        var ext: [ExtKey: ExtStat] = [:]
        /// Exact mode only: a direct file has `linkCount > 1`. Its bytes were
        /// attributed locally (full size) — the scan's dedup can't be replayed —
        /// so the node's counts may drift until Rescan (SPEC-11 §3.3, acté).
        var sawHardlinks = false
        /// `open()` failed: the directory vanished (its parent's re-stat handles
        /// the removal) or turned unreadable — nothing to apply either way.
        var failed = false
        /// The listing stopped early or left entries out. What it shows is there;
        /// what it doesn't show proves nothing.
        var partial = false
    }

    /// A folder about to be read again, as the tree has it.
    private struct Reading { let node: FSNode; let path: String; let children: [FSNode] }

    /// Blocking single-directory read — runs on a detached task. Mirrors the
    /// scanner's child rules (`DirectoryScanner.process`): skipped paths, foreign
    /// mount points and the scan's other seeds are not counted as children, or
    /// the diff would keep "discovering" subtrees the scan deliberately excluded
    /// (Data firmlink…). Everything that takes going through a whole folder is
    /// done here: some hold 100,000 files.
    nonisolated private static func snapshotDirectory(
        _ folder: Reading, skipPaths: Set<String>, seedPaths: Set<String>,
        hardlinkAware: Bool, reader: DirectoryReader
    ) -> DirSnapshot {
        let path = folder.path
        var snap = DirSnapshot()
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { snap.failed = true; return snap }
        defer { close(fd) }
        let bufSize = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
        defer { buf.deallocate() }
        let prefix = path == "/" ? "/" : path + "/"
        let errors = reader(fd, buf, bufSize, hardlinkAware) { entry in
            let name = String(
                decoding: UnsafeRawBufferPointer(start: entry.name, count: entry.nameLength),
                as: UTF8.self)
            if entry.isDirectory {
                let childPath = prefix + name
                if skipPaths.contains(childPath) { return }
                if entry.isMountPoint || seedPaths.contains(childPath) { return }
                snap.subdirNames.insert(name)
            } else {
                snap.files.logical += entry.logicalSize
                snap.files.physical += entry.physicalSize
                snap.files.count += 1
                if entry.isSparse { snap.files.sparseExcess += entry.apparentExcess }
                else if entry.isCompressed { snap.files.compressedExcess += entry.apparentExcess }
                if entry.linkCount > 1 { snap.sawHardlinks = true }
                snap.newestMTime = max(snap.newestMTime, entry.modTime)
                snap.items.append(FileItem(name: name, logical: entry.logicalSize, physical: entry.physicalSize,
                                           compressed: entry.isCompressed, dataless: entry.isDataless))
                let key = ExtKey(name: entry.name, length: entry.nameLength)
                snap.ext[key, default: ExtStat()].add(logical: entry.logicalSize, physical: entry.physicalSize)
            }
        }
        if errors > 0 {
            snap.partial = true
            // A sub-folder missing from such a listing is only gone if asking for
            // it by name says so.
            for name in folder.children.map(\.name)
            where !snap.subdirNames.contains(name) && kindOnDisk(prefix + name) != nil {
                snap.subdirNames.insert(name)
            }
        }
        var known: Set<String> = []
        for child in folder.children {
            known.insert(child.name)
            guard !snap.subdirNames.contains(child.name) else { continue }
            snap.gone.append(child)
            snap.census += census(of: child)
        }
        snap.arrived = snap.subdirNames.subtracting(known).sorted()
        snap.items = biggest(snap.items)
        var domKey: ExtKey = .none
        var domBytes: Int64 = -1
        for (k, s) in snap.ext {
            let bytes = max(s.physical, s.logical)
            if bytes > domBytes { domBytes = bytes; domKey = k }
        }
        snap.dominantExt = domKey
        return snap
    }

    /// Reconcile one directory whose *direct* contents changed (a precise
    /// FSEvents report): non-recursive re-stat off the main thread, then exact
    /// deltas propagated up the ancestor chain — milliseconds, no subtree walk.
    /// Subdirectories that appeared are attached and mini-scanned (only the new
    /// content is read); ones that disappeared are subtracted and detached. A
    /// rename lands as one disappearance + one appearance, possibly in two
    /// different parents.
    @discardableResult
    func restatDirectory(_ node: FSNode) async -> Bool {
        await acquireStructuralOp()
        defer { releaseStructuralOp() }
        let outcome = await restatContents(of: [node])[0]
        publish()
        return outcome == .applied
    }

    private enum ReadOutcome {
        case applied
        /// The folder couldn't be read to the end: what was learnt is applied,
        /// the rest is still unknown.
        case partial
        case refused
    }

    /// `restatDirectory` for several folders, read together, for a caller that
    /// holds the structural operation. A `nil` folder is one that no longer has a
    /// place in the scan: there is nothing to do for it.
    /// `removed` are files just deleted from there: should the read fail, their
    /// own sizes still come off.
    private func restatContents(of folders: [FSNode?], removed: [FileItem] = []) async -> [ReadOutcome] {
        // Each folder once, even if several of the paths behind them led to it.
        var readings: [Reading] = []
        var places: [ObjectIdentifier: Int] = [:]
        for case let node? in folders where canModifyTree && node.isDirectory && places[ObjectIdentifier(node)] == nil {
            guard let path = path(for: node) else { continue }
            places[ObjectIdentifier(node)] = readings.count
            readings.append(Reading(node: node, path: path, children: node.children))
        }
        func outcomes(_ byReading: [ReadOutcome]) -> [ReadOutcome] {
            folders.map { node in
                guard let node else { return .applied }
                return places[ObjectIdentifier(node)].map { byReading[$0] } ?? .refused
            }
        }
        let refused = [ReadOutcome](repeating: .refused, count: readings.count)
        guard !readings.isEmpty else { return outcomes(refused) }

        // Same epoch/ancestor discipline as `rescanSubtree`: hold the (unowned)
        // parent chain strongly across the suspension, abort if the tree moved.
        let epoch = treeEpoch
        let ancestors = readings.flatMap { [$0.node] + Self.retainedAncestors(of: $0.node) }
        defer { release(ancestors, of: epoch) }

        let seedPaths = Set(nodePaths.values)
        let exact = countingMode == .exact
        let reader = directoryReader
        let (snaps, skip) = await Task.detached(priority: .userInitiated) { [readings] in
            let skip = DirectoryScanner.recommendedSkipPaths(seedPaths: Array(seedPaths))
            return (await Self.inParallel(readings) {
                Self.snapshotDirectory($0, skipPaths: skip, seedPaths: seedPaths, hardlinkAware: exact, reader: reader)
            }, skip)
        }.value
        guard epoch == treeEpoch else { return outcomes(refused) }

        var results: [ReadOutcome] = []
        var arrivals: [(folder: Reading, names: [String])] = []
        var turn = ContinuousClock.now
        for (folder, snap) in zip(readings, snaps) {
            // Gone with the folder it was in, a moment ago.
            if path(for: folder.node) == folder.path {
                results.append(apply(snap, to: folder, removed: removed))
                if !snap.arrived.isEmpty { arrivals.append((folder, snap.arrived)) }
            } else {
                results.append(.applied)
            }
            // Leave room for a frame. The tree is whole between two folders.
            if ContinuousClock.now - turn > .milliseconds(6) {
                await Task.yield()
                guard epoch == treeEpoch else { return outcomes(refused) }
                turn = .now
            }
        }
        purgeCaches()
        guard await scanArrivals(arrivals, skipPaths: skip) else { return outcomes(refused) }
        return outcomes(results)
    }

    /// `body` on every item, a few at a time, in the order of the items.
    nonisolated private static func inParallel<T: Sendable, R: Sendable>(
        _ items: [T], _ body: @escaping @Sendable (T) -> R
    ) async -> [R] {
        let lanes = min(4, items.count)
        guard lanes > 1 else {
            return await OwnThread.run("tree") { DatalessPolicy.withoutDownloading { items.map(body) } }
        }
        return await withTaskGroup(of: [(Int, R)].self) { group in
            for lane in 0..<lanes {
                group.addTask {
                    await OwnThread.run("tree") {
                        DatalessPolicy.withoutDownloading {
                            stride(from: lane, to: items.count, by: lanes).map { ($0, body(items[$0])) }
                        }
                    }
                }
            }
            var results = [R?](repeating: nil, count: items.count)
            for await part in group { for (index, result) in part { results[index] = result } }
            return results.compactMap { $0 }
        }
    }

    /// Book what a folder was found to hold. Without a pause; the sub-folders that
    /// appeared are left to `scanArrivals`.
    private func apply(_ snap: DirSnapshot, to folder: Reading, removed: [FileItem]) -> ReadOutcome {
        let (node, path) = (folder.node, folder.path)
        // Vanished or unreadable: the parent's own event reconciles a removal;
        // nothing to apply here (and nothing to retry against).
        if snap.failed, removed.isEmpty { return .applied }

        // The "old" side of the File-types diff must be captured before the file
        // deltas (they move `directFileCount`, the listing's validity tag).
        let oldExt = extSnapshots[path] ?? cachedExtTable(of: node)

        if !snap.failed {
            if node.isUnreadable { // it was opened just now
                node.clearUnreadable()
                errorCount = max(0, errorCount - 1)
                treeChanges.any = true
            }
            bookDisappeared(snap, from: folder)
        }

        // Exact file deltas. Where the read fell short, only growth is proven:
        // a smaller figure may just be what the listing left out.
        let complete = !snap.failed && !snap.partial
        let booked = node.directTotals
        let known = removed.reduce(SizeDelta()) { $0 + SizeDelta($1) }.capped(at: booked)
        var delta = snap.files - booked
        if !complete, snap.failed || delta.shrinks { delta = -known }
        if !delta.isZero {
            node.adjustDirectFiles(by: delta)
            node.propagate(delta)
            noteAppliedPhysical(delta.physical)
            forgetOrder() // sibling order may have changed
            treeChanges.any = true
        }
        if complete || snap.newestMTime > node.directNewestMTime {
            node.updateDirectNewestMTime(snap.newestMTime)
        }

        // File-types: exact diff when we hold this directory's old table
        // (stored by a previous re-stat, or derivable from a complete cached
        // listing). Otherwise take out what is known to be gone, if anything,
        // and mark the drift that remains.
        if complete, let oldExt {
            if oldExt != snap.ext, let ds = scanner as? DirectoryScanner {
                ds.subtractExtensions(oldExt)
                ds.mergeExtensions(snap.ext)
                treeChanges.types = true
            }
        } else if !delta.isZero {
            if !removed.isEmpty {
                var table: [ExtKey: ExtStat] = [:]
                for file in removed {
                    let size = SizeDelta(file).capped(at: booked)
                    table[ExtKey(fileName: file.name), default: ExtStat()]
                        .merge(ExtStat(logical: size.logical, physical: size.physical, count: size.count))
                }
                scanner?.subtractExtensions(table)
                treeChanges.types = true
            }
            if delta != -known { typesDrifted = true }
        }
        if countingMode == .exact, snap.sawHardlinks { exactDrifted = true }

        let key = ObjectIdentifier(node)
        if complete {
            if node.dominantExt != snap.dominantExt {
                node.updateDominantExt(snap.dominantExt)
                treeChanges.any = true
            }
            storeExtSnapshot(snap.ext, for: path)
            // The snapshot *is* the fresh listing — the outline follows for free.
            let shown = fileCache[key]
            if shown.map({ $0.count != snap.files.count || $0.items != snap.items }) ?? (fileCache.count < Self.spareListings) {
                fileCache[key] = FileListing(node: node, count: snap.files.count, items: snap.items)
                if shown != nil { treeChanges.any = true }
            }
        } else if fileCache.removeValue(forKey: key) != nil { // re-enumerate fresh next time
            treeChanges.any = true
        }
        return snap.partial ? .partial : .applied
    }

    /// Disappeared: subtract the subtrees' aggregates and detach them — the same
    /// brick as user deletion, so navigation state is lifted to a survivor.
    /// File-types: content gone from disk can't be re-walked, but a directory
    /// past re-stats snapshotted (down to its last sub-folder) is fully known
    /// — subtract its table exactly (the QA case: a watched download
    /// vanishing). Anything else stays a marked drift.
    private func bookDisappeared(_ snap: DirSnapshot, from folder: Reading) {
        guard !snap.gone.isEmpty else { return }
        let prefix = folder.path == "/" ? "/" : folder.path + "/"
        for child in snap.gone {
            if let known = storedExtTable(ofSubtree: child, at: prefix + child.name) {
                scanner?.subtractExtensions(known)
                treeChanges.types = true
            } else {
                typesDrifted = true
            }
            // Which files in there had other names can't be asked any more.
            if countingMode == .exact, child.fileCount.load(ordering: .relaxed) > 0,
               (scanner as? DirectoryScanner)?.sawHardlinks == true { exactDrifted = true }
        }
        detachFolders(snap.gone, from: folder.node, at: folder.path, census: snap.census)
    }

    /// Appeared: attach fresh nodes and scan *only that new content*, all under one
    /// parallel sub-scanner (multi-seed). Their extensions merge exactly — nothing
    /// of it was ever booked before. Returns false when the tree was replaced while
    /// they were being scanned.
    private func scanArrivals(_ arrivals: [(folder: Reading, names: [String])], skipPaths: Set<String>) async -> Bool {
        var seeds: [DirectoryScanner.Seed] = []
        for (folder, names) in arrivals where path(for: folder.node) == folder.path {
            let prefix = folder.path == "/" ? "/" : folder.path + "/"
            let children = names.map { FSNode(name: $0, parent: folder.node, isDirectory: true) }
            folder.node.appendChildren(children)
            subfoldersChanged(of: folder.node)
            seeds += children.map { .init(path: prefix + $0.name, node: $0) }
        }
        guard let first = seeds.first else { return true }
        let epoch = treeEpoch
        let sub = DirectoryScanner(root: first.node, seeds: seeds, skipPaths: skipPaths, exact: countingMode == .exact)
        activeSubScan = sub
        sub.start()
        let unreadable = await OwnThread.run("tree") { [seeds] in
            sub.waitUntilFinished()
            return seeds.reduce(0) { $0 + Self.census(of: $1.node).unreadable }
        }
        activeSubScan = nil
        guard epoch == treeEpoch else { return false }
        dirCount += sub.directoryCount
        errorCount += unreadable
        noteAppliedPhysical(seeds.reduce(0) { $0 + $1.node.aggPhysical.load(ordering: .relaxed) })
        if sub.sawHardlinks { exactDrifted = true } // deduplicated among themselves only
        (scanner as? DirectoryScanner)?.mergeExtensions(sub.snapshotRawExtensions())
        forgetOrder() // these folders grew, and so did all those above them
        treeChanges = TreeChanges(any: true, structure: true, types: true)
        return true
    }

    /// Per-extension table a whole subtree is booked with, or nil when one of its
    /// folders was never re-read since the scan nor listed completely.
    private func storedExtTable(ofSubtree node: FSNode, at path: String) -> [ExtKey: ExtStat]? {
        var total: [ExtKey: ExtStat] = [:]
        var stack = [(node: node, path: path)]
        while let (folder, folderPath) = stack.popLast() {
            if folder.directFileCount > 0 {
                guard let table = extSnapshots[folderPath] ?? cachedExtTable(of: folder) else { return nil }
                for (key, stat) in table { total[key, default: ExtStat()].merge(stat) }
            }
            let prefix = folderPath == "/" ? "/" : folderPath + "/"
            for child in folder.children { stack.append((child, prefix + child.name)) }
        }
        return total
    }

    /// Complete listing from `fileCache` → per-extension table, or nil when the
    /// cache is missing, stale, or capped (a capped one would under-subtract).
    private func cachedExtTable(of node: FSNode) -> [ExtKey: ExtStat]? {
        guard let cached = fileCache[ObjectIdentifier(node)],
              cached.count == node.directFileCount,
              cached.items.count == Int(cached.count) else { return nil }
        var table: [ExtKey: ExtStat] = [:]
        for item in cached.items {
            table[ExtKey(fileName: item.name), default: ExtStat()]
                .add(logical: item.logical, physical: item.physical)
        }
        return table
    }

    private func storeExtSnapshot(_ table: [ExtKey: ExtStat], for path: String) {
        if extSnapshots.updateValue(table, forKey: path) == nil {
            extSnapshotOrder.append(path)
            if extSnapshotOrder.count > Self.extSnapshotCap {
                extSnapshots[extSnapshotOrder.removeFirst()] = nil
            }
        }
    }

    /// Drop stored tables under a re-scanned subtree — the global table was
    /// re-derived for that area, so the old snapshots no longer describe what
    /// it booked and a later diff would subtract the wrong "old".
    private func pruneExtSnapshots(under paths: Set<Substring>) {
        let doomed = extSnapshots.keys.filter { TreeQuery.covers(paths, $0) }
        guard !doomed.isEmpty else { return }
        for key in doomed { extSnapshots[key] = nil }
        extSnapshotOrder.removeAll { extSnapshots[$0] == nil }
    }

    private func refreshTotals() {
        guard let root else { return }
        totalLogical = root.aggLogical.load(ordering: .relaxed)
        totalPhysical = root.aggPhysical.load(ordering: .relaxed)
        fileCount = root.fileCount.load(ordering: .relaxed)
    }

    // MARK: Treemap zoom

    /// A folder the map was on. The path outlives the node: reading a folder again
    /// replaces everything below it.
    private struct Place {
        let epoch: UInt64
        weak var node: FSNode?
        let path: String?
    }
    /// Where Back leads, the latest last. A double-click lands on what is under the
    /// pointer, often many levels down: one step has to undo it.
    private var placesBehind: [Place] = []
    private static let placesKept = 64
    /// The focus is following the camera. A whole pan is one move: Back leads to
    /// where it started, not through every folder it crossed.
    @ObservationIgnored private var isRoaming = false
    /// The map shows a part of `zoomRoot` only, its camera being closer than the
    /// folder. Set by the map on screen.
    private(set) var isMapInsideFolder = false

    /// Single point that keeps `selection` and the list's `selectedRowID` in
    /// lock-step — the list, breadcrumb and treemap always agree on the node.
    private func setSelection(_ node: FSNode?) {
        selection = node
        selectedRowID = node.map { .dir(ObjectIdentifier($0)) }
        selectedRowIDs = selectedRowID.map { [$0] } ?? []
    }

    func zoom(into node: FSNode) {
        guard node.isDirectory else { return }
        leave(for: node)
        zoomRoot = node
        setSelection(node)
        zoomRequestID &+= 1
    }

    /// SPEC-10: the treemap camera settled over `node` — follow it in the
    /// breadcrumb/list without triggering a camera flight back (no request bump)
    /// and without hijacking the selection.
    func cameraDidFocus(_ node: FSNode) {
        guard node !== zoomRoot else { return }
        if !isRoaming { leave(for: node) }
        isRoaming = true
        zoomRoot = node
    }

    /// The map says whether its camera is closer than the folder it is on. Not from
    /// inside a view update: this is read by views.
    func mapCamera(isInsideFolder: Bool) {
        if isMapInsideFolder != isInsideFolder { isMapInsideFolder = isInsideFolder }
    }

    /// Breadcrumb path: scan root → current zoom root.
    var zoomPath: [FSNode] {
        guard let zoom = zoomRoot else { return [] }
        var path: [FSNode] = []
        var node: FSNode? = zoom
        while let cur = node { path.append(cur); node = cur.parent }
        return path.reversed()
    }

    /// Navigate to a breadcrumb node: zoom the treemap there, select it, and
    /// reveal it in the outline — one click, both panes updated.
    func navigate(to node: FSNode) {
        leave(for: node)
        zoomRoot = node
        reveal(node) // sets selection, selectedRowID, revealTarget, expands ancestors
        zoomRequestID &+= 1
    }

    /// One step out: first the whole of the current folder when the camera is
    /// inside it, then its parent.
    func zoomOut() {
        if isMapInsideFolder {
            isMapInsideFolder = false
            isRoaming = false
            zoomRequestID &+= 1
        } else if let parent = zoomRoot?.parent {
            leave(for: parent)
            show(parent)
        }
    }

    func resetZoom() {
        if let root { leave(for: root) }
        zoomRoot = root
        setSelection(root)
        zoomRequestID &+= 1
    }

    /// Whether zooming out is possible (drives the breadcrumb button + ⌘↑).
    var canZoomOut: Bool { isMapInsideFolder || zoomRoot?.parent != nil }

    /// Back to the previous place, however many levels away.
    func goBack() {
        while let place = placesBehind.popLast() {
            guard let node = folder(at: place), node !== zoomRoot else { continue }
            isRoaming = false
            show(node)
            return
        }
    }

    var canGoBack: Bool {
        placesBehind.reversed().contains { place in
            guard let node = folder(at: place) else { return false }
            return node !== zoomRoot
        }
    }

    private func show(_ node: FSNode) {
        zoomRoot = node
        setSelection(node)
        revealTarget = node // scroll the list to the newly focused node
        zoomRequestID &+= 1
    }

    /// Note where the map is, before it goes to `node`.
    private func leave(for node: FSNode) {
        isRoaming = false
        guard let here = zoomRoot, here !== node else { return }
        placesBehind.append(Place(epoch: treeEpoch, node: here, path: path(for: here)))
        if placesBehind.count > Self.placesKept { placesBehind.removeFirst() }
    }

    /// `nil` when the place is gone: deleted, or part of another scan.
    private func folder(at place: Place) -> FSNode? {
        guard place.epoch == treeEpoch else { return nil }
        if let node = place.node, self.path(for: node) != nil { return node }
        return place.path.flatMap { node(atTreePath: $0) }
    }

    /// Nothing selected: the maps lift the veil they put over everything else.
    func clearSelection() { setSelection(nil) }

    /// The file that is selected, when the selection is a file of `selection`.
    var selectedFileName: String? {
        guard case .file(_, let name)? = selectedRowID else { return nil }
        return name
    }

    /// Select a file coming from a map, and unfold its folder in the outline.
    func reveal(fileNamed name: String, in folder: FSNode) {
        guard let file = filesIn(folder).first(where: { $0.name == name }) else { return reveal(folder) }
        expandAncestors(of: folder)
        expanded.insert(folder)
        selectFile(file, parent: folder)
        revealTarget = folder
    }

    // MARK: Timer / refresh

    private func startTimer() {
        // Keep App Nap from throttling the scan when the app loses focus, but still
        // allow the system to sleep on idle (respectful of battery).
        scanActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Disk scan")
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(final: false) }
        }
        timer.tolerance = 0.02 // let the OS coalesce wake-ups
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        if let activity = scanActivity {
            ProcessInfo.processInfo.endActivity(activity)
            scanActivity = nil
        }
    }

    private func refresh(final: Bool) {
        guard let scanner, let root else { return }
        // Asked before the totals are read, not after: workers may book their
        // last folders in between, and nothing would read the totals again.
        let done = scanner.isFinished && !seedsUnresolved

        totalLogical = root.aggLogical.load(ordering: .relaxed)
        totalPhysical = root.aggPhysical.load(ordering: .relaxed)
        fileCount = root.fileCount.load(ordering: .relaxed)
        dirCount = scanner.directoryCount
        errorCount = scanner.scanErrorCount

        let now = Date()
        elapsed = now.timeIntervalSince(startTime)
        let dt = now.timeIntervalSince(lastSampleTime)
        if dt >= 0.4 {
            filesPerSecond = Double(fileCount - lastSampleCount) / dt
            lastSampleCount = fileCount
            lastSampleTime = now
        }

        // The extension table is comparatively costly to materialise; do it less
        // often than the size refresh.
        tickIndex += 1
        if final || tickIndex % 4 == 0 {
            extRows = scanner.snapshotExtensions(limit: Self.typeRowLimit)
        }

        if done && phase == .scanning {
            if let f = scanner.failure {
                phase = .failed
                failureMessage = f
            } else {
                phase = .finished
                scanDate = Date()
                // Open the MCP socket only now: a session that attaches finds a
                // finished tree rather than an empty controller (SPEC-14 §3.5).
                MCPBridge.shared.startIfNeeded(controller: self)
                startWatching() // begin watching the disk for changes (SPEC-04)
                // Capture the budget baseline *after* startWatching — it resets
                // watch state (including the baseline) on entry (issue #14).
                rebaselineDrift()
            }
            filesPerSecond = 0
            stopTimer()
            extRows = scanner.snapshotExtensions(limit: Self.typeRowLimit)
            forgetOrder()
            search() // the folders found last weren't there to be searched
        } else if final {
            forgetOrder() // stopped: this is the last word
        } else if ContinuousClock.now - lastReorder >= Self.reorderInterval, !listIsInUse {
            lastReorder = .now
            forgetOrder()
        }
        if tickIndex % 20 == 0 { search() }

        bump()
    }

    private func bump() {
        version &+= 1
        // The tree may have been rebuilt under the verdicts (SPEC-02 invalidate
        // replaces nodes with fresh objects); re-resolve them by path.
        if !verdictPaths.isEmpty { rebindVerdicts() }
    }
}

private extension SizeDelta {
    /// One file's share of its folder's totals.
    init(_ file: ScanController.FileItem) {
        self.init(logical: file.logical, physical: file.physical, count: 1,
                  sparseExcess: file.sparseExcess, compressedExcess: file.compressedExcess)
    }
}

/// Counts what a permanent deletion has removed, and stops it on request.
private final class RemovalWatch: NSObject, FileManagerDelegate, @unchecked Sendable {
    private let removed = Atomic<Int64>(0)
    private let stopped = Atomic<Bool>(false)
    var count: Int64 { removed.load(ordering: .relaxed) }
    var isStopped: Bool { stopped.load(ordering: .relaxed) }
    func stop() { stopped.store(true, ordering: .relaxed) }

    func fileManager(_ fileManager: FileManager, shouldRemoveItemAtPath path: String) -> Bool {
        guard !isStopped else { return false }
        removed.wrappingAdd(1, ordering: .relaxed)
        return true
    }
}
