import Foundation
import Synchronization

/// One **directory** in the scanned tree.
///
/// Memory strategy: we keep a node per directory only. Files are *not* stored as
/// individual objects — instead each directory keeps the aggregate of its own
/// direct files (`directFiles*`). Since most filesystem objects are files, this
/// collapses the object count from "every file" down to "every directory",
/// which is the single biggest RAM win.
///
/// Live sizes use lock-free atomics so worker threads can keep adding while the
/// UI reads slightly-stale-but-consistent totals at display refresh rate. Size
/// is propagated to ancestors as each directory is scanned, so the tree fills in
/// "au fil de l'eau".
final class FSNode {
    let name: String
    // `unowned` (not `unowned(unsafe)`): the tree is retained top-down via
    // `_children`, so a surviving descendant whose ancestor was detached would
    // otherwise dangle. The liveness check costs nothing next to the syscalls and
    // turns any such bug into a diagnosable trap instead of silent corruption.
    //
    // Read through `parent`, never directly: a node that left the tree may
    // outlive its ancestors (a list row, an open confirmation still hold it).
    private unowned let link: FSNode?
    let isDirectory: Bool
    /// Set for good when the node leaves the tree — see `detachSubtree`.
    private let detached = Atomic<Bool>(false)

    /// Subtree totals — sum of direct files of this node and all descendants.
    let aggLogical = Atomic<Int64>(0)
    let aggPhysical = Atomic<Int64>(0)
    let fileCount = Atomic<Int64>(0)
    /// Classified apparent-vs-on-disk gap for the subtree: bytes of content
    /// length not backed by blocks in sparse files, and same for compressed
    /// files. Explains *why* `aggLogical` dwarfs `aggPhysical` where it does —
    /// sizes are always displayed on-disk; the gap surfaces as an annotation.
    let aggSparseExcess = Atomic<Int64>(0)
    let aggCompressedExcess = Atomic<Int64>(0)
    /// Newest file write in the subtree, unix seconds — **`0` means unknown**
    /// (streamed VM/SSH scans don't carry timestamps), never 1970. Max-propagated
    /// up the ancestor chain exactly as sizes are sum-propagated, so "nothing in
    /// here has been written since X" is a single atomic read (SPEC-14 §3.4).
    /// Directory mtimes are deliberately excluded: they move whenever an entry is
    /// added or removed, which would make nearly every folder look warm.
    let newestMTime = Atomic<Int64>(0)

    /// This directory's own immediate files. Atomic so the UI can read live
    /// totals at refresh rate while a worker is still filling them in — a node is
    /// published into its parent's `_children` before its own fields are set.
    private let _directFilesLogical = Atomic<Int64>(0)
    private let _directFilesPhysical = Atomic<Int64>(0)
    private let _directFileCount = Atomic<Int64>(0)
    private let _directSparseExcess = Atomic<Int64>(0)
    private let _directCompressedExcess = Atomic<Int64>(0)
    private let _directNewestMTime = Atomic<Int64>(0)

    var directFilesLogical: Int64 { _directFilesLogical.load(ordering: .relaxed) }
    var directFilesPhysical: Int64 { _directFilesPhysical.load(ordering: .relaxed) }
    var directFileCount: Int64 { _directFileCount.load(ordering: .relaxed) }
    var directSparseExcess: Int64 { _directSparseExcess.load(ordering: .relaxed) }
    var directCompressedExcess: Int64 { _directCompressedExcess.load(ordering: .relaxed) }
    var directNewestMTime: Int64 { _directNewestMTime.load(ordering: .relaxed) }

    /// Extension that accounts for the most bytes among this directory's direct
    /// files — used to colour the treemap by file type. Guarded by `gTreeLock`:
    /// it's a 16-byte value a worker writes and the UI reads, so a plain field
    /// could tear (wrong tile colour).
    private var _dominantExt: ExtKey = .none
    var dominantExt: ExtKey {
        gTreeLock.lock(); defer { gTreeLock.unlock() }
        return _dominantExt
    }

    private var _children: [FSNode] = []
    private var _scanned = false
    private var _unreadable = false

    init(name: String, parent: FSNode?, isDirectory: Bool = true) {
        self.name = name
        self.link = parent
        self.isDirectory = isDirectory
    }

