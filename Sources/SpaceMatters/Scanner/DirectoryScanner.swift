import Foundation
import Synchronization

/// Parallel filesystem scanner.
///
/// A pool of worker threads pulls directories off a shared LIFO stack (depth-first
/// for cache locality), enumerates each with `getattrlistbulk`, accumulates the
/// directory's own files, pushes child directories back onto the stack, and
/// propagates sizes up the ancestor chain via atomics. Termination is detected
/// when the count of in-flight directories returns to zero.
final class DirectoryScanner: ScanBackend {
    let root: FSNode

    var directoryCount: Int64 { dirCount.load(ordering: .relaxed) }
    var scanErrorCount: Int64 { errorCount.load(ordering: .relaxed) }

    /// One starting point of the scan. Multiple seeds let a single scan span
    /// several volumes, all aggregating into a shared (virtual) `root`.
    struct Seed {
        let path: String
        let node: FSNode
    }
    private let seeds: [Seed]

    // Live counters readable from any thread.
    let dirCount = Atomic<Int64>(0)
    let errorCount = Atomic<Int64>(0)

    private struct WorkItem {
        let path: String
        let node: FSNode
    }

    /// Directories to never descend into (e.g. network mounts) — avoids extra TCC
    /// prompts and double-counting.
    private let skipPaths: Set<String>

    /// The scan's own starting points. Each is walked from its own node, so none
    /// is entered again on the way down from another — `/Volumes/Backup` picked
    /// along with `/` would otherwise be counted twice.
    private let seedPaths: Set<String>

    /// Re-reading a folder that is in the tree: what is found is booked on
    /// `shell`, a node outside of it, while the sub-folders get `node`, which they
    /// will hang from, as their parent. Every climb ends at the shell, so nothing
    /// in the tree moves until `FSNode.adopt`.
    private let reread: (node: FSNode, shell: FSNode)?

    private let workerCount: Int
    private var threads: [Thread] = []

    // Pool synchronization.
    private let cond = NSCondition()
    private var stack: [WorkItem] = []
    private var outstanding = 0
    private var finished = false
    private var cancelled = false
    /// Workers that haven't exited yet. A cancel is cooperative — each worker
    /// finishes its current directory first — so "cancelled" alone doesn't mean
    /// the tree is quiescent; this reaching zero does.
    private var activeWorkers = 0

    // Per-extension table (merged from each directory under its own lock).
    private let extLock = NSLock()
    private var extStats: [ExtKey: ExtStat] = [:]

    /// Exact counting mode: dedup hardlinks so shared blocks are counted once
    /// (matches `du`/df). Attribution mode (default) counts every link.
    private let exact: Bool
    private let linkLock = NSLock()
    /// Identity of a multi-link file. Inode numbers are only unique per
    /// filesystem — a multi-disk scan, or `/` spanning the System and Data
    /// volumes, would collide on bare inodes and silently count files as zero.
    private struct InodeKey: Hashable {
        let dev: UInt32
        let ino: UInt64
    }
    /// Multi-link files already counted (only `linkCount > 1` entries, so this
    /// stays negligible even on huge trees).
    private var seenInodes: Set<InodeKey> = []

    private static let bufferSize = 256 * 1024

    convenience init(root: FSNode, seeds: [Seed], skipPaths: Set<String> = [], exact: Bool = false,
                     workerCount: Int? = nil) {
        self.init(root: root, seeds: seeds, skipPaths: skipPaths, exact: exact, workerCount: workerCount, reread: nil)
    }

    /// Read `node`, at `path`, again. `root` is then the shell `node` has to adopt.
    convenience init(rereading node: FSNode, at path: String, skipPaths: Set<String>, exact: Bool) {
        let shell = FSNode(name: node.name, parent: nil)
        self.init(root: shell, seeds: [Seed(path: path, node: shell)], skipPaths: skipPaths, exact: exact,
                  workerCount: nil, reread: (node, shell))
    }

    private init(root: FSNode, seeds: [Seed], skipPaths: Set<String>, exact: Bool, workerCount: Int?,
                 reread: (node: FSNode, shell: FSNode)?) {
        self.root = root
        self.reread = reread
        self.seeds = seeds
        self.skipPaths = skipPaths
        self.exact = exact
        self.seedPaths = Set(seeds.map(\.path))
        let cores = ProcessInfo.processInfo.activeProcessorCount
        // Scanning APFS/SSD is throughput-bound on syscalls; oversubscribe a
        // little but keep it bounded.
        self.workerCount = workerCount ?? max(2, min(cores, 12))
    }

