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

    /// Follow `path` down from `node`, which sits at `base`, name by name.
    /// Returns the last folder that is in the tree, and whether it is the one
    /// asked for; `nil` when `path` isn't below `base`.
    static func descend(from node: FSNode, at base: String, to path: String) -> (node: FSNode, exact: Bool)? {
        guard covers(base, path) else { return nil }
        guard path != base else { return (node, true) }
        var current = node
        for name in path.dropFirst(base == "/" ? 1 : base.count + 1).split(separator: "/") where name != "." {
            guard let child = current.children.first(where: { $0.name == name }) else { return (current, false) }
            current = child
        }
        return (current, true)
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
