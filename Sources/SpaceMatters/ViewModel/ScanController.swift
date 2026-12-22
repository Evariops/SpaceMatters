import Foundation
import Observation
import AppKit
import CoreServices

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

    /// Bumped on every refresh so size-dependent views recompute.
    private(set) var version: UInt64 = 0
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
        if selectedExt != nil { searchQuery = ""; searchDirect = []; searchPath = [] }
        highlightVersion &+= 1
    }

    // MARK: Search

    var searchQuery = ""
    /// Directories whose name matched (bright in the treemap, bold in the tree).
    @ObservationIgnored private(set) var searchDirect: Set<ObjectIdentifier> = []
    /// Matches + their ancestors — the pruned tree shown while searching.
    @ObservationIgnored private var searchPath: Set<ObjectIdentifier> = []

    var isSearching: Bool { !searchQuery.isEmpty }
    func isSearchMatch(_ node: FSNode) -> Bool { searchDirect.contains(ObjectIdentifier(node)) }
    var searchMatchIDs: Set<ObjectIdentifier> { searchDirect }

    @ObservationIgnored private var searchGeneration = 0

    func setSearch(_ query: String) {
        searchQuery = query
        selectedExt = nil
        highlightVersion &+= 1
        searchGeneration += 1
        let gen = searchGeneration
        guard !query.isEmpty, let root else {
            searchDirect = []; searchPath = []; bump(); return
        }
        // Walk the tree off the main thread (up to hundreds of thousands of
        // directories) so typing never hitches; apply the result on the main actor
        // unless a newer keystroke has already superseded this one.
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> (Set<ObjectIdentifier>, Set<ObjectIdentifier>) in
                var direct = Set<ObjectIdentifier>()
                var path = Set<ObjectIdentifier>()
                func walk(_ node: FSNode) {
                    if node.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        direct.insert(ObjectIdentifier(node))
                        var p: FSNode? = node
                        while let cur = p { path.insert(ObjectIdentifier(cur)); p = cur.parent }
                    }
                    for child in node.children { walk(child) }
                }
                walk(root)
                return (direct, path)
            }.value
            guard gen == self.searchGeneration else { return }
            self.searchDirect = result.0
            self.searchPath = result.1
            self.bump()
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
    /// Precise re-stats per reconcile cycle; the excess stays dirty for the next.
    @ObservationIgnored var restatCapPerCycle = 256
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
    private func noteAppliedPhysical(_ delta: Int64) {
        appliedPhysicalDelta += delta
        changedBytes = appliedPhysicalDelta
    }

    /// Restart the drift accounting from the disk's current state (scan end,
    /// consented refresh) — everything before it is considered reconciled.
    private func rebaselineDrift() {
        baselineFreeBytes = volumeFreeBytes()
        appliedPhysicalDelta = 0
        changedBytes = 0
        driftBytes = 0
        driftLatched = false
        driftOverBudgetSince = nil
    }

    @ObservationIgnored private var reconcileRunning = false
    @ObservationIgnored private var reconcileAgain = false
    @ObservationIgnored private var reconcileRetryScheduled = false
    @ObservationIgnored private var lastAutoSubtreeScan: [String: Date] = [:]

    /// Whether a node sits on a changed path (drives the per-row "dirty" dot).
    func isDirty(_ node: FSNode) -> Bool {
        guard !dirtyPaths.isEmpty, let p = path(for: node) else { return false }
        return dirtyPaths.contains(p)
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
            let cmd = await Task.detached(priority: .userInitiated) {
                VMProbe.scanCommand(machine: machine, scope: scope)
            }.value
            // Home, Stop or another scan in the meantime.
            guard epoch == self.treeEpoch, self.phase == .scanning else { return }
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
        self.searchQuery = ""; self.searchDirect = []; self.searchPath = []
        self.rootPath = displayPath
        self.rootName = root.name
        self.scanner = scanner
        self.isHostScan = isHost

        sortCache.removeAll()
        fileCache.removeAll()
        self.nodePaths = nodePaths
        self.seedBases = Self.seedBases(root: root, nodePaths: nodePaths, isHost: isHost)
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
                await Task.detached(priority: .userInitiated) { ds.waitUntilFinished() }.value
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
        rootPath = ""
        rootName = ""
        scanTarget = nil
        isHostScan = true
        failureMessage = nil
        phase = .idle

        totalLogical = 0; totalPhysical = 0; fileCount = 0; dirCount = 0; errorCount = 0
        filesPerSecond = 0; elapsed = 0; extRows = []
        sortCache.removeAll(); fileCache.removeAll(); nodePaths.removeAll()
        seedBases = [] // don't retain the whole old tree on the splash
        drainingCancelledScan = false
        releaseAfterDrain(scanner: oldScanner, root: oldRoot)
        bump()
    }

    // MARK: Outline rows (directories + lazily-listed files)

    /// A file inside a directory. Files aren't kept in the tree (RAM), so they're
    /// listed on demand per expanded folder and cached.
    struct FileItem {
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
    }

    /// A flattened outline row: a directory or a file.
    struct OutlineRow: Identifiable {
        enum Kind {
            case directory(FSNode)
            case file(FileItem, parent: FSNode)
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

    // Caches (not observed).
    @ObservationIgnored private var sortCache: [ObjectIdentifier: [FSNode]] = [:]
    /// Cached file listing per directory, tagged with the directory's direct-file
    /// count so it stays valid during a live scan and only re-enumerates the disk
    /// when that directory's contents actually changed. Items are kept sorted by
    /// on-disk size: `visibleRows()` runs at 10 Hz during a scan and must not
    /// re-sort every expanded folder's files on each evaluation.
    private struct FileListing { let count: Int64; let items: [FileItem] }
    @ObservationIgnored private var fileCache: [ObjectIdentifier: FileListing] = [:]
    /// Directories whose file listing is being enumerated off-main right now
    /// (prevents duplicate walks while `visibleRows()` polls at 10 Hz).
    @ObservationIgnored private var fileListingsInFlight: Set<ObjectIdentifier> = []
    /// Resolved paths for seed (root/volume) nodes, so any node's full path can be
    /// rebuilt on demand without storing a path on every node.
    @ObservationIgnored private var nodePaths: [ObjectIdentifier: String] = [:]
    /// The way back: every spelling a seed's path has, as given and with its
    /// symlinks resolved.
    @ObservationIgnored private var seedBases: [(node: FSNode, path: String)] = []

    private static let maxFilesPerFolder = 2000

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
        }
    }

    /// Children sorted by on-disk size, cached after the scan so repeated
    /// outline rebuilds are O(1) lookups, not sorts.
    func sortedChildren(_ node: FSNode) -> [FSNode] {
        let children = node.children
        if phase == .scanning {
            return children.sorted { $0.sizeOnDisk > $1.sizeOnDisk }
        }
        let key = ObjectIdentifier(node)
        if let cached = sortCache[key], cached.count == children.count { return cached }
        let sorted = children.sorted { $0.sizeOnDisk > $1.sizeOnDisk }
        sortCache[key] = sorted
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
        if let cached = fileCache[key], cached.count == count { return cached.items }

        // Cache miss: enumerate off the main actor — a 100k-file folder or a slow
        // network volume must not beach-ball the UI — and repaint when it lands.
        // Callers get an empty placeholder for the frame or two it takes.
        guard count > 0 else {
            fileCache[key] = FileListing(count: count, items: [])
            return []
        }
        guard let dirPath = path(for: node) else { return [] } // no longer in the tree
        guard !fileListingsInFlight.contains(key) else { return [] }
        fileListingsInFlight.insert(key)
        let epoch = treeEpoch
        Task { @MainActor in
            var items = await Task.detached(priority: .userInitiated) {
                DatalessPolicy.withoutDownloading { Self.enumerateFiles(dirPath: dirPath) }
            }.value
            self.fileListingsInFlight.remove(key)
            guard epoch == self.treeEpoch, !node.isDetached else { return }
            // The folder changed while it was being listed: these items describe
            // neither state. The repaint asks again.
            guard node.directFileCount == count else { self.bump(); return }
            items.sort { $0.physical > $1.physical }
            if items.count > Self.maxFilesPerFolder {
                items.removeLast(items.count - Self.maxFilesPerFolder)
            }
            self.fileCache[key] = FileListing(count: count, items: items)
            self.bump()
        }
        return []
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
    func llmBriefing(maxNodes: Int = 300) -> String? {
        guard let root else { return nil }
        let target = zoomRoot ?? root
        let whole = target === root
        let snapshot = TreeDigest.Snapshot(
            title: whole ? rootName : target.name,
            path: path(for: target) ?? rootPath,
            isWholeScan: whole,
            onDisk: target.sizeOnDisk,
            apparent: target.sizeApparent,
            files: target.fileCount.load(ordering: .relaxed),
            // Only the scan-wide directory count is tracked; a subtree's would be
            // a fresh walk for one header number.
            folders: whole ? dirCount : nil,
            skipped: errorCount,
            counting: countingMode,
            scanDate: scanDate,
            elapsed: elapsed,
            // `extRows` is scanner-global and exact; a subtree gets the
            // reconstructed estimate instead, labelled as such by the renderer.
            // There is no exact third option — no per-directory extension table
            // survives the scan, by design.
            types: whole ? extRows : TreeQuery.approximateTypes(of: target))
        return TreeDigest.briefing(root: target, snapshot: snapshot,
                                   options: .init(maxNodes: maxNodes))
    }

    /// Puts `llmBriefing()` on the general pasteboard. Returns false when there
    /// was nothing to copy, so the caller can stay silent instead of clearing the
    /// user's clipboard for no reason.
    @discardableResult
    func copyLLMBriefing() -> Bool {
        guard let text = llmBriefing() else { return false }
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
        guard let hit = descend(to: path), hit.exact, self.path(for: hit.node) == path else { return nil }
        return hit.node
    }

    /// Symlink-tolerant path→node resolution: FSEvents reports *resolved* paths
    /// (e.g. `/private/var/…`) that wouldn't otherwise match a seed picked as
    /// `/var/…`, and people type `/var/log` for what a scan of `/` holds under
    /// `/private`. The path as given goes first: it is nearly always the tree's
    /// own spelling, and costs no system call.
    private func resolveNode(toPath target: String) -> (node: FSNode, exact: Bool)? {
        let hit = descend(to: target)
        // Paths of a VM or an SSH host mean nothing to this Mac's symlinks.
        if hit?.exact == true || !isHostScan { return hit }
        let canonical = TreeQuery.canonicalPath(target)
        return canonical == target ? hit : descend(to: canonical)
    }

    private func descend(to target: String) -> (node: FSNode, exact: Bool)? {
        let seed = seedBases
            .filter { TreeQuery.covers($0.path, target) }
            .max { $0.path.count < $1.path.count }
        guard let seed else { return nil }
        return TreeQuery.descend(from: seed.node, at: seed.path, to: target)
    }

    private static func seedBases(
        root: FSNode, nodePaths: [ObjectIdentifier: String], isHost: Bool
    ) -> [(node: FSNode, path: String)] {
        var bases: [(node: FSNode, path: String)] = []
        for node in [root] + root.children {
            guard let path = nodePaths[ObjectIdentifier(node)] else { continue }
            bases.append((node, path))
            guard isHost else { continue }
            let canonical = TreeQuery.canonicalPath(path)
            if canonical != path { bases.append((node, canonical)) }
        }
        return bases
    }

    /// Visible outline rows (root + descendants of expanded nodes), with each
    /// expanded folder's files mixed in, biggest-first. O(visible), not O(tree).
    func visibleRows() -> [OutlineRow] {
        guard let root else { return [] }

        // Search mode: show only the pruned path tree (matches + ancestors),
        // fully expanded, directories only.
        if isSearching {
            var out: [OutlineRow] = []
            func walk(_ node: FSNode, depth: Int, siblingMax: Int64) {
                guard searchPath.contains(ObjectIdentifier(node)) else { return }
                let kids = sortedChildren(node).filter { searchPath.contains(ObjectIdentifier($0)) }
                out.append(OutlineRow(
                    kind: .directory(node), depth: depth, siblingMax: siblingMax,
                    isExpandable: false, isExpanded: !kids.isEmpty, id: .dir(ObjectIdentifier(node))))
                let childMax = max(kids.first?.sizeOnDisk ?? 1, 1)
                for kid in kids { walk(kid, depth: depth + 1, siblingMax: childMax) }
            }
            walk(root, depth: 0, siblingMax: max(root.sizeOnDisk, 1))
            return out
        }

        // Verdicts-only: the same pruned-tree shape search uses — the marked
        // folders plus the ancestors needed to place them, fully expanded, and
        // nothing below a mark (its contents are not the finding, it is).
        if showVerdictsOnly, !verdictsByNode.isEmpty {
            var out: [OutlineRow] = []
            func walk(_ node: FSNode, depth: Int, siblingMax: Int64) {
                let id = ObjectIdentifier(node)
                guard verdictAncestry.contains(id) || verdictsByNode[id] != nil else { return }
                let marked = verdictsByNode[id] != nil
                let kids = marked ? [] : sortedChildren(node).filter {
                    verdictAncestry.contains(ObjectIdentifier($0)) || verdictsByNode[ObjectIdentifier($0)] != nil
                }
                out.append(OutlineRow(
                    kind: .directory(node), depth: depth, siblingMax: siblingMax,
                    isExpandable: false, isExpanded: !kids.isEmpty, id: .dir(id)))
                let childMax = max(kids.first?.sizeOnDisk ?? 1, 1)
                for kid in kids { walk(kid, depth: depth + 1, siblingMax: childMax) }
            }
            walk(root, depth: 0, siblingMax: max(root.sizeOnDisk, 1))
            return out
        }

        var out: [OutlineRow] = []
        out.reserveCapacity(256)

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

            let kids = sortedChildren(node)
            // Pre-sorted by on-disk size (cached). Files occupying zero blocks are
            // dropped — a space tool has nothing to say about them (macOS marker
            // files like `.localized`, empty locks…). Sorted descending → the zero
            // tail is a prefix cut, not a filter pass.
            let files = filesIn(node).prefix(while: { $0.physical > 0 })
            let childMax = max(kids.first?.sizeOnDisk ?? 0, files.first?.physical ?? 0, 1)

            // Merge folders + files by size, biggest first.
            var di = 0, fi = 0
            while di < kids.count || fi < files.count {
                if fi >= files.count || (di < kids.count && kids[di].sizeOnDisk >= files[fi].physical) {
                    walk(kids[di], depth: depth + 1, siblingMax: childMax)
                    di += 1
                } else {
                    let f = files[fi]
                    out.append(OutlineRow(
                        kind: .file(f, parent: node),
                        depth: depth + 1,
                        siblingMax: childMax,
                        isExpandable: false,
                        isExpanded: false,
                        id: .file(ObjectIdentifier(node), f.name)
                    ))
                    fi += 1
                }
            }
        }
        walk(root, depth: 0, siblingMax: max(root.sizeOnDisk, 1))
        return out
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
        case .directory(let node): return deletionTarget(directory: node)
        case .file(let file, let parent): return deletionTarget(file: file, parent: parent)
        }
    }

    private func isScanRoot(_ node: FSNode) -> Bool {
        node === root || nodePaths[ObjectIdentifier(node)] != nil
    }

    /// Trash or delete what the user confirmed. Waits for a refresh in progress
    /// instead of failing because of it, then looks the item up again: what was
    /// confirmed is a path, and only that path, still holding the same kind of
    /// thing, is touched. Recorded in the journal before and after.
    func remove(_ target: DeletionTarget, permanently: Bool,
                origin: DeletionOrigin = .window) async -> RemovalOutcome {
        let name = "“\(target.name)”"
        guard isHostScan else { return .refused("\(name) is on another machine: this scan is read-only.") }
        let epoch = treeEpoch
        // Dimmed from now on: the wait is part of the deletion.
        let row = rowID(of: target)
        if let row { deletingRows.insert(row) }
        defer { if let row { deletingRows.remove(row) } }

        await acquireStructuralOp()
        defer { releaseStructuralOp() }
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
        guard let kind = Self.kindOnDisk(target.path) else {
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
            outcome = await removeDirectory(folder, permanently: permanently) { journal(started) }
        } else {
            let file = FileItem(name: target.name, logical: target.bytes, physical: target.bytes, compressed: false)
            outcome = await removeFile(file, parent: folder, permanently: permanently) { journal(started) }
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

    private func rowID(of target: DeletionTarget) -> RowID? {
        if target.isDirectory { return node(atTreePath: target.path).map { .dir(ObjectIdentifier($0)) } }
        return node(atTreePath: Self.parentPath(of: target.path)).map { .file(ObjectIdentifier($0), target.name) }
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
        guard deletingRows.isEmpty else { return false }
        await acquireStructuralOp()
        defer { releaseStructuralOp() }
        return await removeDirectory(node, permanently: permanently) == .removed
    }

    /// `remove(directory:)`, for a caller that holds the structural operation.
    private func removeDirectory(_ node: FSNode, permanently: Bool,
                                 willTouchDisk: () -> Void = {}) async -> RemovalOutcome {
        guard canModifyTree, let parent = node.parent, !isScanRoot(node), let path = path(for: node) else {
            return .refused("“\(node.name)” is not a folder this scan can delete.")
        }
        // Hold the ancestors strongly and re-check the epoch after every
        // suspension: a Rescan/Home while we're off-actor must neither free the
        // chain we walk on resume nor let us mutate the tree that replaced ours.
        let epoch = treeEpoch
        let ancestors = Self.retainedAncestors(of: node)
        defer { withExtendedLifetime(ancestors) {} }
        let rowID = RowID.dir(ObjectIdentifier(node))
        deletingRows.insert(rowID)
        defer { deletingRows.remove(rowID) }

        // A6: capture the subtree's per-extension breakdown *before* deleting it
        // (off the main thread) so the File-types panel can be corrected after.
        // Not stored per node, so it must be re-enumerated from disk while it exists.
        let exact = countingMode == .exact
        let content = await Task.detached(priority: .userInitiated) {
            DirectoryScanner.subtreeExtensions(path: path, hardlinkAware: exact)
        }.value
        guard epoch == treeEpoch else { return .refused(Self.interrupted(node.name)) }

        willTouchDisk()
        if let reason = await Self.diskRemove(path: path, permanently: permanently) {
            guard epoch == treeEpoch else { return .failed(reason) }
            // A permanent deletion stops at the first item it can't delete, with
            // part of the folder already gone: only the disk knows which.
            if Self.kindOnDisk(path) == nil { _ = await restatContents(of: parent) }
            else if permanently { _ = await rescanSubtree(node) }
            return .failed(reason)
        }
        // Disk removal happened, but the tree it belonged to is gone — the
        // replacement scan observes the deletion by itself.
        guard epoch == treeEpoch else { return .removed }
        let booked = node.subtreeTotals
        applyDirectoryRemoval(node)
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
        if !content.table.isEmpty {
            scanner?.subtractExtensions(content.table)
            extRows = scanner?.snapshotExtensions(limit: Self.typeRowLimit) ?? extRows
        }
        return .removed
    }

    /// Take a directory that is gone from disk out of the tree.
    private func applyDirectoryRemoval(_ node: FSNode) {
        guard let survivor = node.parent else { return }
        let booked = node.subtreeTotals
        survivor.propagate(-booked)
        noteAppliedPhysical(-booked.physical)

        // Lift any navigation state that points into the subtree we're about to
        // free onto the surviving parent, and drop expanded/reveal references to
        // it. Must run *before* detaching, while the parent chain is intact — this
        // is what prevents the use-after-free through dangling `parent` pointers.
        if let z = zoomRoot, z === node || Self.isDescendant(z, of: node) { zoomRoot = survivor }
        if let s = selection, s === node || Self.isDescendant(s, of: node) {
            selection = survivor
            selectedRowID = .dir(ObjectIdentifier(survivor))
        }
        // Collapse the list selection onto the surviving primary row: any freed
        // rows must not linger in `selectedRowIDs` (they'd point at detached nodes).
        selectedRowIDs = selectedRowID.map { [$0] } ?? []
        if let r = revealTarget, r === node || Self.isDescendant(r, of: node) { revealTarget = nil }
        expanded = expanded.filter { $0 !== node && !Self.isDescendant($0, of: node) }

        // Keep the "folders" stat honest (A7): drop the whole deleted subtree —
        // and what couldn't be read in there is no longer missing from the total.
        let gone = Self.census(of: node)
        dirCount = max(0, dirCount - gone.folders)
        errorCount = max(0, errorCount - gone.unreadable)
        if let path = path(for: node) { pruneExtSnapshots(under: path) }

        survivor.removeChild(node)
        survivor.settleNewestMTime()
        node.detachSubtree()
        sortCache.removeAll(); fileCache.removeAll()
        refreshTotals()
        bump()
    }

    /// How many folders a subtree holds, itself included, and how many of them
    /// could not be opened.
    private static func census(of node: FSNode) -> (folders: Int64, unreadable: Int64) {
        var total: (folders: Int64, unreadable: Int64) = (node.isDirectory ? 1 : 0, node.isUnreadable ? 1 : 0)
        for child in node.children {
            let below = census(of: child)
            total.folders += below.folders
            total.unreadable += below.unreadable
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

    /// Same safety guards as `remove(directory:)`.
    @discardableResult
    func remove(file: FileItem, parent: FSNode, permanently: Bool) async -> Bool {
        guard deletingRows.isEmpty else { return false }
        await acquireStructuralOp()
        defer { releaseStructuralOp() }
        return await removeFile(file, parent: parent, permanently: permanently) == .removed
    }

    /// `remove(file:parent:)`, for a caller that holds the structural operation.
    private func removeFile(_ file: FileItem, parent: FSNode, permanently: Bool,
                            willTouchDisk: () -> Void = {}) async -> RemovalOutcome {
        guard canModifyTree, let path = path(forFile: file, parent: parent) else {
            return .refused("“\(file.name)” is not a file this scan can delete.")
        }
        let epoch = treeEpoch
        let ancestors = Self.retainedAncestors(of: parent)
        defer { withExtendedLifetime(ancestors) {} }
        let rowID = RowID.file(ObjectIdentifier(parent), file.name)
        deletingRows.insert(rowID)
        defer { deletingRows.remove(rowID) }

        // The blocks of a file with several names stay in use through the others.
        let shared = countingMode == .exact && (Self.kindOnDisk(path)?.links ?? 1) > 1
        willTouchDisk()
        if let reason = await Self.diskRemove(path: path, permanently: permanently) { return .failed(reason) }
        guard epoch == treeEpoch else { return .removed } // deleted on disk; tree is gone
        if shared { exactDrifted = true }
        // The listed size is not what comes off the totals: the file may have
        // changed since the scan counted it. Read the folder again, and apply the
        // difference with what it is booked at.
        _ = await restatContents(of: parent, removed: file)
        return .removed
    }

    /// The blocking filesystem call, kept off the main actor. Returns why it
    /// failed, `nil` when it didn't.
    private static func diskRemove(path: String, permanently: Bool) async -> String? {
        await Task.detached(priority: .userInitiated) {
            let url = URL(fileURLWithPath: path)
            do {
                if permanently { try FileManager.default.removeItem(at: url) }
                else { try FileManager.default.trashItem(at: url, resultingItemURL: nil) }
                return nil
            } catch { return error.localizedDescription }
        }.value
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
        return await rescanSubtree(node)
    }

    /// `invalidate(subtree:)`, for a caller that holds the structural operation.
    private func rescanSubtree(_ node: FSNode) async -> Bool {
        guard canModifyTree, node.isDirectory, let path = path(for: node) else { return false }
        // Same epoch/ancestor discipline as `remove(directory:)`. The strong
        // ancestors additionally keep the sub-scan's upward propagation safe on
        // its worker threads if a Rescan replaces the tree mid-flight.
        let epoch = treeEpoch
        let ancestors = Self.retainedAncestors(of: node)
        defer { withExtendedLifetime(ancestors) {} }

        // OLD subtree snapshot: aggregates, folder count, and per-extension bytes
        // where they are known. They can't be read back from the disk, which has
        // already changed.
        let booked = node.subtreeTotals
        let before = Self.census(of: node)
        let oldExt = node === root
            ? (scanner as? DirectoryScanner)?.snapshotRawExtensions()
            : storedExtTable(ofSubtree: node, at: path)

        // Capture navigation state that points *into* the subtree — its descendant
        // nodes are about to be replaced by fresh objects — then drop the strong
        // refs so the old subtree is freed cleanly (no dangling `unowned` parents).
        let selPath = selection.flatMap { Self.isDescendant($0, of: node) ? self.path(for: $0) : nil }
        let zoomPathStr = zoomRoot.flatMap { Self.isDescendant($0, of: node) ? self.path(for: $0) : nil }
        let revealPath = revealTarget.flatMap { Self.isDescendant($0, of: node) ? self.path(for: $0) : nil }
        let expandedInside = expanded.compactMap { Self.isDescendant($0, of: node) ? self.path(for: $0) : nil }
        if let s = selection, Self.isDescendant(s, of: node) { selection = node; selectedRowID = .dir(ObjectIdentifier(node)) }
        if let z = zoomRoot, Self.isDescendant(z, of: node) { zoomRoot = node }
        if let r = revealTarget, Self.isDescendant(r, of: node) { revealTarget = nil }
        expanded = expanded.filter { !Self.isDescendant($0, of: node) }

        // Detach the old subtree total from the ancestors; the node itself is
        // rebuilt from zero and re-propagates its fresh total up. The nodes below
        // are let go as soon as the re-scan replaces them: whoever still holds
        // one (a list row, a query's results) must find it marked by then.
        node.parent?.propagate(-booked)
        for child in node.children { child.detachSubtree() }
        node.zeroAggregates()
        node.clearUnreadable()

        // Re-scan in place: children are created with `node` as their parent, so
        // the parent chain stays intact all the way to the real root.
        let skip = DirectoryScanner.recommendedSkipPaths(seedPaths: [path])
        let sub = DirectoryScanner(root: node, seeds: [.init(path: path, node: node)], skipPaths: skip, exact: countingMode == .exact)
        activeSubScan = sub
        sub.start()
        await Task.detached(priority: .userInitiated) { sub.waitUntilFinished() }.value
        activeSubScan = nil
        // Torn down mid-re-scan (Rescan/Home): the half-reconciled subtree is
        // detached from anything visible; let it be freed with the old tree.
        guard epoch == treeEpoch else { return false }
        let fresh = node.subtreeTotals
        node.parent?.settleNewestMTime()

        // Reconcile the global File-types table. Exact when every folder of the
        // old subtree had its table stored (or when the subtree is the whole
        // scan). Otherwise the old sub-contribution is unknown (not stored per
        // node: the low-RAM design): new extensions show up, but nothing can be
        // taken out, and the panel is marked as off until the next full Rescan.
        // Sizes, counts and folder count are always exact.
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
        pruneExtSnapshots(under: path)
        noteAppliedPhysical(fresh.physical - booked.physical)

        // Folder count delta (A7 stays honest across the swap), and the folders
        // that can('t) be read any more.
        let after = Self.census(of: node)
        dirCount += after.folders - before.folders
        errorCount = max(0, errorCount + after.unreadable - before.unreadable)

        // Re-bind navigation to the rebuilt nodes by path (identities changed).
        if let p = zoomPathStr, let n = self.node(at: p) { zoomRoot = n }
        if let p = selPath, let n = self.node(at: p) { selection = n; selectedRowID = .dir(ObjectIdentifier(n)) }
        if let p = revealPath, let n = self.node(at: p) { revealTarget = n }
        for p in expandedInside { if let n = self.node(at: p) { expanded.insert(n) } }
        selectedRowIDs = selectedRowID.map { [$0] } ?? []

        sortCache.removeAll(); fileCache.removeAll()
        refreshTotals()
        extRows = scanner?.snapshotExtensions(limit: Self.typeRowLimit) ?? extRows
        bump()
        // The rebuilt nodes have fresh identities: an active search would keep
        // matching the freed objects and silently drop this subtree's hits.
        if isSearching { setSearch(searchQuery) }
        return true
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
        let handler: ([FSChange]) -> Void = { [weak self] changes in
            Task { @MainActor in
                // A batch already on its way when the tree was replaced is about
                // the previous one.
                guard let self, self.treeEpoch == epoch else { return }
                self.handleDiskChanges(changes)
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
    }

    /// Free bytes on the scanned volume, best-effort. Uses raw `statfs(2)`
    /// (`f_bavail`, what `df` reports) rather than `volumeAvailableCapacityKey`,
    /// which folds in macOS "purgeable" space and so doesn't track a write of a
    /// few hundred MB. `nil` when the root path can't be read.
    private func volumeFreeBytes() -> Int64? {
        guard !rootPath.isEmpty else { return nil }
        var s = statfs()
        guard statfs(rootPath, &s) == 0 else { return nil }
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
    func handleDiskChanges(_ changes: [FSChange]) {
        guard isHostScan, phase == .finished else { return }
        var touched = false
        for c in changes {
            if c.historyDone {
                if scanReplay == .delivering { scanReplay = .applying }
                continue
            }
            if c.rootChanged { watchRootChanged = true; touched = true; continue }
            guard let hit = resolveNode(toPath: c.path), let np = path(for: hit.node) else { continue }
            // Lost detail about a folder the tree doesn't have: listing the one it
            // is in tells whether it appeared, and only then is it scanned — not
            // everything around it.
            if markDirty(np, c.mustScanSubDirs && hit.exact ? .subtree : .restat) { touched = true }
            partialReads[np] = nil
        }
        // Mid-refresh: keep collecting dirty paths, but reconcile only after —
        // the free-space baseline is stale until the refresh re-bases it, and a
        // bump here would repaint the treemap over half-reconciled aggregates
        // (the transient wrong totals seen while a big subtree re-scans).
        guard !isRefreshing else { return }
        endScanReplayIfApplied()
        refreshDriftBytes()
        if touched { bump() } // repaint the dirty dots
        updateBannerState()
        // Live by default (SPEC-11): apply what just changed, silently.
        scheduleReconcile()
    }

    /// Returns whether the path wasn't dirty yet. `.subtree` is sticky: a later
    /// precise event must not downgrade it.
    @discardableResult
    private func markDirty(_ path: String, _ need: DirtyNeed) -> Bool {
        if need == .subtree || dirtyNeeds[path] == nil { dirtyNeeds[path] = need }
        return dirtyPaths.insert(path).inserted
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
    private func refreshDriftBytes() {
        guard scanReplay == .none else { return }
        guard let base = baselineFreeBytes, let free = volumeFreeBytes() else { return }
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
        if show != diskChanged {
            diskChanged = show
            bump()
        }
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
            self.refreshDriftBytes()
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
    }

    /// Decide how to reconcile the dirty set. Bursts coalesce by *common-prefix
    /// clustering*, never to the global common ancestor: a run of ≥
    /// `clusterMinRun` dirty directories under one ancestor becomes a single
    /// parallel subtree pass **iff** that ancestor is small enough to re-scan
    /// silently (`subtreeAutoMaxFiles`); scattered paths stay individual
    /// re-stats, capped per cycle. `fileCount` resolves a path to its subtree
    /// file count (`nil` = not in the tree, e.g. above the seed).
    static func planReconciliation(
        needs: [String: DirtyNeed],
        fileCount: (String) -> Int64?,
        underCooldown: (String) -> Bool,
        clusterMinRun: Int,
        subtreeAutoMaxFiles: Int64,
        consentMaxFiles: Int64,
        restatCap: Int
    ) -> ReconcilePlan {
        func isUnder(_ p: String, _ ancestor: String) -> Bool {
            p == ancestor || p.hasPrefix(ancestor == "/" ? "/" : ancestor + "/")
        }

        // Subsumption: a `.subtree` ancestor covers everything below it.
        var subtreeTargets: [String] = []
        var precise: [String] = []
        for p in needs.keys.sorted(by: { $0.count < $1.count }) {
            guard !subtreeTargets.contains(where: { isUnder(p, $0) }) else { continue }
            if needs[p] == .subtree { subtreeTargets.append(p) } else { precise.append(p) }
        }

        // Cluster dense runs of precise paths. Every proper ancestor prefix of a
        // dirty path is an existing node's path (dirty paths are node paths), so
        // counting per-prefix is exact. Deepest qualifying ancestors win —
        // tight clusters (node_modules) beat broad ones (the repo).
        if precise.count >= clusterMinRun {
            var counts: [String: Int] = [:]
            for p in precise {
                var prefix = Substring(p)
                while let cut = prefix.lastIndex(of: "/"), cut != prefix.startIndex {
                    prefix = prefix[..<cut]
                    counts[String(prefix), default: 0] += 1
                }
            }
            let candidates = counts.filter { $0.value >= clusterMinRun }.keys
                .sorted { a, b in a.count != b.count ? a.count > b.count : a < b }
            var chosen: [String] = []
            for cand in candidates {
                guard !chosen.contains(where: { isUnder(cand, $0) || isUnder($0, cand) }),
                      !subtreeTargets.contains(where: { isUnder(cand, $0) }),
                      let fc = fileCount(cand), fc <= subtreeAutoMaxFiles
                else { continue }
                chosen.append(cand)
            }
            if !chosen.isEmpty {
                precise.removeAll { p in chosen.contains { isUnder(p, $0) } }
                subtreeTargets += chosen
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
        let now = Date()
        let plan = Self.planReconciliation(
            needs: dirtyNeeds,
            fileCount: { [weak self] p in
                guard let self, let n = self.node(at: p) else { return nil }
                return n.fileCount.load(ordering: .relaxed)
            },
            underCooldown: { [weak self] p in
                guard let self, let last = self.lastAutoSubtreeScan[p] else { return false }
                return now.timeIntervalSince(last) < self.autoSubtreeCooldown
            },
            clusterMinRun: clusterMinRun,
            subtreeAutoMaxFiles: subtreeAutoMaxFiles,
            consentMaxFiles: consentMaxFiles,
            restatCap: restatCapPerCycle
        )

        // Each path leaves the dirty set right before it is read (an event that
        // comes in from then on is news) and re-enters it if that failed. Consent
        // + deferred paths stay dirty (and keep their dot).
        let epoch = treeEpoch
        for (paths, need) in [(plan.restats, DirtyNeed.restat), (plan.subtrees, .subtree)] {
            for p in paths {
                await acquireStructuralOp()
                defer { releaseStructuralOp() }
                guard epoch == treeEpoch, !isRefreshing else { return }
                consume(p, need)
                let outcome = await reconcile(p, need, silently: true)
                // The path belongs to a tree that is no longer there.
                guard epoch == treeEpoch else { return }
                settle(p, need, outcome)
            }
        }

        endScanReplayIfApplied()
        // Re-measure the drift with everything just applied accounted for.
        if !plan.restats.isEmpty || !plan.subtrees.isEmpty {
            refreshDriftBytes()
        }

        // Less what the re-stats above found gone.
        let consent = plan.consent.compactMap { p in node(atTreePath: p).map { (path: p, node: $0) } }
        pendingConsentPaths = Set(consent.map(\.path))
        pendingConsentFiles = consent.reduce(0) { $0 + $1.node.fileCount.load(ordering: .relaxed) }
        updateBannerState()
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

    /// Run one pass, the structural operation being held. The node is looked up
    /// now: an earlier pass may have rebuilt it (fresh identity, same path).
    private func reconcile(_ path: String, _ need: DirtyNeed, silently: Bool) async -> ReadOutcome {
        switch need {
        case .restat:
            guard let node = nearestNode(toPath: path) else { return .applied }
            if silently { autoRestatCount += 1 }
            return await restatContents(of: node)
        case .subtree:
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
        pendingConsentPaths.removeAll()
        pendingConsentFiles = 0
        guard !dirtyPaths.isEmpty else {
            diskChanged = false
            rebaselineDrift()
            return
        }
        // Shortest-first so subsuming subtree ancestors are seen before children.
        let sorted = dirtyPaths.sorted { $0.count < $1.count }
        var subtreeRoots: [String] = []
        var work: [(path: String, need: DirtyNeed)] = []
        for p in sorted {
            guard !subtreeRoots.contains(where: { TreeQuery.covers($0, p) }) else { continue }
            let need = dirtyNeeds[p] ?? .restat
            if need == .subtree { subtreeRoots.append(p) }
            work.append((p, need))
        }
        dirtyPaths.removeAll()
        dirtyNeeds.removeAll()
        diskChanged = false
        isRefreshing = true
        defer { isRefreshing = false }
        let epoch = treeEpoch
        for (p, need) in work {
            await acquireStructuralOp()
            defer { releaseStructuralOp() }
            guard epoch == treeEpoch else { return } // Rescan/Home mid-refresh
            let outcome = await reconcile(p, need, silently: false)
            guard epoch == treeEpoch else { return }
            settle(p, need, outcome)
        }
        scanDate = Date()
        // Re-baseline the budget so the banner measures drift from *this*
        // refresh; events collected mid-refresh re-evaluate from here (dirty
        // dots stay, banner off until real drift crosses the budget again).
        scanReplay = .none
        rebaselineDrift()
        diskChanged = false
        bump()   // repaint the dots for any trailing dirty paths
        // Trailing events collected mid-refresh: hand them to the reconciler
        // (it runs after `isRefreshing` drops on return).
        scheduleReconcile()
    }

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
        /// Direct files — refreshes `fileCache` for free (the outline follows
        /// without extra I/O) and feeds the File-types diff (M4).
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

    /// Blocking single-directory read — runs on a detached task. Mirrors the
    /// scanner's child rules (`DirectoryScanner.process`): skipped paths, foreign
    /// mount points and the scan's other seeds are not counted as children, or
    /// the diff would keep "discovering" subtrees the scan deliberately excluded
    /// (Data firmlink…). `known` are the sub-folders the tree has.
    nonisolated private static func snapshotDirectory(
        path: String, known: [String], skipPaths: Set<String>, seedPaths: Set<String>,
        hardlinkAware: Bool, reader: DirectoryReader
    ) -> DirSnapshot {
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
            for name in known where !snap.subdirNames.contains(name) && kindOnDisk(prefix + name) != nil {
                snap.subdirNames.insert(name)
            }
        }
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
        return await restatContents(of: node) == .applied
    }

    private enum ReadOutcome {
        case applied
        /// The folder couldn't be read to the end: what was learnt is applied,
        /// the rest is still unknown.
        case partial
        case refused
    }

    /// `restatDirectory`, for a caller that holds the structural operation.
    /// `removed` is a file just deleted from there: should the read fail, its
    /// own size still comes off.
    private func restatContents(of node: FSNode, removed: FileItem? = nil) async -> ReadOutcome {
        guard canModifyTree, node.isDirectory, let path = path(for: node) else { return .refused }
        // Same epoch/ancestor discipline as `rescanSubtree`: hold the (unowned)
        // parent chain strongly across the suspension, abort if the tree moved.
        let epoch = treeEpoch
        let ancestors = Self.retainedAncestors(of: node)
        defer { withExtendedLifetime(ancestors) {} }

        let seedPaths = Set(nodePaths.values)
        let skip = DirectoryScanner.recommendedSkipPaths(seedPaths: Array(seedPaths))
        let exact = countingMode == .exact
        let known = node.children.map(\.name)
        let reader = directoryReader
        let snap = await Task.detached(priority: .userInitiated) {
            DatalessPolicy.withoutDownloading {
                Self.snapshotDirectory(path: path, known: known, skipPaths: skip, seedPaths: seedPaths,
                                       hardlinkAware: exact, reader: reader)
            }
        }.value
        guard epoch == treeEpoch else { return .refused }
        // Vanished or unreadable: the parent's own event reconciles a removal;
        // nothing to apply here (and nothing to retry against).
        if snap.failed, removed == nil { return .applied }

        // The "old" side of the File-types diff must be captured before the
        // structural pass (it clears `fileCache`) and before the file deltas
        // (they move `directFileCount`, the listing's validity tag).
        let oldExt = extSnapshots[path] ?? cachedExtTable(of: node)

        if !snap.failed {
            if node.isUnreadable { // it was opened just now
                node.clearUnreadable()
                errorCount = max(0, errorCount - 1)
            }
            guard await reconcileSubfolders(of: node, at: path, with: snap.subdirNames, skipPaths: skip) else {
                return .refused // torn down mid-scan
            }
        }

        // Exact file deltas. Where the read fell short, only growth is proven:
        // a smaller figure may just be what the listing left out.
        let complete = !snap.failed && !snap.partial
        let booked = node.directTotals
        var delta = snap.files - booked
        if !complete, snap.failed || delta.shrinks {
            delta = removed.map { -SizeDelta($0).capped(at: booked) } ?? SizeDelta()
        }
        if !delta.isZero {
            node.adjustDirectFiles(by: delta)
            node.propagate(delta)
            noteAppliedPhysical(delta.physical)
            sortCache.removeAll() // sibling order may have changed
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
                extRows = ds.snapshotExtensions(limit: Self.typeRowLimit)
            }
        } else if !delta.isZero {
            var unexplained = delta
            if let removed {
                let known = SizeDelta(removed).capped(at: booked)
                scanner?.subtractExtensions([
                    ExtKey(fileName: removed.name):
                        ExtStat(logical: known.logical, physical: known.physical, count: known.count),
                ])
                extRows = scanner?.snapshotExtensions(limit: Self.typeRowLimit) ?? extRows
                unexplained = delta - (-known)
            }
            if !unexplained.isZero { typesDrifted = true }
        }
        if exact, snap.sawHardlinks { exactDrifted = true }

        if complete {
            if node.dominantExt != snap.dominantExt { node.updateDominantExt(snap.dominantExt) }
            storeExtSnapshot(snap.ext, for: path)
            // The snapshot *is* the fresh listing — the outline follows for free.
            var items = snap.items
            items.sort { $0.physical > $1.physical }
            if items.count > Self.maxFilesPerFolder {
                items.removeLast(items.count - Self.maxFilesPerFolder)
            }
            fileCache[ObjectIdentifier(node)] = FileListing(count: snap.files.count, items: items)
        } else {
            fileCache[ObjectIdentifier(node)] = nil // re-enumerate fresh next time
        }

        refreshTotals()
        bump()
        return snap.partial ? .partial : .applied
    }

    /// Structural half of a re-stat: make the sub-folders of `node` in the tree
    /// the ones that are on disk. Returns false when the tree was replaced while
    /// the new ones were being scanned.
    private func reconcileSubfolders(
        of node: FSNode, at path: String, with names: Set<String>, skipPaths: Set<String>
    ) async -> Bool {
        // Disappeared: subtract the subtree's aggregates and detach — the same
        // brick as user deletion, so navigation state is lifted to a survivor.
        // File-types: content gone from disk can't be re-walked, but a directory
        // past re-stats snapshotted (down to its last sub-folder) is fully known
        // — subtract its table exactly (the QA case: a watched download
        // vanishing). Anything else stays a marked drift.
        let exact = countingMode == .exact
        let prefix = path == "/" ? "/" : path + "/"
        let currentDirs = node.children
        let currentNames = Set(currentDirs.map(\.name))
        for child in currentDirs where !names.contains(child.name) {
            if let known = storedExtTable(ofSubtree: child, at: prefix + child.name) {
                scanner?.subtractExtensions(known)
                extRows = scanner?.snapshotExtensions(limit: Self.typeRowLimit) ?? extRows
            } else {
                typesDrifted = true
            }
            // Which files in there had other names can't be asked any more.
            if exact, child.fileCount.load(ordering: .relaxed) > 0,
               (scanner as? DirectoryScanner)?.sawHardlinks == true { exactDrifted = true }
            applyDirectoryRemoval(child)
        }
        // Appeared: attach fresh nodes and scan *only that new content*, all
        // under one parallel sub-scanner (multi-seed). Their extensions merge
        // exactly — nothing of it was ever booked before.
        let appeared = names.subtracting(currentNames).sorted()
        guard !appeared.isEmpty else { return true }
        let epoch = treeEpoch
        var seeds: [DirectoryScanner.Seed] = []
        for name in appeared {
            let child = FSNode(name: name, parent: node, isDirectory: true)
            node.appendChild(child)
            seeds.append(.init(path: prefix + name, node: child))
        }
        let sub = DirectoryScanner(root: node, seeds: seeds, skipPaths: skipPaths, exact: exact)
        activeSubScan = sub
        sub.start()
        await Task.detached(priority: .userInitiated) { sub.waitUntilFinished() }.value
        activeSubScan = nil
        guard epoch == treeEpoch else { return false }
        dirCount += sub.directoryCount
        var addedPhysical: Int64 = 0
        for seed in seeds {
            addedPhysical += seed.node.aggPhysical.load(ordering: .relaxed)
            errorCount += Self.census(of: seed.node).unreadable
        }
        noteAppliedPhysical(addedPhysical)
        if sub.sawHardlinks { exactDrifted = true } // deduplicated among themselves only
        if let ds = scanner as? DirectoryScanner {
            ds.mergeExtensions(sub.snapshotRawExtensions())
            extRows = ds.snapshotExtensions(limit: Self.typeRowLimit)
        }
        sortCache.removeAll() // the folder grew, and so did all those above it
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
    private func pruneExtSnapshots(under path: String) {
        let prefix = path == "/" ? "/" : path + "/"
        let doomed = extSnapshots.keys.filter { $0 == path || $0.hasPrefix(prefix) }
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

    /// Single point that keeps `selection` and the list's `selectedRowID` in
    /// lock-step — the list, breadcrumb and treemap always agree on the node.
    private func setSelection(_ node: FSNode?) {
        selection = node
        selectedRowID = node.map { .dir(ObjectIdentifier($0)) }
        selectedRowIDs = selectedRowID.map { [$0] } ?? []
    }

    func zoom(into node: FSNode) {
        guard node.isDirectory else { return }
        zoomRoot = node
        setSelection(node)
        zoomRequestID &+= 1
    }

    /// SPEC-10: the treemap camera settled over `node` — follow it in the
    /// breadcrumb/list without triggering a camera flight back (no request bump)
    /// and without hijacking the selection.
    func cameraDidFocus(_ node: FSNode) {
        guard node !== zoomRoot else { return }
        zoomRoot = node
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
        zoomRoot = node
        reveal(node) // sets selection, selectedRowID, revealTarget, expands ancestors
        zoomRequestID &+= 1
    }

    func zoomOut() {
        if let parent = zoomRoot?.parent {
            zoomRoot = parent
            setSelection(parent)
            revealTarget = parent // scroll the list to the newly focused node
            zoomRequestID &+= 1
        }
    }

    func resetZoom() {
        zoomRoot = root
        setSelection(root)
        zoomRequestID &+= 1
    }

    /// Whether zooming out is possible (drives the breadcrumb button + ⌘↑).
    var canZoomOut: Bool { zoomRoot?.parent != nil }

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
        let done = scanner.isFinished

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
        }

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