    convenience init(root: FSNode, rootPath: String, exact: Bool = false, workerCount: Int? = nil) {
        self.init(root: root, seeds: [Seed(path: rootPath, node: root)], exact: exact, workerCount: workerCount)
    }

    /// Paths that should not be descended into for a clean local-disk scan:
    /// network mounts, plus the APFS Data volume mount point. The latter is
    /// crucial on macOS — `/Users`, `/Applications`, `/Library`… are *firmlinks*
    /// into `/System/Volumes/Data`, so scanning `/` would otherwise count all user
    /// data twice (once via the firmlink, once via the Data mount).
    static func recommendedSkipPaths(seedPaths: [String]) -> Set<String> {
        let seeds = Set(seedPaths)
        var skip = MountInfo.networkMountPoints().subtracting(seeds)

        let dataVolume = "/System/Volumes/Data"
        let seedInsideData = seeds.contains { $0 == dataVolume || $0.hasPrefix(dataVolume + "/") }
        if !seedInsideData { skip.insert(dataVolume) }
        return skip
    }

    // MARK: Lifecycle

    func start() {
        cond.lock()
        for seed in seeds {
            stack.append(WorkItem(path: seed.path, node: seed.node))
        }
        outstanding = seeds.count
        if seeds.isEmpty { finished = true }
        activeWorkers = workerCount
        cond.unlock()

        for i in 0..<workerCount {
            let thread = Thread { [weak self] in self?.workerLoop() }
            thread.name = "spacematters.scanner.\(i)"
            thread.stackSize = 2 << 20
            threads.append(thread)
            thread.start()
        }
    }

    func cancel() {
        cond.lock()
        cancelled = true
        cond.broadcast()
        cond.unlock()
    }

    var isFinished: Bool {
        cond.lock(); defer { cond.unlock() }
        return finished || cancelled
    }

    /// Stopped before it had read everything.
    var isCancelled: Bool {
        cond.lock(); defer { cond.unlock() }
        return cancelled && !finished
    }

    /// Block the calling (background) thread until the scan has finished or been
    /// cancelled **and every worker has exited** — after this returns, no code
    /// path of this scanner mutates the tree again. Used by
    /// `ScanController.invalidate` to await a subtree re-scan, and to drain a
    /// cancelled scan before its tree is mutated or torn down.
    func waitUntilFinished() {
        cond.lock()
        while (!finished && !cancelled) || activeWorkers > 0 { cond.wait() }
        cond.unlock()
    }

    /// True once the scan is over and every worker thread has exited.
    var isDrained: Bool {
        cond.lock(); defer { cond.unlock() }
        return (finished || cancelled) && activeWorkers == 0
    }

    /// Raw per-extension table (copy under lock) — for reconciling the global
    /// File-types table after a subtree re-scan (SPEC-02).
    func snapshotRawExtensions() -> [ExtKey: ExtStat] {
        extLock.lock(); defer { extLock.unlock() }
        return extStats
    }

    /// Merge another table into this one (add) — the inverse of `subtractExtensions`.
    func mergeExtensions(_ other: [ExtKey: ExtStat]) {
        guard !other.isEmpty else { return }
        extLock.lock()
        for (k, v) in other { extStats[k, default: ExtStat()].merge(v) }
        extLock.unlock()
    }

    /// Bring every entry up to at least what `floor` holds: the most a re-read
    /// subtree can teach the table when what it held *before* isn't known.
    /// Extensions that appeared show up; what disappeared can't be told from
    /// what sits elsewhere in the scan, and stays (the caller says so).
    func raiseExtensions(toAtLeast floor: [ExtKey: ExtStat]) {
        extLock.lock()
        for (key, low) in floor {
            var s = extStats[key] ?? ExtStat()
            s.logical = max(s.logical, low.logical)
            s.physical = max(s.physical, low.physical)
            s.count = max(s.count, low.count)
            extStats[key] = s
        }
        extLock.unlock()
    }

    /// Exact mode: the scan met files with several names, so its totals depend
    /// on which name was read first — and stop being exact as soon as part of
    /// the tree is re-read or removed on its own.
    var sawHardlinks: Bool {
        linkLock.lock(); defer { linkLock.unlock() }
        return !seenInodes.isEmpty
    }

