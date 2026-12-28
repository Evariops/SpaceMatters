import Foundation
import Observation
import Synchronization

/// Top-level router for the app's analysis **modes**. Each mode owns its own
/// engine + controller + result view; the splash discovers targets across all
/// modes. Filesystem (local disks, folders, VM filesystems) uses `ScanController`
/// + the treemap; Containers uses `ContainerController` + its own view.
@MainActor
@Observable
final class AppModel {
    enum Route: Equatable { case splash, filesystem, containers, kubernetes, cleanup }
    private(set) var route: Route = .splash

    let filesystem = ScanController()
    let containers = ContainerController()
    let kubernetes = KubernetesController()
    let cleanup = CleanupController()
    /// What the splash lists. Kept here so that going back to it shows it at once.
    let sources = SourceList()
    let assistant = AssistantSetup()

    func showSplash() {
        filesystem.goHome()
        containers.stop()
        kubernetes.stop()
        cleanup.stop()
        route = .splash
    }

    /// The Home command: nothing to leave when already there.
    func goHome() {
        if route != .splash { showSplash() }
    }

    /// `--open <path>`: scan a folder straight from the GUI launch (handy for a
    /// "reveal in / open with SpaceMatters" flow, and for driving the app in tests).
    @ObservationIgnored private var didHandleLaunch = false
    func handleLaunchArgumentsOnce() {
        guard !didHandleLaunch else { return }
        didHandleLaunch = true
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--open"), idx + 1 < args.count else { return }
        let path = args[idx + 1]
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            // A typo'd path must not "succeed" as an empty scan — say so and
            // stay on the splash.
            FileHandle.standardError.write(Data("error: --open path is not a directory: \(path)\n".utf8))
            return
        }
        route = .filesystem
        filesystem.scan(url: URL(fileURLWithPath: path))
    }

    // MARK: Asking again

    /// One command for every mode, under the name its toolbar gives it.
    var refreshTitle: String { route == .filesystem ? "Rescan" : "Refresh" }

    var canRefresh: Bool {
        switch route {
        case .splash: return !sources.isSearching
        case .filesystem: return filesystem.root != nil && !filesystem.isScanning
        case .containers: return containers.canRefresh
        case .kubernetes: return kubernetes.state != .loading
        case .cleanup: return cleanup.progress == nil
        }
    }

    func refresh() {
        guard canRefresh else { return }
        switch route {
        case .splash: sources.refresh()
        case .filesystem: filesystem.rescan()
        case .containers: containers.refresh()
        case .kubernetes: kubernetes.refresh()
        case .cleanup: cleanup.refresh()
        }
    }

    // MARK: Quitting

    /// What is being deleted right now, wherever the user has gone since they
    /// confirmed it. Nil when nothing is.
    var deletionUnderWay: String? {
        if let progress = cleanup.progress {
            return "SpaceMatters is cleaning \(progress.name) (\(progress.rank) of \(progress.count))."
        }
        if let action = containers.runningAction { return "\(containers.runningEngine) is still working: \(action)." }
        if let removal = filesystem.removal {
            let rank = removal.count > 1 ? " (\(removal.rank) of \(removal.count))" : ""
            return removal.permanently ? "“\(removal.name)” is being deleted\(rank)."
                : "“\(removal.name)” is being moved to the Trash\(rank)."
        }
        if filesystem.isRemoving { return "Files are still being deleted." }
        return nil
    }

    /// Before quitting: end what can be ended between two items, and give the rest
    /// a moment to finish the one it is on.
    func windUp(within seconds: TimeInterval = 5) async {
        cleanup.stopCleaning()
        containers.stopAction()
        filesystem.stopRemoval()
        var turnsLeft = Int(seconds / 0.05)
        while deletionUnderWay != nil, turnsLeft > 0 {
            turnsLeft -= 1
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Filesystem mode

    func scan(volumes: [Volume]) {
        route = .filesystem
        filesystem.scan(volumes: volumes)
    }

    func scanVMFilesystem(_ machine: VMMachine) {
        route = .filesystem
        filesystem.scanVM(machine: machine, scope: .full)
    }

    /// Scan only the VM's image/container storage (GraphRoot) — the subtree a dev
    /// usually cares about when a Podman/Colima VM has grown large.
    func scanVMContainers(_ machine: VMMachine) {
        route = .filesystem
        filesystem.scanVM(machine: machine, scope: .containers)
    }

    func openFolder() {
        filesystem.chooseFolderAndScan()
        if filesystem.root != nil { route = .filesystem }
    }

    /// SPEC-14 phase 0: hand the current view to an assistant of the user's
    /// choosing via the clipboard — no MCP install, no network, no API key.
    /// Filesystem mode only for now; the container/K8s/cleanup views have their
    /// own shapes and no digest yet.
    var canCopyBriefing: Bool { route == .filesystem && filesystem.root != nil }

    /// Returns whether there was something to copy, once it is on the pasteboard.
    @discardableResult
    func copyBriefing() async -> Bool {
        guard canCopyBriefing else { return false }
        return await filesystem.copyLLMBriefing()
    }

    /// Scan an arbitrary host over SSH (streamed `find`, read-only) — SPEC-06.
    func scanRemote(_ target: SSHTarget) {
        route = .filesystem
        filesystem.scanRemote(target)
    }

    // MARK: Container mode

    func analyzeContainers(_ engine: ContainerEngine) {
        route = .containers
        containers.load(engine: engine)
    }

    // MARK: Kubernetes mode

    func analyzeKubernetes(context: String) {
        route = .kubernetes
        kubernetes.load(context: context)
    }

    // MARK: Cleanup mode (Low-Hanging Fruits)

    func analyzeCleanup() {
        route = .cleanup
        cleanup.load()
    }
}

/// What there is to analyse: the disks, and whatever else holds storage on this
/// Mac — machines, container engines, clusters.
///
/// Every tool and every disk is asked at the same time, off the main thread, and
/// answers for itself: a runtime that hangs or a share whose server is gone costs
/// the others nothing. What was found stays listed while it is asked again.
@MainActor
@Observable
final class SourceList {
    enum Kind: CaseIterable {
        case volumes, machines, engines, contexts

        var label: String {
            switch self {
            case .volumes: "disks"
            case .machines: "virtual machines"
            case .engines: "container engines"
            case .contexts: "Kubernetes contexts"
            }
        }
    }

    /// How each kind is found. Injectable: a test has neither a VM nor a share
    /// that stopped answering.
    struct Probes: Sendable {
        /// The mount points, then one at a time what each volume says of itself —
        /// nil for one that is not to be listed. Both may block.
        var mountPoints: @Sendable () -> [URL] = { Volume.mountPoints() }
        var volume: @Sendable (URL) -> Volume? = { Volume.read($0) }
        var machines: @Sendable () async -> Found<VMMachine> = { await VMProbe.detect() }
        var engines: @Sendable () async -> Found<ContainerEngine> = { await ContainerProbe.detect() }
        var contexts: @Sendable () async -> Found<K8sContext> = { await K8sProbe.contexts() }
    }

    private(set) var volumes: [Volume] = []
    private(set) var machines: [VMMachine] = []
    private(set) var engines: [ContainerEngine] = []
    private(set) var contexts: [K8sContext] = []
    /// The kinds that have something to show, in the order they were first found:
    /// what is on screen never moves to make room for a late answer.
    private(set) var found: [Kind] = []
    private(set) var searching: Set<Kind> = []
    private var trouble: [Kind: [String]] = [:]

    var isSearching: Bool { !searching.isEmpty }
    var searchedFor: String { Kind.allCases.filter(searching.contains).map(\.label).joined(separator: ", ") }
    /// What is installed or mounted, and did not answer.
    var problems: [String] { Kind.allCases.flatMap { trouble[$0] ?? [] } }

    /// Asked for again while they were being looked for: a disk plugged in during
    /// the search may have come too late for it.
    @ObservationIgnored private var askedAgain: Set<Kind> = []
    /// Volumes with a question still open, some for as long as the kernel waits on
    /// their server. None gets a second one meanwhile.
    @ObservationIgnored private let openQuestions = OpenQuestions()
    @ObservationIgnored private let probes: Probes
    @ObservationIgnored private let patience: TimeInterval

    /// `patience` is how long one volume may take to describe itself.
    init(probes: Probes = Probes(), patience: TimeInterval = 3) {
        self.probes = probes
        self.patience = patience
    }

    func refresh() {
        refreshVolumes()
        let probes = self.probes
        look(for: .machines, into: \.machines) { await probes.machines() }
        look(for: .engines, into: \.engines) { await probes.engines() }
        look(for: .contexts, into: \.contexts) { await probes.contexts() }
    }

    func refreshVolumes() {
        look(for: .volumes, into: \.volumes) { [weak self] in await self?.survey() ?? Found() }
    }

    private func look<Item>(for kind: Kind, into list: ReferenceWritableKeyPath<SourceList, [Item]>,
                            _ probe: @escaping () async -> Found<Item>) {
        guard searching.insert(kind).inserted else {
            askedAgain.insert(kind)
            return
        }
        Task {
            var answer = await probe()
            while askedAgain.remove(kind) != nil { answer = await probe() }
            self[keyPath: list] = answer.items
            trouble[kind] = answer.problems
            if answer.items.isEmpty {
                found.removeAll { $0 == kind }
            } else if !found.contains(kind) {
                found.append(kind)
            }
            searching.remove(kind)
        }
    }

    /// Ask every volume at once. One that says nothing keeps the card it had, with
    /// the figures it last gave, and is named.
    private func survey() async -> Found<Volume> {
        let (probes, patience, openQuestions) = (probes, patience, openQuestions)
        let known = Dictionary(volumes.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        guard let urls = await OwnThread.run("volumes", within: patience, probes.mountPoints) else {
            return Found(items: volumes, problems: ["macOS did not list the disks — one of them may be stuck"])
        }
        var listed: [URL: Volume] = [:]
        var silent: [URL] = []
        await withTaskGroup(of: (URL, Volume??).self) { group in
            for url in urls {
                group.addTask {
                    guard openQuestions.open(url) else { return (url, nil) }
                    return (url, await OwnThread.run("volumes", within: patience) {
                        defer { openQuestions.close(url) }
                        return probes.volume(url)
                    })
                }
            }
            for await (url, answer) in group {
                switch answer {
                case .some(let volume): listed[url] = volume
                case nil:
                    silent.append(url)
                    listed[url] = known[url]
                }
                // The first time there is nothing to look at meanwhile.
                if known.isEmpty { volumes = Volume.inOrder(Array(listed.values)) }
            }
        }
        let problems = urls.filter(silent.contains).map { url in
            "“\(known[url]?.name ?? url.lastPathComponent)” is not answering"
                + (known[url] == nil ? "" : " — its figures are the last it gave")
        }
        return Found(items: Volume.inOrder(Array(listed.values)), problems: problems)
    }

    private final class OpenQuestions: Sendable {
        private let urls = Mutex<Set<URL>>([])
        /// False when it has one already.
        func open(_ url: URL) -> Bool { urls.withLock { $0.insert(url).inserted } }
        func close(_ url: URL) { urls.withLock { _ = $0.remove(url) } }
    }
}
