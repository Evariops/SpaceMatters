import Foundation

/// The real [TUIHost](x-source-tag://TUIHost): the terminal UI driving the very
/// same controllers as the window.
///
/// `--tui` deliberately does not reimplement scanning, deleting or the cleanup
/// pass. It borrows `ScanController` and `CleanupController` whole, so a fix or
/// a guard added for the GUI holds in the terminal too — the alternative, a
/// second implementation of tree surgery, is how the two views would quietly
/// drift apart on the one operation that cannot be taken back.
///
/// Those controllers are `@MainActor`. The frame loop therefore runs on a
/// thread of its own while the main thread runs its run loop (see
/// [TUI](x-source-tag://TUI)): every call here hops onto the main actor, and
/// the long ones (delete, clean, probe) run as a *job* — started, named in the
/// header, and collected when it lands, so the list keeps drawing and the
/// terminal keeps answering keys while a 30 GiB folder goes to the Trash.
final class AppTUIHost: TUIHost {

    private let scan: ScanController
    private let cleanupController: CleanupController

    /// Job label and pending note, written by the main actor and read by the
    /// frame loop — the only two fields crossing threads, hence the lock.
    private let lock = NSLock()
    private var jobLabel: String?
    private var note: String?
    private var sourcesValue = TUISources()
    private var tables: [String: TUITable] = [:]
    private var tablesInFlight: Set<String> = []

    init(scan: ScanController, cleanup: CleanupController) {
        self.scan = scan
        self.cleanupController = cleanup
    }

    // MARK: Sampling

    var status: TUIStatus {
        var (status, removal) = onMain { [scan] in
            var s = TUIStatus()
            switch scan.phase {
            case .idle: s.phase = .idle
            case .scanning: s.phase = .scanning
            case .finished: s.phase = .ready
            case .cancelled: s.phase = .cancelled
            case .failed: s.phase = .failed
            }
            s.rootName = scan.rootName
            s.rootPath = scan.rootPath
            s.onDisk = scan.totalPhysical
            s.elapsed = scan.elapsed
            s.treeVersion = scan.version
            s.files = scan.fileCount
            s.folders = scan.dirCount
            s.skipped = scan.errorCount
            s.types = scan.extRows
            s.isHostScan = scan.isHostScan
            s.canDelete = scan.isHostScan && scan.phase != .scanning
            s.failure = scan.failureMessage
            return (s, scan.removal)
        }
        lock.lock()
        status.busy = jobLabel
        lock.unlock()
        if let removal, removal.total > 0, status.busy != nil {
            status.busy = "Deleting \(TextCell.sanitize(removal.name)) — "
                + "\(Format.count(removal.done)) of \(Format.count(removal.total)) items"
        }
        // A job is tree surgery as often as not; nothing else may start one
        // while it runs.
        if status.busy != nil { status.canDelete = false }
        return status
    }

    var root: FSNode? { onMain { [scan] in scan.root } }

    var sources: TUISources {
        lock.lock(); defer { lock.unlock() }
        return sourcesValue
    }

    var cleanup: TUICleanupState {
        onMain { [cleanupController] in
            var state = TUICleanupState()
            switch cleanupController.state {
            case .idle: state.phase = .idle
            case .sizing: state.phase = .sizing
            case .ready: state.phase = .ready
            case .cleaning: state.phase = .cleaning
            }
            state.rows = cleanupController.rows.map { row in
                let size: TUICleanupRow.Size
                switch row.size {
                case .searching: size = .searching
                case .pending: size = .pending
                case .sized(let bytes): size = .sized(bytes)
                case .denied: size = .denied
                case .blocked(let reason): size = .blocked(reason)
                }
                return TUICleanupRow(id: row.id, name: row.item.name, category: row.item.category,
                                     note: row.item.note, paths: row.item.paths, nativeLabel: row.nativeLabel,
                                     regenerable: row.item.regenerable, size: size,
                                     selected: row.selected)
            }
            state.lastFreed = cleanupController.lastFreed
            state.lastFailures = cleanupController.lastFailures
            state.lastRefused = cleanupController.lastRefused
            state.issues = (cleanupController.outcome?.targets ?? []).flatMap { target in
                target.problems.map { "\(target.name) — \($0)" }
            }
            state.waitsFor = cleanupController.cleanWaitsFor
            if let progress = cleanupController.progress {
                state.progress = "\(progress.name) — \(progress.rank) of \(progress.count)"
                state.isStopping = progress.isStopping
            }
            return state
        }
    }

    func takeNote() -> String? {
        lock.lock(); defer { lock.unlock() }
        defer { note = nil }
        return note
    }

    // MARK: Scans

