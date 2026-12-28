import Foundation
import Synchronization

/// Headless scan used for benchmarking / correctness checks:
///   SpaceMatters --scan /path [/more/paths ...]
///   SpaceMatters --volumes
/// Prints totals and timing, then exits. Lets the engine be validated without
/// bringing up the GUI.
enum HeadlessScan {
    /// Why `path` cannot be the root of a scan; `nil` when it can. A file would
    /// be scanned as a folder that cannot be opened: zero bytes, reported as a
    /// success here and as a missing Full Disk Access in the terminal.
    static func problem(withRoot path: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return "path does not exist: \(TextCell.visible(path))"
        }
        return isDirectory.boolValue ? nil : "not a folder: \(TextCell.visible(path))"
    }

    /// The command-line modes return an exit code and are done: they wait here for
    /// what the window awaits.
    private static func waiting<T>(for work: @escaping @Sendable () async -> T) -> T {
        let answer = Mutex<T?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let value = await work()
            answer.withLock { $0 = value }
            done.signal()
        }
        done.wait()
        guard let value = answer.withLock({ $0 }) else { fatalError("signalled without an answer") }
        return value
    }

    /// Same, when it can fail: the reason, ready to print.
    private static func asking<T>(_ work: @escaping @Sendable () async throws -> T) -> Result<T, ToolFailure> {
        waiting {
            do { return .success(try await work()) } catch {
                return .failure(error as? ToolFailure ?? ToolFailure(message: VMProbe.reason(error)))
            }
        }
    }

    /// What the tools would not say, beside the answer rather than in it.
    private static func warn(_ problems: [String]) {
        for problem in problems { FileHandle.standardError.write(Data("warning: \(TextCell.oneLine(problem))\n".utf8)) }
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        return 1
    }

    /// Returns a process exit code so scripts/CI can tell a bad invocation from a
    /// clean scan (a nonexistent path used to "succeed" with exit 0).
    @discardableResult
    static func run(paths: [String]) -> Int32 {
        guard !paths.isEmpty else { print(CommandLineRoute.usage); return 2 }
        for path in paths {
            if let problem = problem(withRoot: path) { return fail(problem) }
        }

        let root: FSNode
        var seeds: [DirectoryScanner.Seed] = []
        if paths.count == 1 {
            let url = URL(fileURLWithPath: paths[0])
            root = FSNode(name: url.lastPathComponent, parent: nil)
            seeds = [.init(path: url.path, node: root)]
        } else {
            root = FSNode(name: "\(paths.count) roots", parent: nil)
            var children: [FSNode] = []
            for p in paths {
                let node = FSNode(name: URL(fileURLWithPath: p).lastPathComponent, parent: root)
                children.append(node)
                seeds.append(.init(path: p, node: node))
            }
            root.finishScan(children: children, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        }

        let skip = DirectoryScanner.recommendedSkipPaths(seedPaths: seeds.map(\.path))
        let scanner = DirectoryScanner(root: root, seeds: seeds, skipPaths: skip)
        let start = Date()
        scanner.start()
        while !scanner.isFinished { usleep(20_000) }
        let elapsed = Date().timeIntervalSince(start)

        let logical = root.aggLogical.load(ordering: .relaxed)
        let physical = root.aggPhysical.load(ordering: .relaxed)
        let sparse = root.aggSparseExcess.load(ordering: .relaxed)
        let compressed = root.aggCompressedExcess.load(ordering: .relaxed)
        let files = root.fileCount.load(ordering: .relaxed)
        let dirs = scanner.dirCount.load(ordering: .relaxed)
        let errors = scanner.errorCount.load(ordering: .relaxed)

        print("roots:     \(paths.count)")
        print("files:     \(files)")
        print("dirs:      \(dirs)")
        print("on-disk:   \(physical) bytes  (\(Format.bytes(physical)))")
        print("apparent:  \(logical) bytes  (\(Format.bytes(logical)))")
        if sparse > 0 { print("sparse:    \(sparse) bytes not allocated  (\(Format.bytes(sparse)))") }
        if compressed > 0 { print("compressed:\(compressed) bytes saved  (\(Format.bytes(compressed)))") }
        print("errors:    \(errors)")
        print(String(format: "elapsed:   %.3f s  (%.0f files/s)", elapsed, Double(files) / max(elapsed, 0.001)))

        if paths.count > 1 {
            print("per root:")
            for child in root.children {
                print(String(format: "  %-24@ %12@",
                             TextCell.visible(child.name) as NSString,
                             Format.bytes(child.aggPhysical.load(ordering: .relaxed)) as NSString))
            }
        }

        let top = scanner.snapshotExtensions(limit: 8)
        if !top.isEmpty {
            print("top types:")
            for row in top {
                print(String(format: "  %-18@ %12@  (%@ files)", TextCell.visible(row.name) as NSString,
                             Format.bytes(row.physical) as NSString, Format.count(row.count) as NSString))
            }
        }
        return unreadableRoot(seeds)
    }

    /// The totals of a folder that would not open are zeros, not a result.
    private static func unreadableRoot(_ seeds: [DirectoryScanner.Seed]) -> Int32 {
        guard let locked = seeds.first(where: { $0.node.isUnreadable }) else { return 0 }
        return fail("could not read \(TextCell.visible(locked.path)) — permission denied?")
    }

    /// Scan a path and print the LLM briefing (SPEC-14 §3.7) on stdout — the same
    /// text `⌘⇧C` puts on the clipboard. Exists so the digest can be inspected and
    /// piped on a real tree without driving the GUI, and it is the entry point the
    /// MCP server (SPEC-14 phase 2) grows out of.
    @discardableResult
    static func runBriefing(path: String, maxNodes: Int) -> Int32 {
        if let problem = problem(withRoot: path) { return fail(problem) }
        let url = URL(fileURLWithPath: path)
        let root = FSNode(name: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent, parent: nil)
        let seeds = [DirectoryScanner.Seed(path: url.path, node: root)]
        let scanner = DirectoryScanner(root: root, seeds: seeds,
                                       skipPaths: DirectoryScanner.recommendedSkipPaths(seedPaths: [url.path]))
        let start = Date()
        scanner.start()
        while !scanner.isFinished { usleep(20_000) }

        let snapshot = TreeDigest.Snapshot(
            title: root.name,
            path: url.path,
            isWholeScan: true,
            onDisk: root.sizeOnDisk,
            apparent: root.sizeApparent,
            files: root.fileCount.load(ordering: .relaxed),
            folders: scanner.dirCount.load(ordering: .relaxed),
            skipped: scanner.errorCount.load(ordering: .relaxed),
            counting: .attribution,
            scanDate: Date(),
            elapsed: Date().timeIntervalSince(start),
            types: scanner.snapshotExtensions(limit: 15))
        print(TreeDigest.briefing(root: root, snapshot: snapshot, options: .init(maxNodes: maxNodes)))
        return unreadableRoot(seeds)
    }

    /// Headless VM scan that prints rising counts as the stream arrives — proves
    /// the find-over-SSH backend updates progressively, not in one blocking call.
    /// Returns an exit code (0 ok, 1 failure) so scripts can rely on it.
    @discardableResult
    static func runVM(runtime: String, scope: String) -> Int32 {
        let found = waiting { await VMProbe.detect() }
        warn(found.problems)
        let machines = found.items
        print("detected VMs:")
        for m in machines {
            print("  \(m.runtime.rawValue) \(m.name) — \(m.running ? "running" : "stopped"), disk \(Format.bytes(m.diskBytes))")
        }
        guard let machine = machines.first(where: { $0.runtime.rawValue.lowercased() == runtime.lowercased() }) else {
            return fail("no \(runtime) machine found")
        }
        guard machine.running else {
            return fail("\(machine.runtime.rawValue) is not running — cannot scan")
        }

        let vmScope: VMScope = (scope.lowercased() == "containers") ? .containers : .full
        let cmd: VMProbe.ScanCommand
        switch asking({ try await VMProbe.scanCommand(machine: machine, scope: vmScope) }) {
        case .success(let command): cmd = command
        case .failure(let failure): return fail("could not find the containers: \(TextCell.oneLine(failure.message))")
        }
        print("scanning \(machine.runtime.rawValue) (\(vmScope.rawValue)) root=\(cmd.rootPath)")

        let root = FSNode(name: machine.name, parent: nil)
        let scanner = CommandScanner(
            root: root, rootPath: cmd.rootPath, executable: cmd.executable, arguments: cmd.arguments,
            source: .vm("\(machine.runtime.rawValue) — \(vmScope.rawValue)"))
        let start = Date()
        scanner.start()

        var last: Int64 = -1
        while !scanner.isFinished {
            usleep(250_000)
            let files = root.fileCount.load(ordering: .relaxed)
            if files != last {
                print(String(format: "  [%5.1fs] dirs=%-7d files=%-8d on-disk=%@",
                             Date().timeIntervalSince(start), scanner.directoryCount, files,
                             Format.bytes(root.aggPhysical.load(ordering: .relaxed))))
                last = files
            }
        }

        print(String(format: "DONE in %.2fs — dirs=%d files=%d  on-disk=%@  apparent=%@",
                     Date().timeIntervalSince(start), scanner.directoryCount,
                     root.fileCount.load(ordering: .relaxed),
                     Format.bytes(root.aggPhysical.load(ordering: .relaxed)),
                     Format.bytes(root.aggLogical.load(ordering: .relaxed))))
        for row in scanner.snapshotExtensions(limit: 6) {
            print("  \(TextCell.visible(row.name)): \(Format.bytes(row.physical)) (\(Format.count(row.count)) files)")
        }
        if let failure = scanner.failure { return fail(TextCell.oneLine(failure)) }
        return 0
    }

    @discardableResult
    static func runContainers() -> Int32 {
        let found = waiting { await ContainerProbe.detect() }
        guard let engine = found.items.first else {
            return fail(found.problems.first.map(TextCell.oneLine) ?? "no reachable container engine")
        }
        print("engine: \(engine.displayName) (\(engine.executable))")
        let snap: ContainerQueries.Snapshot
        switch asking({ try await ContainerQueries.fetchAll(engine) }) {
        case .success(let answer): snap = answer
        case .failure(let failure): return fail(TextCell.oneLine(failure.message))
        }
        warn(snap.problems)
        print("df:")
        for r in snap.df {
            print("  \(r.type): size=\(Format.bytes(r.size)) reclaimable=\(Format.bytes(r.reclaimable)) total=\(r.total) active=\(r.active)")
        }
        print("images: \(snap.images.count)")
        for img in snap.images.sorted(by: { $0.size > $1.size }).prefix(5) {
            print("  \(TextCell.visible(img.name)) [\(img.shortID)] \(Format.bytes(img.size)) inUse=\(img.inUse)")
        }
        if let biggest = snap.images.max(by: { $0.size < $1.size }) {
            print("layers of \(TextCell.visible(biggest.name)):")
            switch asking({ try await ContainerQueries.history(engine, imageID: biggest.id) }) {
            case .failure(let failure): warn(["layers: \(failure.message)"])
            case .success(let layers):
                for layer in layers.prefix(8) {
                    print(String(format: "  %9@  %@", Format.bytes(layer.size) as NSString,
                                 TextCell.oneLine(String(layer.command.prefix(64))) as NSString))
                }
            }
        }
        print("containers: \(snap.containers.count), volumes: \(snap.volumes.count)")
        return 0
    }

    @discardableResult
    static func runK8s(context: String?) -> Int32 {
        let found = waiting { await K8sProbe.contexts() }
        warn(found.problems)
        let contexts = found.items
        print("contexts: \(contexts.map { $0.isCurrent ? "\($0.name)*" : $0.name }.joined(separator: ", "))")
        guard let ctx = context ?? contexts.first(where: \.isCurrent)?.name ?? contexts.first?.name else {
            return fail("no kube context")
        }
        print("analyzing context: \(ctx)")
        let volumes: K8sVolumes
        switch asking({ try await K8sVolumes.read(context: ctx) }) {
        case .success(let answer): volumes = answer
        case .failure(let failure): return fail("could not read \(ctx): \(TextCell.oneLine(failure.message))")
        }
        warn(volumes.problems)
        let (pvcs, pods, pvs) = (volumes.pvcs, volumes.pods, volumes.pvs)

        let totalCap = pvcs.reduce(0) { $0 + $1.capacity }
        let totalUsed = pvcs.compactMap(\.used).reduce(0, +)
        print("PVCs: \(pvcs.count)  pods-with-PVC=\(pods.count)  capacity=\(Format.bytes(totalCap))  used=\(Format.bytes(totalUsed))")
        for pvc in pvcs.sorted(by: { $0.capacity > $1.capacity }).prefix(8) {
            let u = pvc.used.map { "\(Format.bytes($0))/\(Format.bytes(pvc.capacity)) (\(Int((pvc.usageFraction ?? 0) * 100))%)" } ?? "—"
            print("  \(pvc.namespace)/\(pvc.name)  \(u)  \(pvc.accessShort)  \(pvc.storageClass)  \(pvc.phase)")
        }
        let reclaimable = pvs.filter(\.reclaimable)
        print("PVs: \(pvs.count)  reclaimable=\(reclaimable.count) (\(Format.bytes(reclaimable.reduce(0) { $0 + $1.capacity })))")
        return 0
    }

    static func listVolumes() {
        for v in Volume.mounted() {
            print(String(format: "%-28@ %@  total=%@  free=%@  %@%@",
                         v.name as NSString,
                         v.url.path as NSString,
                         Format.bytes(v.total) as NSString,
                         Format.bytes(v.available) as NSString,
                         (v.isRoot ? "[root] " : "") as NSString,
                         v.kindLabel as NSString))
        }
    }
}