    /// Snapshot of the top `limit` extensions by on-disk size, materialised as rows.
    func snapshotExtensions(limit: Int) -> [ExtRow] {
        extLock.lock()
        let copy = extStats
        extLock.unlock()

        var rows = copy.map { key, stat in
            ExtRow(key: key, name: key.displayName, logical: stat.logical, physical: stat.physical, count: stat.count)
        }
        rows.sort { $0.physical > $1.physical }
        if rows.count > limit { rows.removeLast(rows.count - limit) }
        return rows
    }

    /// Subtract a deleted subtree's per-extension contribution from the live table
    /// (A6). Entries that reach zero are dropped so the File-types panel doesn't
    /// keep showing a stale row. Safe post-scan (deletion is gated `!isScanning`)
    /// and guarded by `extLock` regardless.
    func subtractExtensions(_ delta: [ExtKey: ExtStat]) {
        guard !delta.isEmpty else { return }
        extLock.lock()
        for (key, d) in delta {
            guard var s = extStats[key] else { continue }
            s.subtract(d)
            if s.isEmpty { extStats[key] = nil } else { extStats[key] = s }
        }
        extLock.unlock()
    }

    /// Tally the per-extension contribution of the subtree rooted at `path`,
    /// exactly the way the scan does (same `ExtKey`, same alloc/logical sizes),
    /// staying on the volume (mount points are not crossed — mirrors the scan).
    /// Runs off the main thread; used to correct `extStats` after a deletion (A6).
    /// `hardlinkAware` (exact mode) also reports whether any file in there has
    /// another name — somewhere the deletion doesn't reach, possibly.
    static func subtreeExtensions(
        path: String, hardlinkAware: Bool = false
    ) -> (table: [ExtKey: ExtStat], sawHardlinks: Bool) {
        // The scan itself, into a tree nobody keeps: same rules, same threads.
        let scan = DirectoryScanner(root: FSNode(name: path, parent: nil), rootPath: path, exact: hardlinkAware)
        scan.start()
        scan.waitUntilFinished()
        return (scan.snapshotRawExtensions(), scan.sawHardlinks)
    }

    // MARK: Worker

    private func workerLoop() {
        DatalessPolicy.neverDownloadOnThisThread()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        // Signal exit on every return path so `waitUntilFinished`/`isDrained`
        // only report quiescence once no worker can still touch the tree.
        defer {
            cond.lock()
            activeWorkers -= 1
            cond.broadcast()
            cond.unlock()
        }

        while true {
            cond.lock()
            while stack.isEmpty && !finished && !cancelled {
                cond.wait()
            }
            if cancelled || finished {
                cond.unlock()
                return
            }
            let item = stack.removeLast()
            cond.unlock()

            let children = process(item, buffer: buffer)

            cond.lock()
            if cancelled {
                cond.unlock()
                return
            }
            if !children.isEmpty {
                stack.append(contentsOf: children)
                outstanding += children.count
                // Wake exactly as many idle workers as there is new work.
                for _ in 0..<children.count { cond.signal() }
            }
            outstanding -= 1
            if outstanding == 0 {
                finished = true
                cond.broadcast()
            }
            cond.unlock()
        }
    }