    func reloadSources() {
        startJob("Looking for disks, machines and clusters…") { [weak self] in
            // Side by side, off the main actor, as the splash does: a runtime that
            // hangs delays nothing but itself.
            async let volumes = OwnThread.run("volumes", within: 10) { Volume.mounted() }
            async let machines = VMProbe.detect()
            async let contexts = K8sProbe.contexts()
            async let engines = ContainerProbe.detect()
            let answers = await (machines, contexts, engines)
            let disks = await volumes
            let found = TUISources(
                volumes: disks ?? [], machines: answers.0.items, contexts: answers.1.items, engines: answers.2.items,
                problems: (disks == nil ? ["the disks could not be listed: one of them is not answering"] : [])
                    + answers.0.problems + answers.1.problems + answers.2.problems,
                loaded: true)
            self?.withLock { $0.sourcesValue = found }
            return nil
        }
    }

    func start(_ source: TUISource) {
        switch source {
        case .volume(let volume):
            onMain { [scan] in scan.scan(volumes: [volume]) }
        case .path(let path):
            onMain { [scan] in scan.scan(url: URL(fileURLWithPath: path)) }
        case .vm(let machine, let scope):
            onMain { [scan] in scan.scanVM(machine: machine, scope: scope) }
        case .cleanup:
            loadCleanup()
        case .kubernetes(let context):
            loadTable(.kubernetes(context: context))
        case .containers(let id):
            loadTable(.containers(engineID: id))
        }
    }

    func goHome() { onMain { [scan] in scan.goHome() } }
    func rescanAll() { onMain { [scan] in scan.rescan() } }
    func cancelScan() { onMain { [scan] in scan.cancel() } }

    func rescan(_ path: String) {
        let name = TextCell.sanitize(URL(fileURLWithPath: path).lastPathComponent)
        startJob("Re-reading \(name)…") { [scan] in
            // Twice: the live refresh it waited for may have built that folder anew.
            for _ in 0..<2 {
                guard let node = Self.folder(at: path, in: scan) else { return "\(name) is no longer in the scan" }
                if await scan.invalidate(subtree: node) { return "Re-read \(name) from disk" }
            }
            return "Could not re-read \(name)"
        }
    }

    func files(in path: String) -> [TUIFile] {
        onMain { [scan] in
            guard let node = Self.folder(at: path, in: scan) else { return [] }
            return scan.filesIn(node).map {
                TUIFile(name: $0.name, bytes: $0.physical, apparent: $0.logical,
                        compressed: $0.compressed, dataless: $0.dataless)
            }
        }
    }

    /// The folder now standing at `path`. Every node the terminal shows was read
    /// on an earlier frame, and the live watcher may have dropped or replaced it
    /// since. Looked up from the root down, and used before the main actor does
    /// anything else, it is in the tree.
    ///
    /// The lookup follows symbolic links on the disk, so its answer is checked:
    /// a folder replaced by a link must not stand for the one it points to.
    @MainActor
    private static func folder(at path: String, in scan: ScanController) -> FSNode? {
        guard let node = scan.node(at: path), scan.path(for: node) == path else { return nil }
        return node
    }

    // MARK: Destructive

    func deletion(of target: TUITarget) -> ScanController.DeletionTarget? {
        onMain { [scan] in
            switch target {
            case .folder(_, let path):
                return Self.folder(at: path, in: scan).flatMap { scan.deletionTarget(directory: $0) }
            case .file(let file, let folder):
                let item = ScanController.FileItem(name: file.name, logical: file.apparent,
                                                   physical: file.bytes, compressed: file.compressed,
                                                   dataless: file.dataless)
                return Self.folder(at: folder, in: scan).flatMap { scan.deletionTarget(file: item, parent: $0) }
            }
        }
    }

    /// The controller resolves the path again, journals and says what happened:
    /// all this adds is the label and the last line.
    func delete(_ target: ScanController.DeletionTarget, permanently: Bool) {
        let name = TextCell.sanitize(target.name)
        startJob("\(permanently ? "Deleting" : "Moving") \(name)…") { [scan] in
            switch await scan.remove(target, permanently: permanently, origin: .terminal) {
            case .removed:
                return "\(permanently ? "Deleted" : "Moved to Trash") — \(name) (\(Format.bytes(target.bytes)))"
            case .refused(let reason), .failed(let reason):
                return reason
            }
        }
    }

    func copyBriefing() {
        Task { @MainActor [weak self, scan] in
            let copied = await scan.copyLLMBriefing()
            self?.withLock { $0.note = copied ? "Briefing copied — paste it into any assistant" : "Nothing to copy yet" }
        }
    }

    func reveal(_ path: String) {
        onMain { [scan] in scan.revealInFinder(path) }
        withLock { $0.note = "Revealed in Finder" }
    }

    func open(_ path: String) {
        onMain { [scan] in scan.openItem(path) }
    }

