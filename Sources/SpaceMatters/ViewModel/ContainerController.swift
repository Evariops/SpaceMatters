import Foundation
import Observation

/// Drives the container analysis mode: queries images/containers/volumes and (on
/// demand) per-image layers, and runs cleanup actions. Container queries are fast
/// CLI calls, so this loads quickly rather than streaming like a filesystem scan.
@MainActor
@Observable
final class ContainerController {
    enum State: Equatable {
        case idle, loading, ready
        /// The engine did not say what it holds; the message names the cause.
        case failed(String)
    }

    private(set) var state: State = .idle
    /// True once this engine has answered: a refresh works behind what is on
    /// screen rather than in place of it.
    private(set) var hasContent = false
    /// What the engine is being asked right now.
    private(set) var step: String?
    /// What it would not say, while it answered the rest.
    private(set) var problems: [String] = []
    private(set) var engineName = ""
    private(set) var df: [CDFRow] = []
    private(set) var images: [CImage] = []
    private(set) var containers: [CContainer] = []
    private(set) var volumes: [CVolume] = []
    private(set) var machineDisk: CMachineDisk?
    /// Host bytes the last trim actually returned, measured by re-`stat`ing the
    /// image. Never taken from `fstrim`'s own output — see `trimMachineDisk`.
    private(set) var lastTrimFreed: Int64?

    /// Failure of the last cleanup action (timeout, engine refusal…), surfaced
    /// as an alert — a prune that dies silently looks like a button that does
    /// nothing.
    private(set) var actionError: String?
    /// Label of the cleanup action currently running; disables the others. It
    /// outlives the screen: going Home neither stops an action nor forgets it.
    private(set) var runningAction: String?
    /// The engine it runs on — not always the one on screen by now.
    private(set) var runningEngine = ""
    /// The user asked it to stop, and the tool has not ended yet.
    private(set) var isStoppingAction = false
    /// How the last action ended, when it did not fail.
    private(set) var lastOutcome: String?

    var expandedImages: Set<String> = []
    /// Image groups the user has opened. Collapsed by default: the point of
    /// grouping is that forty rebuilds of one tag arrive as one line.
    var expandedGroups: Set<String> = []

    enum Layers: Equatable {
        case loading
        case loaded([CLayer])
        case failed(String)
    }
    private(set) var layerCache: [String: Layers] = [:]

    /// Images collapsed onto the identity they resolve to, largest first.
    ///
    /// The engine's own ordering is one row per image, which on a machine that
    /// rebuilds the same handful of tags is hundreds of indistinguishable lines.
    /// Grouping restores the question the view is meant to answer: which *tag*
    /// is holding the space.
    var imageGroups: [CImageGroup] {
        let grouped = Dictionary(grouping: images, by: \.name)
        return grouped
            .map { CImageGroup(name: $0.key, images: $0.value.sorted { lhs, rhs in
                // Newest first inside a group: the current build is the one the
                // user is looking for, its predecessors trail behind it.
                (lhs.created ?? .distantPast) > (rhs.created ?? .distantPast)
            }) }
            .sorted { $0.size > $1.size }
    }

    private var engine: ContainerEngine?
    /// Superseded-load guard (same pattern as the Kubernetes and Cleanup modes):
    /// a slow stale snapshot must never overwrite a newer engine's data.
    @ObservationIgnored private var loadID = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var layerTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var action: Task<Void, Never>?
    /// Whether the mode is on screen: an action that ends after the user left has
    /// nothing to refresh.
    @ObservationIgnored private var isOpen = false

    var imagesRow: CDFRow? { df.first { $0.type.lowercased().contains("image") } }
    var containersRow: CDFRow? { df.first { $0.type.lowercased().contains("container") } }
    var volumesRow: CDFRow? { df.first { $0.type.lowercased().contains("volume") } }

    /// One action at a time, and only on a list that is up to date: what a
    /// confirmation names has to be what the engine still holds.
    var canAct: Bool { runningAction == nil && state == .ready }
    var canRefresh: Bool { runningAction == nil && state != .loading }

    func load(engine: ContainerEngine) {
        self.engine = engine
        isOpen = true
        engineName = engine.displayName
        hasContent = false
        df = []; images = []; containers = []; volumes = []
        machineDisk = nil; lastTrimFreed = nil
        expandedImages = []; expandedGroups = []; layerCache = [:]
        reload()
    }

    /// Ask again, behind what is on screen: it stays, open rows included, until
    /// the new answer replaces it.
    func refresh() {
        guard engine != nil, canRefresh else { return }
        lastOutcome = nil
        reload()
    }