    /// Read one directory's direct entries. Returns child-directory work items.
    private func process(_ item: WorkItem, buffer: UnsafeMutableRawPointer) -> [WorkItem] {
        let fd = open(item.path, O_RDONLY | O_DIRECTORY)
        if fd < 0 {
            if !DatalessPolicy.isPlaceholder(errno) {
                errorCount.wrappingAdd(1, ordering: .relaxed)
                item.node.markUnreadable()
            }
            item.node.finishScan(children: [], filesLogical: 0, filesPhysical: 0, fileCount: 0)
            dirCount.wrappingAdd(1, ordering: .relaxed)
            return []
        }
        defer { close(fd) }

        var childItems: [WorkItem] = []
        var childNodes: [FSNode] = []
        var filesLogical: Int64 = 0
        var filesPhysical: Int64 = 0
        var fileCount: Int64 = 0
        var sparseExcess: Int64 = 0
        var compressedExcess: Int64 = 0
        var newestMTime: Int64 = 0
        var localExt: [ExtKey: ExtStat] = [:]

        let parent = item.node === reread?.shell ? reread?.node : item.node

        // Avoid a double slash when the parent is "/" so paths match skip entries.
        let pathPrefix = item.path == "/" ? "/" : item.path + "/"

        let errors = enumerateDirectory(fd: fd, buffer: buffer, bufferSize: Self.bufferSize, hardlinkAware: exact) { entry in
            if entry.isDirectory {
                let name = String(
                    decoding: UnsafeRawBufferPointer(start: entry.name, count: entry.nameLength),
                    as: UTF8.self
                )
                let childPath = pathPrefix + name
                if skipPaths.contains(childPath) { return } // network mount / Data firmlink
                // Stay on one volume: don't descend into a mounted filesystem
                // (swap, Preboot, external disks, DMGs). One the user picked is
                // a seed, scanned under its own node.
                if entry.isMountPoint || seedPaths.contains(childPath) { return }
                let child = FSNode(name: name, parent: parent, isDirectory: true)
                childNodes.append(child)
                childItems.append(WorkItem(path: childPath, node: child))
            } else {
                var effL = entry.logicalSize
                var effP = entry.physicalSize
                var effExcess = entry.apparentExcess
                // Exact mode: count a multi-linked inode's blocks only on its first
                // sighting; later hardlinks contribute 0 bytes (still 1 file entry).
                if exact && entry.linkCount > 1 {
                    linkLock.lock()
                    let firstSighting = seenInodes
                        .insert(InodeKey(dev: entry.deviceID, ino: entry.fileID)).inserted
                    linkLock.unlock()
                    if !firstSighting { effL = 0; effP = 0; effExcess = 0 }
                }
                filesLogical += effL
                filesPhysical += effP
                if entry.isSparse { sparseExcess += effExcess }
                else if entry.isCompressed { compressedExcess += effExcess }
                fileCount += 1
                // Deduped hardlinks contribute 0 bytes but their write time still
                // counts: the file *is* in this folder, and coldness is about
                // whether anything here is still in use, not who owns the blocks.
                if entry.modTime > newestMTime { newestMTime = entry.modTime }
                let key = ExtKey(name: entry.name, length: entry.nameLength)
                localExt[key, default: ExtStat()].add(logical: effL, physical: effP)
            }
        }
        if errors > 0 {
            errorCount.wrappingAdd(Int64(errors), ordering: .relaxed)
        }

        // Pick the extension that dominates this folder's own files (by bytes).
        var dominantExt: ExtKey = .none
        var dominantBytes: Int64 = -1
        for (key, stat) in localExt {
            let bytes = max(stat.physical, stat.logical)
            if bytes > dominantBytes {
                dominantBytes = bytes
                dominantExt = key
            }
        }

        item.node.finishScan(
            children: childNodes,
            filesLogical: filesLogical,
            filesPhysical: filesPhysical,
            fileCount: fileCount,
            dominantExt: dominantExt,
            sparseExcess: sparseExcess,
            compressedExcess: compressedExcess,
            newestMTime: newestMTime
        )

        // Propagate this directory's direct-file totals to itself and every
        // ancestor. Summed across all directories, each node ends up holding the
        // total size of its whole subtree. The write time rides the same walk,
        // but as a max rather than a sum.
        if filesLogical != 0 || filesPhysical != 0 || fileCount != 0 || newestMTime != 0 {
            var node: FSNode? = item.node
            while let n = node {
                n.aggLogical.wrappingAdd(filesLogical, ordering: .relaxed)
                n.aggPhysical.wrappingAdd(filesPhysical, ordering: .relaxed)
                n.fileCount.wrappingAdd(fileCount, ordering: .relaxed)
                if sparseExcess != 0 { n.aggSparseExcess.wrappingAdd(sparseExcess, ordering: .relaxed) }
                if compressedExcess != 0 { n.aggCompressedExcess.wrappingAdd(compressedExcess, ordering: .relaxed) }
                if newestMTime != 0 { n.raiseNewestMTime(newestMTime) }
                node = n.parent
                if let reread, node === reread.node { node = reread.shell }
            }
        }

        if !localExt.isEmpty {
            extLock.lock()
            for (key, stat) in localExt {
                extStats[key, default: ExtStat()].merge(stat)
            }
            extLock.unlock()
        }

        dirCount.wrappingAdd(1, ordering: .relaxed)
        return childItems
    }
}

/// A row in the file-type breakdown.
struct ExtRow: Identifiable {
    let key: ExtKey
    let name: String
    let logical: Int64
    let physical: Int64
    let count: Int64
    var id: ExtKey { key }

    /// Non-nil when this type's apparent bytes dwarf its footprint (the .ext4 /
    /// .raw disk-image case) — surfaced as a tooltip, sizes stay on-disk.
    /// Cause split isn't tracked per extension; the generic wording covers it.
    var divergence: SizeDivergence? {
        SizeDivergence.notable(onDisk: physical, apparent: logical, sparseExcess: 0, compressedExcess: 0)
    }
}