    // MARK: Cleanup

    func loadCleanup() { onMain { [cleanupController] in cleanupController.refresh() } }
    func toggleCleanup(_ id: String) { onMain { [cleanupController] in cleanupController.toggle(id) } }
    func toggleAllCleanup() { onMain { [cleanupController] in cleanupController.toggleAll() } }

    func stopCleaning() { onMain { [cleanupController] in cleanupController.stopCleaning() } }

    func cleanSelected() {
        let state = cleanup
        let count = state.selected.count
        guard count > 0 else { return }
        let expected = Format.bytes(state.totalSelected)
        startJob("Emptying \(count) target\(count == 1 ? "" : "s") (\(expected))…") { [cleanupController] in
            await cleanupController.cleanSelected()
            let failures = cleanupController.lastFailures
            let refused = cleanupController.lastRefused
            let outcome = cleanupController.outcome ?? .init()
            let issues = outcome.targets.filter { !$0.problems.isEmpty }.count
            var text = "Freed \(Format.bytes(outcome.freed))"
            if !outcome.notReached.isEmpty { text += " before you stopped" }
            if failures > 0 { text += " · \(Format.plural(Int64(failures), "item")) could not be removed" }
            if refused > 0 { text += " · \(Format.plural(Int64(refused), "path")) refused by the safety check" }
            if issues > 0 { text += " · \(Format.plural(Int64(issues), "target")) reported a problem, see the end of the list" }
            return text
        }
    }

    // MARK: Tables

    func table(_ kind: TUITableKind) -> TUITable? {
        lock.lock(); defer { lock.unlock() }
        return tables[Self.key(kind)]
    }

    func loadTable(_ kind: TUITableKind) {
        let key = Self.key(kind)
        lock.lock()
        let already = tablesInFlight.contains(key)
        if !already { tablesInFlight.insert(key) }
        lock.unlock()
        guard !already else { return }

        let started = job(kind.loadingLabel) { [weak self] in
            let table = await TUITableBuilder.build(kind)
            self?.withLock {
                $0.tables[key] = table
                $0.tablesInFlight.remove(key)
            }
            return nil
        }
        // Not started: the key must not stay marked in flight, or this table
        // could never load again this session.
        if !started {
            withLock {
                $0.tablesInFlight.remove(key)
                $0.note = "Something is already running — press r once it is done"
            }
        }
    }

    private static func key(_ kind: TUITableKind) -> String {
        switch kind {
        case .kubernetes(let context): return "k8s:" + context
        case .containers(let id): return "containers:" + id
        }
    }

    // MARK: Jobs

    /// Run one long operation off the frame path. Only one at a time: these are
    /// tree surgery, disk walks and vendor commands — overlapping them is how a
    /// second `remove` lands on the tree the first one is rewriting.
    ///
    /// Returns `false` when another job holds the slot and this one did not
    /// start.
    @discardableResult
    private func job(_ label: String, _ body: @escaping @MainActor () async -> String?) -> Bool {
        lock.lock()
        guard jobLabel == nil else { lock.unlock(); return false }
        jobLabel = label
        lock.unlock()
        Task { @MainActor [weak self] in
            let outcome = await body()
            self?.withLock {
                $0.jobLabel = nil
                if let outcome { $0.note = outcome }
            }
        }
        return true
    }

    /// A job the user asked for by name: when the slot is taken, say so rather
    /// than drop it.
    private func startJob(_ label: String, _ body: @escaping @MainActor () async -> String?) {
        if !job(label, body) {
            withLock { $0.note = "Something is already running — try again once it is done" }
        }
    }

    private func withLock(_ body: (AppTUIHost) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(self)
    }

    /// Read or drive the controllers where they live. The frame loop owns its
    /// own thread, so blocking it here never stalls the main actor it waits on.
    private func onMain<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { body() } }
    }
}

private extension TUITableKind {
    var loadingLabel: String {
        switch self {
        case .kubernetes(let context): return "Querying \(context)…"
        case .containers: return "Querying the container engine…"
        }
    }
}

/// Turns the non-filesystem sources into the terminal's one table shape. Runs
/// off the main actor — every call here shells out to `kubectl` or `podman`.
enum TUITableBuilder {

    static func build(_ kind: TUITableKind) async -> TUITable {
        switch kind {
        case .kubernetes(let context): return await kubernetes(context: context)
        case .containers(let id): return await containers(engineID: id)
        }
    }

    /// The table of a source that would not answer: no rows, and the reason where
    /// the totals would be.
    private static func unanswered(_ title: String, _ reason: String) -> TUITable {
        var table = TUITable()
        table.title = title
        table.subtitle = reason
        table.footnote = "Nothing could be read — press r to ask again."
        return table
    }

