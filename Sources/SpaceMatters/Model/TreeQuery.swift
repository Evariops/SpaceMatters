import Foundation

/// Read-only queries over a scanned tree, shared by the digest and — from
/// SPEC-14 phase 2 — the MCP tool surface. Walks over `FSNode`: no AppKit, no
/// MainActor, no filesystem access beyond resolving symlinks in a path that
/// doesn't match the tree as given (`canonicalPath`).
enum TreeQuery {

    /// **Approximate** file-type breakdown of a subtree.
    ///
    /// Approximate by construction, and it cannot be otherwise: the model keeps
    /// one node per directory and no per-directory extension table — that *is*
    /// the memory design ([FSNode](x-source-tag://FSNode): collapsing files into
    /// their parent is the single biggest RAM win). The only per-directory type
    /// signal that survives a scan is `dominantExt`, so each directory's own-file
    /// bytes are attributed wholly to its dominant extension.
    ///
    /// Across many directories that ranks types correctly; inside one mixed
    /// directory it over-credits the winner. Callers must label the result as an
    /// estimate — only the scan-wide table (`DirectoryScanner.snapshotExtensions`)
    /// is exact, and it cannot be scoped to a subtree.
    static func approximateTypes(of root: FSNode, limit: Int = 15) -> [ExtRow] {
        var totals: [ExtKey: ExtStat] = [:]
        var stack: [FSNode] = [root]
        while let node = stack.popLast() {
            let count = node.directFileCount
            if count > 0 {
                totals[node.dominantExt, default: ExtStat()].merge(
                    ExtStat(logical: node.directFilesLogical,
                            physical: node.directFilesPhysical,
                            count: count))
            }
            stack.append(contentsOf: node.children)
        }
        return totals
            .map { ExtRow(key: $0.key, name: $0.key.displayName,
                          logical: $0.value.logical, physical: $0.value.physical,
                          count: $0.value.count) }
            .sorted { $0.physical > $1.physical }
            .prefix(limit)
            .map { $0 }
    }

    /// How long ago the subtree was last written, in days. `nil` when unknown —
    /// a streamed VM/SSH scan carries no timestamps, and reporting "56 years"
    /// for a missing attribute is the one answer worse than reporting nothing.
    static func ageInDays(of node: FSNode, now: Date = Date()) -> Double? {
        guard let written = node.newestWrite else { return nil }
        return max(0, now.timeIntervalSince(written) / 86_400)
    }

    // MARK: Path ↔ node