    // MARK: Ancestry

    /// `nil` for the root, and for a node that left the tree: its own subtree is
    /// all it may still speak for, the ancestors can already be freed.
    ///
    /// Safe where the tree is modified (the main actor) and for a thread whose
    /// tree cannot change under it (a scan worker). Anyone else climbs with
    /// `parentAcrossThreads`.
    var parent: FSNode? { isDetached ? nil : link }

    /// `parent` for a thread that races the main actor's tree surgery. Nodes are
    /// marked detached under this same lock, and all of them before the first
    /// one is freed — so the link is either retained here in time, or not
    /// followed at all.
    var parentAcrossThreads: FSNode? {
        gTreeLock.lock(); defer { gTreeLock.unlock() }
        return parent
    }

    /// The node is no longer part of the tree it was scanned into: a re-scan
    /// replaced it, or its folder is gone. It stays a valid object for whoever
    /// holds it, but nothing may be done to the disk or to the totals through it.
    var isDetached: Bool { detached.load(ordering: .relaxed) }

    /// Cut this node off: from here on nothing below it can be traced back to
    /// the tree either. `detachSubtree` still has to follow, on any thread.
    func detach() {
        gTreeLock.lock(); detached.store(true, ordering: .relaxed); gTreeLock.unlock()
    }

    /// Mark this node and everything below it as out of the tree. Must run
    /// while the subtree is still whole, before the reference that keeps it
    /// alive is dropped.
    func detachSubtree() {
        var stack = [self]
        while let node = stack.popLast() {
            gTreeLock.lock()
            node.detached.store(true, ordering: .relaxed)
            stack.append(contentsOf: node._children)
            gTreeLock.unlock()
        }
    }

    // MARK: Child access (guarded — written by scanner, read by UI)

    /// Snapshot of child directories. Returns the COW buffer under lock so the
    /// reader holds a stable retain even if the worker replaces it later.
    var children: [FSNode] {
        gTreeLock.lock(); defer { gTreeLock.unlock() }
        return _children
    }

    var isScanned: Bool {
        gTreeLock.lock(); defer { gTreeLock.unlock() }
        return _scanned
    }

    /// The directory could not be opened (permissions, a dead mount). It is
    /// scanned, empty and zero bytes — and none of that is true of what is
    /// inside it. Without this flag a folder the scanner was turned away from
    /// is indistinguishable from an empty one, which is the difference between
    /// "nothing here" and "every total above me is a lower bound".
    var isUnreadable: Bool {
        gTreeLock.lock(); defer { gTreeLock.unlock() }
        return _unreadable
    }

    func markUnreadable() {
        gTreeLock.lock(); _unreadable = true; gTreeLock.unlock()
    }

    /// Ahead of a re-read: the scanner marks the folder again if it still
    /// cannot get in, and a permission fixed since then clears the flag.
    func clearUnreadable() {
        gTreeLock.lock(); _unreadable = false; gTreeLock.unlock()
    }

    var childCount: Int {
        gTreeLock.lock(); defer { gTreeLock.unlock() }
        return _children.count
    }

    /// Append a child discovered during an incremental (streamed) scan.
    func appendChild(_ child: FSNode) { appendChildren([child]) }

    func appendChildren(_ children: [FSNode]) {
        gTreeLock.lock(); _children.append(contentsOf: children); _scanned = true; gTreeLock.unlock()
    }

    /// Set the dominant file type (used by streamed scans, which compute it live).
    func updateDominantExt(_ ext: ExtKey) {
        gTreeLock.lock(); _dominantExt = ext; gTreeLock.unlock()
    }

    /// Detach children (after they've been trashed/deleted on disk), in one go:
    /// one by one, emptying a folder of thousands costs the square of that.
    func removeChildren(_ gone: Set<ObjectIdentifier>) {
        gTreeLock.lock()
        // Whatever is dropped is held by the caller: nothing is freed under the lock.
        _children.removeAll { gone.contains(ObjectIdentifier($0)) }
        gTreeLock.unlock()
    }