    /// Said with the totals: the footnote, which has the reasons, only shows once
    /// the rows leave it room.
    private static func incomplete(_ problems: [String]) -> String { problems.isEmpty ? "" : " · incomplete" }

    private static func kubernetes(context: String) async -> TUITable {
        let volumes: K8sVolumes
        do {
            volumes = try await K8sVolumes.read(context: context)
        } catch {
            return unanswered("Kubernetes — \(context)", VMProbe.reason(error))
        }
        let pvcs = volumes.pvcs.sorted { $0.capacity > $1.capacity }

        let capacity = pvcs.reduce(0) { $0 + $1.capacity }
        let used = pvcs.compactMap(\.used).reduce(0, +)
        var table = TUITable()
        table.title = "Kubernetes — \(context)"
        table.subtitle = "\(pvcs.count) PVCs · \(Format.bytes(capacity)) provisioned · \(Format.bytes(used)) used"
            + incomplete(volumes.problems)
        table.columns = [
            .init(title: "capacity", width: 10, alignRight: true),
            .init(title: "used", width: 10, alignRight: true, priority: 1),
            .init(title: "class", width: 16, priority: 3),
            .init(title: "phase", width: 9, priority: 2),
            .init(title: "namespace/name", width: 0),
        ]
        table.rows = pvcs.map { pvc in
            TUITable.Row(
                cells: [Format.bytes(pvc.capacity),
                        pvc.used.map(Format.bytes) ?? "—",
                        pvc.storageClass,
                        pvc.phase,
                        pvc.id],
                fraction: pvc.usageFraction,
                dim: pvc.phase != "Bound")
        }
        let pvs = volumes.pvs.filter(\.reclaimable)
        var notes = volumes.problems
        if pvcs.isEmpty {
            notes.append("No PVC in this context.")
        } else if !pvs.isEmpty {
            let bytes = pvs.reduce(0) { $0 + $1.capacity }
            notes.append("\(pvs.count) released/available PVs — \(Format.bytes(bytes)) reclaimable")
        }
        table.footnote = notes.isEmpty ? nil : notes.joined(separator: " · ")
        return table
    }

    private static func containers(engineID: String) async -> TUITable {
        let found = await ContainerProbe.detect()
        guard let engine = found.items.first(where: { $0.id == engineID }) else {
            return unanswered("Containers", found.problems.first ?? "\(engineID) is not running")
        }
        let snapshot: ContainerQueries.Snapshot
        do {
            snapshot = try await ContainerQueries.fetchAll(engine)
        } catch {
            return unanswered("\(engine.displayName) — images, containers and volumes", VMProbe.reason(error))
        }
        var table = TUITable()
        let reclaimable = snapshot.df.reduce(0) { $0 + $1.reclaimable }
        table.title = "\(engine.displayName) — images, containers and volumes"
        table.subtitle = snapshot.df
            .map { "\($0.type) \(Format.bytes($0.size))" }
            .joined(separator: " · ")
            + (reclaimable > 0 ? " · \(Format.bytes(reclaimable)) reclaimable" : "")
            + incomplete(snapshot.problems)
        table.columns = [
            .init(title: "size", width: 10, alignRight: true),
            .init(title: "kind", width: 10, priority: 2),
            .init(title: "in use", width: 7, priority: 1),
            .init(title: "name", width: 0),
        ]

        let biggest = max(snapshot.images.map(\.size).max() ?? 0,
                          snapshot.volumes.map(\.size).max() ?? 0)
        func fraction(_ bytes: Int64) -> Double? { biggest > 0 ? Double(bytes) / Double(biggest) : nil }

        var rows: [TUITable.Row] = []
        for image in snapshot.images.sorted(by: { $0.size > $1.size }) {
            rows.append(.init(cells: [Format.bytes(image.size), image.dangling ? "image ⚠︎" : "image",
                                      image.inUse ? "yes" : "no", image.name],
                              fraction: fraction(image.size), dim: !image.inUse))
        }
        for volume in snapshot.volumes.sorted(by: { $0.size > $1.size }) {
            rows.append(.init(cells: [Format.bytes(volume.size), "volume", volume.inUse ? "yes" : "no", volume.name],
                              fraction: fraction(volume.size), dim: !volume.inUse))
        }
        for container in snapshot.containers.sorted(by: { $0.size > $1.size }) where container.size > 0 {
            rows.append(.init(cells: [Format.bytes(container.size), "container", container.running ? "yes" : "no",
                                      "\(container.name) (\(container.image))"],
                              fraction: fraction(container.size), dim: !container.running))
        }
        table.footnote = (snapshot.problems
            + ["Read-only here — pruning images stays in the app, where it names what it removes."])
            .joined(separator: " · ")
        return table
    }
}