    /// Give up on a load that takes too long. What was there before stays.
    func cancelLoad() {
        guard state == .loading else { return }
        endLoad()
        if hasContent {
            state = .ready
            problems = ["Stopped before \(engineName) had answered — these are the previous figures."]
        } else {
            state = .failed("Stopped before \(engineName) had answered.")
        }
    }

    /// Leaving the mode: a load has nobody left to answer. An action the user
    /// confirmed goes on, and what became of it is told on the way back — unless
    /// it was already on screen.
    func stop() {
        isOpen = false
        endLoad()
        layerTasks.values.forEach { $0.cancel() }
        layerTasks = [:]
        if runningAction == nil { lastOutcome = nil }
        state = .idle
    }

    private func endLoad() {
        loadID += 1
        loadTask?.cancel()
        loadTask = nil
        step = nil
    }

    @discardableResult
    private func reload() -> Task<Void, Never>? {
        guard let engine else { return nil }
        endLoad()
        let id = loadID
        state = .loading
        problems = []
        let task = Task { await self.fetch(engine, id: id) }
        loadTask = task
        return task
    }

    private func fetch(_ engine: ContainerEngine, id: Int) async {
        do {
            let snapshot = try await ContainerQueries.fetchAll(engine) { [weak self] step in
                await self?.report(step, id: id)
            }
            guard id == loadID else { return } // superseded (engine switched / mode left)
            df = snapshot.df
            images = snapshot.images.sorted { $0.size > $1.size }
            containers = snapshot.containers.sorted { $0.size > $1.size }
            volumes = snapshot.volumes.sorted { $0.size > $1.size }
            machineDisk = snapshot.machineDisk
            problems = snapshot.problems
            hasContent = true
            state = .ready
        } catch {
            guard id == loadID else { return }
            if hasContent {
                problems = ["Could not refresh — \(VMProbe.reason(error)). These are the previous figures."]
                state = .ready
            } else {
                state = .failed(VMProbe.reason(error))
            }
        }
        step = nil
    }

    private func report(_ step: String, id: Int) {
        if id == loadID { self.step = step }
    }

    // MARK: Layers (lazy)

    func toggle(_ image: CImage) {
        if expandedImages.contains(image.id) {
            expandedImages.remove(image.id)
        } else {
            expandedImages.insert(image.id)
            loadLayersIfNeeded(image)
        }
    }

    func toggle(group: CImageGroup) {
        if expandedGroups.contains(group.id) {
            expandedGroups.remove(group.id)
        } else {
            expandedGroups.insert(group.id)
        }
    }

    func layers(for image: CImage) -> Layers { layerCache[image.id] ?? .loading }

    /// Also what "Try Again" calls: a failure is remembered to be shown, never as
    /// an answer.
    func loadLayersIfNeeded(_ image: CImage) {
        guard let engine else { return }
        switch layerCache[image.id] {
        case .loading, .loaded: return
        case .failed, nil: break
        }
        layerCache[image.id] = .loading
        layerTasks[image.id] = Task {
            let layers: Layers
            do {
                layers = .loaded(try await ContainerQueries.history(engine, imageID: image.id))
            } catch {
                layers = .failed(VMProbe.reason(error))
            }
            guard !Task.isCancelled, layerCache[image.id] == .loading else { return }
            layerCache[image.id] = layers
            layerTasks[image.id] = nil
        }
    }

    // MARK: Cleanup actions
    //
    // All destructive, so none is fire-and-forget: they run with a long deadline
    // (a prune can walk tens of GB — the default 20 s would SIGKILL it mid-way)
    // and any failure or timeout surfaces in `actionError`.

    /// No `-f`: a forced `rmi` also stops and deletes the containers using the
    /// image. If it's in use the engine refuses and the refusal is shown as-is.
    func removeImage(_ image: CImage) { run("Remove image", ["rmi", image.id]) }
    /// All three prunes are scoped to what nothing references — that is the
    /// engine's own definition of an unused image, container or volume, and the
    /// one the "Reclaim unused" buttons promise. `-a` is what makes the images
    /// case match it: without it the engine removes only *dangling* images and
    /// leaves every tagged-but-unreferenced one behind, which would clear a
    /// fraction of the reclaimable figure shown on the card.
    func pruneImages() { run("Reclaim unused images", ["image", "prune", "-a", "-f"]) }
    func pruneContainers() { run("Reclaim stopped containers", ["container", "prune", "-f"]) }
    /// Docker's `volume prune` spares named volumes unless told `--all`, which
    /// would leave the card's reclaimable figure where it was. Podman's has no
    /// such distinction, and no such flag.
    func pruneVolumes() {
        run("Reclaim unused volumes", ["volume", "prune"] + (engine?.kind == .docker ? ["--all"] : []) + ["-f"])
    }