    /// Adjust this directory's own-file totals (after a file was removed). Single
    /// writer (MainActor post-scan, or the streamed reader thread), so a plain
    /// load/store on the atomics is race-free against the UI's atomic reads.
    func adjustDirectFiles(logical: Int64, physical: Int64, count: Int64,
                           sparseExcess: Int64 = 0, compressedExcess: Int64 = 0) {
        _directFilesLogical.store(max(0, directFilesLogical + logical), ordering: .relaxed)
        _directFilesPhysical.store(max(0, directFilesPhysical + physical), ordering: .relaxed)
        _directFileCount.store(max(0, directFileCount + count), ordering: .relaxed)
        _directSparseExcess.store(max(0, directSparseExcess + sparseExcess), ordering: .relaxed)
        _directCompressedExcess.store(max(0, directCompressedExcess + compressedExcess), ordering: .relaxed)
    }

    func adjustDirectFiles(by delta: SizeDelta) {
        adjustDirectFiles(logical: delta.logical, physical: delta.physical, count: delta.count,
                          sparseExcess: delta.sparseExcess, compressedExcess: delta.compressedExcess)
    }

    /// What this directory's own files are booked at.
    var directTotals: SizeDelta {
        SizeDelta(logical: directFilesLogical, physical: directFilesPhysical, count: directFileCount,
                  sparseExcess: directSparseExcess, compressedExcess: directCompressedExcess)
    }

    /// What the whole subtree is booked at.
    var subtreeTotals: SizeDelta {
        SizeDelta(logical: aggLogical.load(ordering: .relaxed), physical: aggPhysical.load(ordering: .relaxed),
                  count: fileCount.load(ordering: .relaxed),
                  sparseExcess: aggSparseExcess.load(ordering: .relaxed),
                  compressedExcess: aggCompressedExcess.load(ordering: .relaxed))
    }

    /// Add a change to this node's subtree totals and to every ancestor's: a
    /// node always holds the sum of what is below it.
    func propagate(_ delta: SizeDelta) {
        guard !delta.isZero else { return }
        var node: FSNode? = self
        while let n = node {
            n.aggLogical.wrappingAdd(delta.logical, ordering: .relaxed)
            n.aggPhysical.wrappingAdd(delta.physical, ordering: .relaxed)
            n.fileCount.wrappingAdd(delta.count, ordering: .relaxed)
            if delta.sparseExcess != 0 { n.aggSparseExcess.wrappingAdd(delta.sparseExcess, ordering: .relaxed) }
            if delta.compressedExcess != 0 {
                n.aggCompressedExcess.wrappingAdd(delta.compressedExcess, ordering: .relaxed)
            }
            node = n.parent
        }
    }

    /// Record the newest write among this directory's own files, as just re-read.
    func updateDirectNewestMTime(_ time: Int64) {
        _directNewestMTime.store(time, ordering: .relaxed)
        settleNewestMTime()
    }

    /// Re-derive the watermark here and up the chain after a change to the
    /// finished tree. Unlike `raiseNewestMTime` it also comes *down*, when what
    /// was newest is gone. Stops at the first ancestor it doesn't move.
    func settleNewestMTime() {
        var node: FSNode? = self
        while let n = node {
            let newest = n.children.reduce(n.directNewestMTime) {
                max($0, $1.newestMTime.load(ordering: .relaxed))
            }
            guard newest != n.newestMTime.load(ordering: .relaxed) else { return }
            n.newestMTime.store(newest, ordering: .relaxed)
            node = n.parent
        }
    }

    /// Raise the subtree's newest-write watermark. Sizes accumulate, timestamps
    /// don't — a max needs a CAS loop, and workers race on the shared ancestors
    /// of every directory they finish.
    func raiseNewestMTime(_ time: Int64) {
        var current = newestMTime.load(ordering: .relaxed)
        while time > current {
            let (exchanged, actual) = newestMTime.compareExchange(
                expected: current, desired: time, ordering: .relaxed)
            if exchanged { return }
            current = actual
        }
    }