    /// `path` with every symlink resolved, the way FSEvents reports it. What
    /// doesn't exist (any more) can't be resolved: the deepest ancestor still
    /// there is, and the rest is appended untouched.
    ///
    /// `realpath(3)`, not `URL.resolvingSymlinksInPath()`: Foundation also
    /// *removes* a leading `/private`, which is precisely where a scan of `/`
    /// holds `/var`, `/tmp` and `/etc`.
    static func canonicalPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        var head = path
        var tail = ""
        while true {
            if let resolved = realpath(head, nil) {
                defer { free(resolved) }
                let base = String(cString: resolved)
                return tail.isEmpty ? base : (base == "/" ? "" : base) + tail
            }
            guard head != "/", let slash = head.utf8.lastIndex(of: UInt8(ascii: "/")) else { return path }
            tail = String(head[slash...]) + tail
            head = slash == head.startIndex ? "/" : String(head[..<slash])
        }
    }

    /// Whether `path` is `base` or lies below it.
    static func covers(_ base: String, _ path: String) -> Bool {
        path == base || path.hasPrefix(base == "/" ? "/" : base + "/")
    }

    /// Every folder above `path`, nearest first, `/` last. `visit` returns
    /// whether to go on.
    static func forEachAncestor(of path: String, _ visit: (Substring) -> Bool) {
        var rest = path.utf8[...]
        while let slash = rest.lastIndex(of: UInt8(ascii: "/")), slash != rest.startIndex {
            rest = rest[..<slash]
            guard visit(Substring(rest)) else { return }
        }
        if path != "/", path.utf8.first == UInt8(ascii: "/") { _ = visit("/") }
    }

    /// Whether `path` is one of `bases` or lies below one. Asked for each of
    /// thousands of paths, going up from the path beats comparing it with all.
    static func covers(_ bases: Set<Substring>, _ path: String) -> Bool {
        guard !bases.isEmpty else { return false }
        if bases.contains(path[...]) { return true }
        var covered = false
        forEachAncestor(of: path) { covered = bases.contains($0); return !covered }
        return covered
    }

    /// Follow `path` down from `node`, which sits at `base`, name by name.
    /// Returns the last folder that is in the tree, and whether it is the one
    /// asked for; `nil` when `path` isn't below `base`.
    static func descend(from node: FSNode, at base: String, to path: String) -> (node: FSNode, exact: Bool)? {
        var names = NameIndex()
        return names.descend(from: node, at: base, to: path).map { ($0.node, $0.exact) }
    }

    /// Finding a sub-folder by its name, for many paths in a row. The first look
    /// into a big folder goes through its children; from the second on they are
    /// indexed — a burst inside a folder of 100,000 would otherwise read them all
    /// for each change.
    struct NameIndex {
        private static let worthIndexing = 64
        private var seen: Set<ObjectIdentifier> = []
        private var byName: [ObjectIdentifier: [String: FSNode]] = [:]

        mutating func child(named name: String, of node: FSNode) -> FSNode? {
            let key = ObjectIdentifier(node)
            if let known = byName[key] { return known[name] }
            let children = node.children
            if children.count >= Self.worthIndexing, !seen.insert(key).inserted {
                let index = Dictionary(children.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
                byName[key] = index
                return index[name]
            }
            return children.first { $0.name == name }
        }

        /// `TreeQuery.descend`, with what of `path` led to `node`, in the tree's
        /// own spelling: an accented name can be written in two ways.
        mutating func descend(
            from node: FSNode, at base: String, to path: String
        ) -> (node: FSNode, exact: Bool, names: [String])? {
            guard TreeQuery.covers(base, path) else { return nil }
            var current = node
            var names: [String] = []
            guard path != base else { return (node, true, names) }
            for part in path.dropFirst(base == "/" ? 1 : base.count + 1).split(separator: "/") where part != "." {
                guard let child = child(named: String(part), of: current) else { return (current, false, names) }
                names.append(child.name)
                current = child
            }
            return (current, true, names)
        }
    }

    /// Turns paths of the disk into folders of a tree with one or several
    /// starting points. Only reads the tree downwards, so it can run off the main
    /// actor — as can the `realpath` it may need, which waits for as long as a
    /// dead network volume does not answer.
    struct Resolver {
        struct Base {
            let node: FSNode
            /// How the starting point can be spelled in a path…
            let path: String
            /// …and how the tree spells it.
            let treePath: String
        }
        struct Hit {
            let node: FSNode
            /// The node's own path.
            let path: String
            /// Whether it is the folder asked for, or the nearest one above it.
            let exact: Bool
        }
        let bases: [Base]
        /// Paths of a VM or an SSH host mean nothing to this Mac's symlinks.
        let followsLinks: Bool
        private var index = NameIndex()

        init(bases: [Base], followsLinks: Bool) {
            self.bases = bases
            self.followsLinks = followsLinks
        }

        /// FSEvents reports *resolved* paths (`/private/var/…`) that wouldn't
        /// match a starting point picked as `/var/…`, and people type `/var/log`
        /// for what a scan of `/` holds under `/private`. The path as given goes
        /// first: it is nearly always the tree's own spelling, and costs no
        /// system call.
        mutating func resolve(_ path: String) -> Hit? {
            let hit = lookUp(path)
            if hit?.exact == true || !followsLinks { return hit }
            let canonical = TreeQuery.canonicalPath(path)
            return canonical == path ? hit : lookUp(canonical)
        }

        /// The same without following any link.
        mutating func lookUp(_ path: String) -> Hit? {
            var best: Base?
            for base in bases where TreeQuery.covers(base.path, path) {
                if best.map({ base.path.utf8.count > $0.path.utf8.count }) ?? true { best = base }
            }
            guard let best, let hit = index.descend(from: best.node, at: best.path, to: path) else { return nil }
            var treePath = best.treePath
            for name in hit.names { treePath += (treePath == "/" ? "" : "/") + name }
            return Hit(node: hit.node, path: treePath, exact: hit.exact)
        }
    }

    /// Path mapping for a single-seed scan (`--mcp`, `--briefing`). The GUI has
    /// its own multi-seed version on `ScanController`; this one needs no seed map
    /// because there is exactly one root, which also makes the fence trivial:
    /// anything that doesn't resolve *through* the root doesn't resolve at all.
    struct Index {
        let root: FSNode
        let rootPath: String

        /// Called off the main actor on the *live* tree, where a refresh can
        /// replace a folder between the query that returned it and this call.
        /// Its ancestors are gone by then: the answer says so with a leading
        /// `…`, rather than passing what is left of the path for a whole one.
        func path(of node: FSNode) -> String {
            var components: [String] = []
            var current = node
            while current !== root {
                components.append(current.name)
                guard let parent = current.parentAcrossThreads else {
                    return "…/" + components.reversed().joined(separator: "/")
                }
                current = parent
            }
            guard !components.isEmpty else { return rootPath }
            let tail = components.reversed().joined(separator: "/")
            return rootPath == "/" ? "/" + tail : rootPath + "/" + tail
        }

        /// `nil` for anything outside the scan — never a silent re-scan, and
        /// never a walk of the real filesystem.
        func node(at path: String) -> FSNode? {
            guard path.hasPrefix("/") else { // accept paths relative to the root
                return find("/" + path, under: "/")
            }
            if let node = find(path, under: rootPath) { return node }
            // Same place, other name: `/var/log` typed for what a scan of `/`
            // holds as `/private/var/log`, or a scan started through a symlink.
            return find(TreeQuery.canonicalPath(path), under: TreeQuery.canonicalPath(rootPath))
        }

        private func find(_ path: String, under base: String) -> FSNode? {
            guard let hit = TreeQuery.descend(from: root, at: base, to: path), hit.exact else { return nil }
            return hit.node
        }
    }

    // MARK: Rankings

    /// The `limit` biggest of `items`, biggest first. Sizes are read once: a scan
    /// may be changing them, and an order that moves under a sort is no order.
    /// Picking 2,000 out of 100,000 does not take sorting 100,000.
    static func largest<T>(_ items: [T], limit: Int, size: (T) -> Int64) -> [T] {
        // A heap whose top is the smallest item kept. Ties go to the first met.
        var heap: [(size: Int64, position: Int)] = []
        guard limit > 0 else { return [] }
        heap.reserveCapacity(min(limit, items.count))
        func worse(_ a: (size: Int64, position: Int), _ b: (size: Int64, position: Int)) -> Bool {
            a.size != b.size ? a.size < b.size : a.position > b.position
        }
        if items.count <= limit {
            for (position, item) in items.enumerated() { heap.append((size(item), position)) }
        } else {
            func siftDown(from start: Int) {
                var parent = start
                while true {
                    var smallest = parent
                    for child in [2 * parent + 1, 2 * parent + 2] where child < heap.count {
                        if worse(heap[child], heap[smallest]) { smallest = child }
                    }
                    guard smallest != parent else { return }
                    heap.swapAt(parent, smallest)
                    parent = smallest
                }
            }
            for (position, item) in items.enumerated() {
                let candidate = (size: size(item), position: position)
                if heap.count < limit {
                    heap.append(candidate)
                    if heap.count == limit {
                        for start in stride(from: limit / 2, through: 0, by: -1) { siftDown(from: start) }
                    }
                } else if worse(heap[0], candidate) {
                    heap[0] = candidate
                    siftDown(from: 0)
                }
            }
        }
        heap.sort { worse($1, $0) }
        return heap.map { items[$0.position] }
    }

    /// Every directory in the subtree, largest first.
    static func top(of root: FSNode, limit: Int, minBytes: Int64 = 0) -> [FSNode] {
        var all: [FSNode] = []
        var stack = [root]
        while let node = stack.popLast() {
            let kids = node.children
            stack.append(contentsOf: kids)
            if node !== root, node.sizeOnDisk >= minBytes { all.append(node) }
        }
        return Array(all.sorted { $0.sizeOnDisk > $1.sizeOnDisk }.prefix(limit))
    }

    /// Directories whose name matches a shell glob, **without descending into a
    /// match**. Nested hits (`node_modules/x/node_modules`) would otherwise be
    /// counted twice in the total, which is precisely the number this exists to
    /// produce: "340 node_modules, 22 GiB between them".
    static func find(in root: FSNode, pattern: String, minBytes: Int64 = 0) -> [FSNode] {
        var matches: [FSNode] = []
        var stack = [root]
        while let node = stack.popLast() {
            if node !== root, fnmatch(pattern, node.name, 0) == 0 {
                if node.sizeOnDisk >= minBytes { matches.append(node) }
                continue // do not descend: a nested match is already inside this one
            }
            stack.append(contentsOf: node.children)
        }
        return matches.sorted { $0.sizeOnDisk > $1.sizeOnDisk }
    }

    /// Subtrees untouched for at least `days`, **shallowest first**: once a
    /// folder is cold every folder inside it is too, so reporting the outermost
    /// one and stopping is both the shorter answer and the actionable one.
    static func aged(in root: FSNode, olderThanDays days: Double,
                     minBytes: Int64, now: Date = Date()) -> [FSNode] {
        var matches: [FSNode] = []
        var stack = [root]
        while let node = stack.popLast() {
            if node !== root, let age = ageInDays(of: node, now: now), age >= days {
                if node.sizeOnDisk >= minBytes { matches.append(node) }
                continue
            }
            stack.append(contentsOf: node.children)
        }
        return matches.sorted { $0.sizeOnDisk > $1.sizeOnDisk }
    }

    // MARK: Parsing

    /// `500M`, `2GiB`, `1.5g`, `1024` — sizes as a human types them.
    static func parseBytes(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let digits = trimmed.prefix { $0.isNumber || $0 == "." }
        guard let value = Double(digits), value >= 0 else { return nil }
        let unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        let multiplier: Double
        switch unit.first {
        case nil: multiplier = 1
        case "k": multiplier = 1024
        case "m": multiplier = 1024 * 1024
        case "g": multiplier = 1024 * 1024 * 1024
        case "t": multiplier = 1024 * 1024 * 1024 * 1024
        case "b" where unit == "b": multiplier = 1
        default: return nil
        }
        // More bytes than an `Int64` counts is a typo, not a size.
        return Int64(exactly: (value * multiplier).rounded(.down))
    }

    /// `90d`, `6mo`, `1y`, `18m` (months) — durations as a human types them.
    static func parseDays(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        let digits = trimmed.prefix { $0.isNumber || $0 == "." }
        // Bounded so that callers can turn the answer into whole months or years
        // without checking that it fits an integer.
        guard let value = Double(digits), value >= 0, value <= 1_000_000 else { return nil }
        switch trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces) {
        case "", "d", "day", "days": return value
        case "w", "week", "weeks": return value * 7
        // "m" is months here, not minutes: nothing in a disk analyser is measured
        // in minutes, and "6m" overwhelmingly means half a year.
        case "m", "mo", "month", "months": return value * 30.44
        case "y", "yr", "year", "years": return value * 365.25
        default: return nil
        }
    }
}