    /// Return the guest's free blocks to the host, shrinking the machine's
    /// sparse disk image.
    ///
    /// This is the step that makes every prune above visible on the Mac. Podman
    /// frees space *inside* the VM; the host file keeps the blocks until the
    /// guest filesystem discards them, and Fedora CoreOS only does that on a
    /// weekly timer. Running `fstrim` on demand collapses that week to now.
    ///
    /// Reads as a nothing-happened when run on its own after a fresh trim, and
    /// that is correct: there is nothing to give back until something inside has
    /// been deleted. Prune first, then trim.
    ///
    /// The freed figure is measured, never reported. `fstrim` prints the size of
    /// the free extents it walked, which on a mostly-empty filesystem is close
    /// to the whole disk — it read "39.5 GiB trimmed" for 2.06 GB actually
    /// returned in testing. Only the before/after `st_blocks` of the image is
    /// the truth.
    func trimMachineDisk() {
        guard let engine, engine.kind == .podman, let disk = machineDisk else { return }
        // `/` and `/var` are the same XFS filesystem on a CoreOS machine;
        // trimming one covers both.
        perform("Reclaim host disk", ["machine", "ssh", disk.machine, "sudo", "fstrim", "/var"]) { [weak self] in
            // Asks the podman CLI again, whether or not the screen is still open.
            guard let after = try? await ContainerQueries.machineDisk(engine) else { return nil }
            let freed = max(0, disk.onDisk - after.onDisk)
            self?.lastTrimFreed = freed
            return freed > 0 ? "\(Format.bytes(freed)) returned to the Mac" : "nothing to give back yet"
        }
    }

    func clearActionError() { actionError = nil }

    /// End the running action. What the engine already removed stays removed.
    func stopAction() {
        guard runningAction != nil else { return }
        isStoppingAction = true
        action?.cancel()
    }

    func dismissOutcome() { lastOutcome = nil }

    private func run(_ label: String, _ args: [String]) {
        let before = heldBytes, target = engine?.id
        perform(label, args) { [weak self] in
            guard let self, self.engine?.id == target,
                  let before, let after = self.heldBytes, before > after else { return nil }
            return "\(Format.bytes(before - after)) freed inside \(self.engineName)"
        }
    }

    /// Everything the engine says it stores. Nil when it did not say.
    private var heldBytes: Int64? { df.isEmpty ? nil : df.reduce(0) { $0 + $1.size } }

    /// `measure` runs once the lists are up to date again, and says what the
    /// action achieved. Until then the action still counts as running: the rows it
    /// removed are on screen, and a second one would act on them.
    private func perform(_ label: String, _ args: [String], measure: @escaping @MainActor () async -> String?) {
        guard let engine, canAct else { return }
        // The screen may show the other engine by the time this ends.
        func named(_ text: String) -> String {
            isOpen && self.engine?.id == engine.id ? text : "\(engine.displayName) — \(text)"
        }
        runningAction = label
        isStoppingAction = false
        runningEngine = engine.displayName
        actionError = nil
        lastOutcome = nil
        // A prune frees guest space and leaves the host image untouched, so the
        // previous trim's figure would now be describing a stale state.
        lastTrimFreed = nil
        action = Task {
            let result = await ProcessRunner.run(engine.executable, args, timeout: 600)
            // Read now: the rest of the way is not something to stop.
            let stopped = Task.isCancelled
            if stopped {
                lastOutcome = named("\(label): stopped — what was already removed stays removed")
            } else if !result.ok {
                actionError = named("\(label) failed: \(result.diagnostic)")
            }
            if isOpen, self.engine?.id == engine.id { await reload()?.value }
            if !stopped, result.ok {
                let achieved = await measure()
                lastOutcome = named("\(label): \(achieved ?? "done")")
            }
            runningAction = nil
            action = nil
        }
    }

    // MARK: What a prune takes

    /// The names a confirmation shows: the first ten, then how many more there
    /// are. `total` is the engine's own count, for when it named fewer.
    static func listed(_ names: [String], total: Int, limit: Int = 10) -> String {
        guard !names.isEmpty else { return "" }
        let more = max(total, names.count) - min(names.count, limit)
        return names.prefix(limit).joined(separator: "\n") + (more > 0 ? "\nand \(more) more" : "")
    }

    /// Nothing references these: what a prune of each kind removes.
    var unusedVolumes: [CVolume] { volumes.filter { !$0.inUse } }
    var stoppedContainers: [CContainer] { containers.filter { !$0.running } }
}