    /// Replace what is known of this folder by what a re-scan found, booked on
    /// `shell` (see `DirectoryScanner.init(rereading:)`), and carry the difference
    /// up the tree. One step: whoever draws the tree sees the old figures or the
    /// new ones, never a folder that empties and fills up again.
    ///
    /// Returns the previous sub-folders: the caller detaches them.
    func adopt(_ shell: FSNode) -> [FSNode] {
        let change = shell.subtreeTotals - subtreeTotals
        _directFilesLogical.store(shell.directFilesLogical, ordering: .relaxed)
        _directFilesPhysical.store(shell.directFilesPhysical, ordering: .relaxed)
        _directFileCount.store(shell.directFileCount, ordering: .relaxed)
        _directSparseExcess.store(shell.directSparseExcess, ordering: .relaxed)
        _directCompressedExcess.store(shell.directCompressedExcess, ordering: .relaxed)
        _directNewestMTime.store(shell.directNewestMTime, ordering: .relaxed)
        gTreeLock.lock()
        let previous = _children
        _children = shell._children
        _dominantExt = shell._dominantExt
        _unreadable = shell._unreadable
        _scanned = true
        gTreeLock.unlock()
        propagate(change)
        // The watermark comes down too, when what was newest is gone.
        newestMTime.store(shell.newestMTime.load(ordering: .relaxed), ordering: .relaxed)
        parent?.settleNewestMTime()
        return previous
    }

    /// Called once by the owning worker after a directory's entries are read.
    func finishScan(
        children: [FSNode],
        filesLogical: Int64,
        filesPhysical: Int64,
        fileCount: Int64,
        dominantExt: ExtKey = .none,
        sparseExcess: Int64 = 0,
        compressedExcess: Int64 = 0,
        newestMTime: Int64 = 0
    ) {
        _directFilesLogical.store(filesLogical, ordering: .relaxed)
        _directFilesPhysical.store(filesPhysical, ordering: .relaxed)
        _directFileCount.store(fileCount, ordering: .relaxed)
        _directSparseExcess.store(sparseExcess, ordering: .relaxed)
        _directCompressedExcess.store(compressedExcess, ordering: .relaxed)
        _directNewestMTime.store(newestMTime, ordering: .relaxed)
        gTreeLock.lock()
        let replaced = _children
        _dominantExt = dominantExt
        _children = children
        _scanned = true
        gTreeLock.unlock()
        // Freed here, not under the lock everyone reads the tree through.
        withExtendedLifetime(replaced) {}
    }

    // MARK: Convenience

    /// The size this app renders everywhere: allocated blocks — what deleting
    /// frees, what fills the disk. (The apparent size is annotation-only.)
    @inline(__always)
    var sizeOnDisk: Int64 { aggPhysical.load(ordering: .relaxed) }

    /// Content length (`st_size` sum) — what a copy, upload or non-sparse-aware
    /// backup of this subtree would write. Shown only where it notably diverges.
    @inline(__always)
    var sizeApparent: Int64 { aggLogical.load(ordering: .relaxed) }

    /// Most recent write anywhere in the subtree. `nil` when unknown — a streamed
    /// scan carries no timestamps, and "unknown" must never be read as "ancient".
    var newestWrite: Date? {
        let seconds = newestMTime.load(ordering: .relaxed)
        return seconds > 0 ? Date(timeIntervalSince1970: Double(seconds)) : nil
    }

    /// Non-nil when this subtree's apparent size notably exceeds its footprint
    /// (sparse or compressed content) — drives the divergence badge.
    var divergence: SizeDivergence? {
        SizeDivergence.notable(
            onDisk: sizeOnDisk, apparent: sizeApparent,
            sparseExcess: aggSparseExcess.load(ordering: .relaxed),
            compressedExcess: aggCompressedExcess.load(ordering: .relaxed))
    }
}

extension FSNode: Identifiable {
    var id: ObjectIdentifier { ObjectIdentifier(self) }
}

extension FSNode: Hashable {
    static func == (lhs: FSNode, rhs: FSNode) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// The sums a node carries, or a signed change to them.
struct SizeDelta: Equatable {
    var logical: Int64 = 0
    var physical: Int64 = 0
    var count: Int64 = 0
    var sparseExcess: Int64 = 0
    var compressedExcess: Int64 = 0

    var isZero: Bool { self == SizeDelta() }
    /// At least one of the figures people see goes down.
    var shrinks: Bool { logical < 0 || physical < 0 || count < 0 }

    static func - (a: SizeDelta, b: SizeDelta) -> SizeDelta {
        SizeDelta(logical: a.logical - b.logical, physical: a.physical - b.physical, count: a.count - b.count,
                  sparseExcess: a.sparseExcess - b.sparseExcess,
                  compressedExcess: a.compressedExcess - b.compressedExcess)
    }

    static prefix func - (a: SizeDelta) -> SizeDelta { SizeDelta() - a }
    static func + (a: SizeDelta, b: SizeDelta) -> SizeDelta { a - (-b) }

    /// No figure above the one `other` has: taking more out of a total than was
    /// ever put in is how a folder ends up with a negative size.
    func capped(at other: SizeDelta) -> SizeDelta {
        SizeDelta(logical: min(logical, other.logical), physical: min(physical, other.physical),
                  count: min(count, other.count), sparseExcess: min(sparseExcess, other.sparseExcess),
                  compressedExcess: min(compressedExcess, other.compressedExcess))
    }
}

/// The gap between an item's *apparent* size (content length — the Finder's
/// "Size", what a copy/upload/backup writes) and its *on-disk* footprint
/// (allocated blocks — what deleting frees).
///
/// The two split when files are sparse (VM/container disk images: huge declared
/// length, few real blocks) or transparently compressed. A 512 GiB sparse image
/// occupying 75 MiB is correct data that *reads* as a bug — so the app renders
/// on-disk sizes everywhere and explains the gap in place, where it's notable,
/// instead of offering a global "Logical" mode that re-weighted the whole map
/// with un-actionable numbers.
struct SizeDivergence: Equatable {
    let onDisk: Int64
    let apparent: Int64
    /// Apparent bytes not backed by blocks, split by cause. May not sum to the
    /// whole gap: streamed scans can't classify, block padding offsets it, and
    /// files whose content was left in the cloud are neither of the two.
    let sparseExcess: Int64
    let compressedExcess: Int64

    /// Badge threshold: the apparent size must dwarf the footprint enough to
    /// mislead (≥ 1.5× and ≥ 8 MiB over). Block-padding noise never qualifies —
    /// padding makes on-disk the *larger* of the two.
    static let minDelta: Int64 = 8 << 20

    static func notable(onDisk: Int64, apparent: Int64,
                        sparseExcess: Int64, compressedExcess: Int64) -> SizeDivergence? {
        guard apparent - onDisk >= minDelta, apparent >= onDisk + onDisk / 2 else { return nil }
        return SizeDivergence(onDisk: onDisk, apparent: apparent,
                              sparseExcess: sparseExcess, compressedExcess: compressedExcess)
    }

    /// Dominant cause(s) — one is named when it explains ≥ 25% of the gap.
    private var causes: (sparse: Bool, compressed: Bool) {
        let gap = max(1, apparent - onDisk)
        return (sparseExcess * 4 >= gap, compressedExcess * 4 >= gap)
    }

    var label: String {
        switch causes {
        case (true, true): return "sparse + compressed"
        case (true, false): return "sparse"
        case (false, true): return "compressed"
        case (false, false): return "sparse, compressed or cloud-only"
        }
    }

    /// Tooltip text: both figures plus what the gap means for the user.
    var summary: String {
        var s = "\(Format.bytes(onDisk)) on disk · \(Format.bytes(apparent)) apparent."
        switch causes {
        case (true, false), (true, true):
            s += "\nSparse content (disk image, preallocated file): space is allocated on demand. A copy, upload or non-sparse backup can balloon to the apparent size."
        case (false, true):
            s += "\nCompressed by the filesystem: the content is larger than the space it occupies."
        case (false, false):
            s += "\nThe content is larger than the space it occupies (sparse, compressed or cloud-only files)."
        }
        return s
    }
}

/// How shared storage is counted. **Attribution** (default) blames every hardlink
/// for the full bytes ("who is responsible for this space") — clones count full.
/// **Exact** dedups hardlinks so the total matches `du`/`df` ("what's actually on
/// disk"). Because dedup happens while scanning (files aren't kept in RAM),
/// switching modes re-scans.
enum CountingMode: String, CaseIterable, Identifiable {
    case attribution
    case exact
    var id: String { rawValue }
    var label: String { self == .attribution ? "Attribution" : "Exact" }
}

/// A single global lock guards every node's children array. Writes happen once
/// per directory (cheap, brief); UI reads snapshot only the expanded/visible
/// nodes — so contention stays low even under a hot scan.
let gTreeLock = NSLock()
