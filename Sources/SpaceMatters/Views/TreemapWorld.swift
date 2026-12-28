import CoreGraphics
import Foundation

// SPEC-10: the persistent treemap world. The layout is a pure function of the
// tree — every node stores its children's rects *parent-relative, in the unit
// square*, decided once and revalidated locally — and the viewport is only a
// camera over it. Nothing here depends on the window: resize, pan and zoom are
// camera moves; ticks of a live scan revalidate entries lazily (ε-stable local
// moves) instead of re-rolling the whole tiling.

/// The camera: a world-space viewport rect mapped onto the view. Anisotropic by
/// design — at fit the viewport *is* the world rect, so the map fills the pane
/// and any window/world aspect mismatch is a bounded stretch (re-baked away at
/// the end of a resize, see `TreemapNSView`). View coordinates are top-left
/// oriented points (the historical tile convention; CG flips happen at draw).
struct WorldCamera: Equatable {
    var rect: CGRect

    /// Points per world unit on each axis for a given view size.
    func scale(viewSize: CGSize) -> (sx: CGFloat, sy: CGFloat) {
        (viewSize.width / max(rect.width, .leastNormalMagnitude),
         viewSize.height / max(rect.height, .leastNormalMagnitude))
    }

    func viewToWorld(_ p: CGPoint, viewSize: CGSize) -> CGPoint {
        CGPoint(x: rect.minX + p.x / viewSize.width * rect.width,
                y: rect.minY + p.y / viewSize.height * rect.height)
    }

    func worldToView(_ r: CGRect, viewSize: CGSize) -> CGRect {
        let (sx, sy) = scale(viewSize: viewSize)
        return CGRect(x: (r.minX - rect.minX) * sx,
                      y: (r.minY - rect.minY) * sy,
                      width: r.width * sx,
                      height: r.height * sy)
    }

    /// Zoom by `factor` (> 1 zooms in) keeping the world point under `anchorView`
    /// fixed on screen — the Google Maps invariant.
    mutating func zoom(by factor: CGFloat, anchorView: CGPoint, viewSize: CGSize) {
        let anchor = viewToWorld(anchorView, viewSize: viewSize)
        let f = 1 / factor
        rect = CGRect(x: anchor.x - (anchor.x - rect.minX) * f,
                      y: anchor.y - (anchor.y - rect.minY) * f,
                      width: rect.width * f,
                      height: rect.height * f)
    }

    /// Pan by a view-space delta (points).
    mutating func pan(byView delta: CGSize, viewSize: CGSize) {
        let (sx, sy) = scale(viewSize: viewSize)
        rect.origin.x -= delta.width / sx
        rect.origin.y -= delta.height / sy
    }

    /// The viewport that shows of a folder what this one shows, once the folder has
    /// moved from `old` to `new`: the same share of it, around the same point of it.
    /// What was entirely inside the folder stays inside. `aspect` is the shape the
    /// viewport takes, its own unless the world was re-shaped with the folder.
    func following(_ old: CGRect, to new: CGRect, aspect: CGFloat? = nil) -> CGRect {
        guard old.width > 0, old.height > 0, new.width > 0, new.height > 0,
              rect.width > 0, rect.height > 0 else { return rect }
        let share = (rect.width / old.width) * (rect.height / old.height)
        let shape = aspect ?? rect.width / rect.height
        let w = sqrt(share * new.width * new.height * shape)
        let h = w / shape
        var r = CGRect(x: new.minX + (rect.midX - old.minX) / old.width * new.width - w / 2,
                       y: new.minY + (rect.midY - old.minY) / old.height * new.height - h / 2,
                       width: w, height: h)
        guard old.insetBy(dx: -old.width * 1e-6, dy: -old.height * 1e-6).contains(rect) else { return r }
        // A folder that changed shape can be too narrow for the same view of it.
        r.origin.x = w <= new.width ? min(max(r.minX, new.minX), new.maxX - w) : new.midX - w / 2
        r.origin.y = h <= new.height ? min(max(r.minY, new.minY), new.maxY - h) : new.midY - h / 2
        return r
    }

    /// Whether this viewport is `other`, give or take what a floating-point round
    /// trip or a one-pixel nudge makes of it.
    func isNearly(_ other: CGRect) -> Bool {
        let dx = other.width * 0.005, dy = other.height * 0.005
        return abs(rect.minX - other.minX) <= dx && abs(rect.maxX - other.maxX) <= dx
            && abs(rect.minY - other.minY) <= dy && abs(rect.maxY - other.maxY) <= dy
    }
}

/// Finds what a new draw list has in common with the one on screen, for a morph.
/// Both come from the same depth-first walk, so what follows a tile usually still
/// follows it: the table of the whole list is only built where the two part.
struct TilePairing<Key: Hashable> {
    private let count: Int
    private let key: (Int) -> Key
    private var next = 0
    private var table: [Key: Int]?

    /// `key` names the tile at an index of the list on screen.
    init(count: Int, key: @escaping (Int) -> Key) {
        self.count = count
        self.key = key
    }

    /// Where the list on screen has this tile. Ask in the order of the new list.
    mutating func index(of wanted: Key) -> Int? {
        if next < count, key(next) == wanted {
            next += 1
            return next - 1
        }
        if table == nil {
            var built: [Key: Int] = [:]
            built.reserveCapacity(count)
            for i in 0..<count { built[key(i)] = i }
            table = built
        }
        guard let i = table?[wanted] else { return nil }
        next = i + 1
        return i
    }
}

/// What a coarser view of the same world shows where each tile of a finer one is.
/// Details can then come out of what is on screen during a flight, and sink back
/// into it, instead of popping.
struct TileCover<Key: Hashable> {
    private var table: [Key: Int] = [:]
    /// The answer for the last folder met at each depth: both lists are walked
    /// depth first, so the one above a tile is the one around it.
    private var around: [Int?] = []

    /// `key` names the tile at an index of the coarser list.
    init(count: Int, key: (Int) -> Key) {
        table.reserveCapacity(count)
        for i in 0..<count { table[key(i)] = i }
    }

    /// The coarser tile standing for `wanted`: itself, else `group` (the block its
    /// file is in, the merged tail of its ring), else what stands for its folder.
    /// Ask in the order of the finer list.
    mutating func index(of wanted: Key, group: Key?, depth: Int) -> Int? {
        var found = table[wanted]
        if found == nil, let group { found = table[group] }
        if found == nil, depth > 0, depth <= around.count { found = around[depth - 1] }
        while around.count <= depth { around.append(nil) }
        around[depth] = found
        return found
    }
}

/// What a tile takes from the folders it is in: marking a folder paints its whole
/// region. Climbs once per folder instead of once per tile, for one pass over a
/// draw list.
struct InheritedMark<Mark> {
    /// The mark set on this very folder, if any.
    private let own: (FSNode) -> Mark?
    private var known: [ObjectIdentifier: Mark?] = [:]
    /// Siblings come one after the other.
    private var lastParent: ObjectIdentifier?
    private var lastMark: Mark?

    init(own: @escaping (FSNode) -> Mark?) { self.own = own }

    mutating func mark(for node: FSNode) -> Mark? {
        if let mark = own(node) { return mark }
        guard let parent = node.parent else { return nil }
        let id = ObjectIdentifier(parent)
        if id != lastParent {
            lastMark = inherited(parent)
            lastParent = id
        }
        return lastMark
    }

    private mutating func inherited(_ node: FSNode) -> Mark? {
        let id = ObjectIdentifier(node)
        if let mark = known[id] { return mark }
        var mark = own(node)
        if mark == nil, let parent = node.parent { mark = inherited(parent) }
        known[id] = .some(mark)
        return mark
    }
}

@MainActor
final class TreemapWorld {

    /// A laid-out tile in absolute world coordinates (CGFloat is Double on macOS;
    /// composition happens in full precision — the Float conversion is done
    /// view-side, rebased on the camera).
    struct Tile {
        let rect: CGRect
        let node: FSNode
        let depth: Int
        let isFileBlock: Bool
        let file: FileTileInfo?
        /// Painted under its own children, which hide all of it but the gaps.
        var isUnderlay = false
        /// Set on the tile that stands for the files of `node` its listing leaves
        /// out: what they weigh together. It is a files block, with this size.
        var unlistedBytes: Int64 = 0
    }

    /// Identity of a tile across builds — what the morph pairs on.
    struct TileKey: Hashable {
        let id: ObjectIdentifier
        let isFileBlock: Bool
        let isUnlisted: Bool
        let fileName: String?

        init(_ tile: Tile) {
            id = ObjectIdentifier(tile.node)
            isFileBlock = tile.isFileBlock
            isUnlisted = tile.unlistedBytes > 0
            fileName = tile.file?.name
        }

        /// The block a file of `tile`'s folder is in, for a file; else nothing.
        init?(blockOf tile: Tile) {
            guard tile.file != nil || tile.unlistedBytes > 0 else { return nil }
            id = ObjectIdentifier(tile.node)
            isFileBlock = true
            isUnlisted = false
            fileName = nil
        }
    }

    /// Where the tiles of a new build come from, for a morph. `shown` has, for each,
    /// where the screen has it now, `nil` when it is not there yet. A new tile then
    /// moves with the folder it is in, as if it had always been there: left where it
    /// ends, it would slide over its neighbours while the camera follows the folder.
    static func origins(of tiles: [Tile], shown: [CGRect?]) -> [CGRect] {
        /// The last underlay met at each depth, and where it comes from.
        var around: [(tile: Tile, origin: CGRect)] = []
        return tiles.indices.map { i in
            let tile = tiles[i]
            if around.count > tile.depth + 1 { around.removeSubrange((tile.depth + 1)...) }
            // The files of a block are at the depth of the block.
            if let last = around.last, last.tile.depth == tile.depth,
               !(last.tile.isFileBlock && last.tile.node === tile.node) { around.removeLast() }
            var origin = tile.rect
            if let known = shown[i] {
                origin = known
            } else if let (outer, from) = around.last, outer.rect.width > 0, outer.rect.height > 0 {
                let sx = from.width / outer.rect.width, sy = from.height / outer.rect.height
                origin = CGRect(x: from.minX + (tile.rect.minX - outer.rect.minX) * sx,
                                y: from.minY + (tile.rect.minY - outer.rect.minY) * sy,
                                width: tile.rect.width * sx, height: tile.rect.height * sy)
            }
            if tile.isUnderlay { around.append((tile, origin)) }
            return origin
        }
    }

    struct BuildResult {
        var tiles: [Tile] = []
        /// A file listing was requested but hasn't landed yet — the caller
        /// schedules one follow-up rebuild to pick it up.
        var pendingFiles = false
    }

    /// LOD thresholds, in projected screen points. `expandSide > collapseSide`
    /// is the hysteresis that keeps tiles from popping at the boundary.
    struct LOD {
        var expandSide: CGFloat = 14
        var collapseSide: CGFloat = 8
        var filesSide: CGFloat = 400
        /// Below this a tile is not worth its cost: its folder's own colour shows
        /// through instead. Half the tiles of a large disk are under a point.
        var cullSide: CGFloat = 1
        /// Safety rail against pathological trees; LOD, not this, is the driver.
        var maxDepth: Int = 64
    }

    /// Fraction of the visible rect added on every side when building, so small
    /// pans reuse the built set instead of rebuilding per frame.
    static let buildMargin: CGFloat = 0.25

    // MARK: World state

    /// Abstract world rect: area is normalised (~1e6 units²), aspect follows the
    /// window lazily (re-bake with hysteresis — never mid-drag).
    private(set) var worldSize: CGSize

    private var version: UInt64
    private var rootID: ObjectIdentifier?

    init(aspect: CGFloat = 1.6) {
        self.worldSize = Self.size(forAspect: aspect)
        self.version = 0
    }

    static func size(forAspect aspect: CGFloat) -> CGSize {
        let a = min(max(aspect, 0.2), 5.0)
        return CGSize(width: 1000 * sqrt(a), height: 1000 / sqrt(a))
    }

    var worldBounds: CGRect { CGRect(origin: .zero, size: worldSize) }
    var aspect: CGFloat { worldSize.width / worldSize.height }

    // MARK: Per-node entries (the world's persistent structure)

    /// One node's children layout: items + weights (data half), squarify decisions
    /// (discrete half) and parent-relative unit rects (continuous half).
    private final class Entry {
        var items: [TreemapLayout.Item]
        var weights: [Double]
        var breaks: [Int] = []
        var orientations: [Bool] = []
        /// Children rects relative to the node, in the unit square.
        var unitRects: [CGRect] = []
        /// Version this entry was last validated against (ε check).
        var stamp: UInt64
        /// Snapshot at *decision* time: weight shares and the node's rect aspect.
        /// Drift is measured against these — not the last revalidation — so many
        /// small steps can't walk the tiling arbitrarily far from the shape it
        /// was decided for (the cumulative-drift source of sliver tiles).
        var decisionShares: [Double] = []
        var decisionAspect: CGFloat = 1

        init(items: [TreemapLayout.Item], weights: [Double], stamp: UInt64) {
            self.items = items
            self.weights = weights
            self.stamp = stamp
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    /// LOD hysteresis state: nodes currently expanded.
    private var expanded: Set<ObjectIdentifier> = []
    /// Version whose stale entries were already dropped (see `dropUnvisited`).
    private var sweptVersion: UInt64?
    /// Weight drift (relative to the sibling total) below which an entry keeps
    /// its discrete decisions and only re-flows geometry — the "local moves" ε.
    static let epsilon = 0.02

    // MARK: File-layout LRU (file LOD, generalising SPEC-05)

    private struct FileLayout {
        /// Data version the listing was read at: any change on disk moves it, a
        /// file count alone misses a file that grew, was renamed or replaced.
        var version: UInt64
        let listing: [FileTileInfo]
        let unlisted: Int64
        /// Largest first; `nil` is where the files left out of the listing go.
        let slots: [FileTileInfo?]
        let unitRects: [CGRect]
    }
    private var fileLayouts: [ObjectIdentifier: FileLayout] = [:]
    private var fileLayoutOrder: [ObjectIdentifier] = []
    private static let fileLayoutCap = 64

    // MARK: Synchronisation with the data

    /// Align the world with the current tree state. A root change is a new world
    /// (full reset); a version change only marks entries stale — they revalidate
    /// lazily, locally, on their next visit (ε-stable).
    func sync(root: FSNode, version: UInt64) {
        let rid = ObjectIdentifier(root)
        if rid != rootID {
            entries.removeAll(keepingCapacity: true)
            fileLayouts.removeAll(keepingCapacity: true)
            fileLayoutOrder.removeAll(keepingCapacity: true)
            expanded.removeAll(keepingCapacity: true)
            sweptVersion = nil
            rootID = rid
        }
        self.version = version
    }

    /// Re-decide the whole world at a new aspect (once a pane has taken another
    /// shape, beyond the hysteresis band). The only global re-roll allowed — and
    /// it's animated.
    func rebake(aspect: CGFloat) {
        worldSize = Self.size(forAspect: aspect)
        entries.removeAll(keepingCapacity: true)
        fileLayouts.removeAll(keepingCapacity: true)
        fileLayoutOrder.removeAll(keepingCapacity: true)
    }

    // MARK: Building (the LOD walk)

    /// Produce the drawable tile set for the given camera. Only nodes intersecting
    /// the (margin-inflated) visible rect are walked; expansion is decided on
    /// projected size with hysteresis; entries build/revalidate lazily on visit.
    func build(root: FSNode,
               visible: CGRect,
               scale: (sx: CGFloat, sy: CGFloat),
               lod: LOD = LOD(),
               files: (FSNode) -> [FileTileInfo]?) -> BuildResult {
        var result = BuildResult()
        result.tiles.reserveCapacity(4096)
        let inflated = visible.insetBy(dx: -visible.width * Self.buildMargin,
                                       dy: -visible.height * Self.buildMargin)
        walk(node: root, rect: worldBounds, depth: 0, inflated: inflated, scale: scale,
             lod: lod, files: files, into: &result)
        dropUnvisited()
        return result
    }

    /// Once per data version, forget the entries the walk didn't validate. An
    /// entry holds its node's children, so one left behind by a deleted folder
    /// kept the whole deleted subtree in memory for as long as the scan lived.
    /// A folder that was merely off screen is decided again when it comes back.
    private func dropUnvisited() {
        guard sweptVersion != version else { return }
        sweptVersion = version
        guard entries.contains(where: { $0.value.stamp != version }) else { return }
        entries = entries.filter { $0.value.stamp == version }
        expanded = expanded.filter { entries[$0] != nil }
    }

    private func walk(node: FSNode,
                      rect: CGRect,
                      depth: Int,
                      inflated: CGRect,
                      scale: (sx: CGFloat, sy: CGFloat),
                      lod: LOD,
                      files: (FSNode) -> [FileTileInfo]?,
                      into result: inout BuildResult) {
        guard rect.intersects(inflated) else { return }
        let projMin = min(rect.width * scale.sx, rect.height * scale.sy)
        guard projMin >= lod.cullSide else { return }

        // Hysteresis: expand above expandSide, collapse below collapseSide,
        // keep the previous state in between.
        let id = ObjectIdentifier(node)
        var expand: Bool
        if depth >= lod.maxDepth {
            expand = false
        } else if projMin > lod.expandSide {
            expand = true
        } else if projMin < lod.collapseSide {
            expand = false
        } else {
            expand = expanded.contains(id)
        }
        if depth == 0 { expand = true }   // the root is never an aggregate
        if expand { expanded.insert(id) } else { expanded.remove(id) }

        guard expand else {
            result.tiles.append(Tile(rect: rect, node: node, depth: depth, isFileBlock: false, file: nil))
            return
        }

        let entry = validatedEntry(for: node, rect: rect)
        guard !entry.items.isEmpty else {
            result.tiles.append(Tile(rect: rect, node: node, depth: depth, isFileBlock: false, file: nil))
            return
        }

        // Underlay: the expanded node's own tile, painted *under* its children
        // (painter's order — children come later in the list). Children culled
        // below `cullSide` then show the folder's colour instead of punching a
        // hole to the background — a folder of thousands of sub-pixel children
        // used to read as a black rectangle.
        result.tiles.append(Tile(rect: rect, node: node, depth: depth, isFileBlock: false, file: nil,
                                 isUnderlay: true))

        for i in entry.items.indices {
            let item = entry.items[i]
            let u = entry.unitRects[i]
            let r = CGRect(x: rect.minX + u.minX * rect.width,
                           y: rect.minY + u.minY * rect.height,
                           width: u.width * rect.width,
                           height: u.height * rect.height)
            guard r.intersects(inflated),
                  min(r.width * scale.sx, r.height * scale.sy) >= lod.cullSide else { continue }
            if item.isFileBlock {
                emitFileBlock(node: node, rect: r, depth: depth + 1, scale: scale, lod: lod,
                              files: files, into: &result)
            } else {
                walk(node: item.node, rect: r, depth: depth + 1, inflated: inflated, scale: scale,
                     lod: lod, files: files, into: &result)
            }
        }
    }

    /// The node's own-files block: a single tile below `filesSide`, individual
    /// file tiles above it (file LOD — SPEC-05 generalised to any folder big
    /// enough on screen, laid out inside the block so directories stay put).
    private func emitFileBlock(node: FSNode,
                               rect: CGRect,
                               depth: Int,
                               scale: (sx: CGFloat, sy: CGFloat),
                               lod: LOD,
                               files: (FSNode) -> [FileTileInfo]?,
                               into result: inout BuildResult) {
        let projMin = min(rect.width * scale.sx, rect.height * scale.sy)
        if projMin > lod.filesSide, let layout = fileLayout(for: node, files: files, pending: &result.pendingFiles) {
            // Underlay (see `walk`): culled tiny files show the block, not a hole.
            result.tiles.append(Tile(rect: rect, node: node, depth: depth, isFileBlock: true, file: nil,
                                     isUnderlay: true))
            for i in layout.slots.indices {
                let u = layout.unitRects[i]
                let r = CGRect(x: rect.minX + u.minX * rect.width,
                               y: rect.minY + u.minY * rect.height,
                               width: u.width * rect.width,
                               height: u.height * rect.height)
                guard min(r.width * scale.sx, r.height * scale.sy) >= lod.cullSide else { continue }
                let file = layout.slots[i]
                result.tiles.append(Tile(rect: r, node: node, depth: depth, isFileBlock: file == nil, file: file,
                                         unlistedBytes: file == nil ? layout.unlisted : 0))
            }
            return
        }
        result.tiles.append(Tile(rect: rect, node: node, depth: depth, isFileBlock: true, file: nil))
    }

    /// The files of `node` laid out in the unit square, or `nil` to keep the single
    /// block. An empty answer is never kept: it means "not now" (scan running,
    /// listing in flight or unreadable), and remembering it would hide the files
    /// for good once they can be listed.
    private func fileLayout(for node: FSNode,
                            files: (FSNode) -> [FileTileInfo]?,
                            pending: inout Bool) -> FileLayout? {
        let id = ObjectIdentifier(node)
        if let cached = fileLayouts[id], cached.version == version { return cached }
        guard let listing = files(node) else {
            pending = true                 // in flight — caller re-builds when it lands
            return nil
        }
        let unlisted = TreemapLayout.unlistedBytes(of: node, listing: listing)
        if var kept = fileLayouts[id], kept.unlisted == unlisted, kept.listing == listing {
            kept.version = version         // something else moved
            fileLayouts[id] = kept
            return kept
        }
        let sorted = listing.filter { $0.size > 0 }.sorted { $0.size > $1.size }
        guard !sorted.isEmpty else { return nil }
        var slots: [FileTileInfo?] = sorted
        if unlisted > 0 {
            slots.insert(nil, at: sorted.firstIndex { $0.size < unlisted } ?? sorted.count)
        }
        let weights = slots.map { Double($0?.size ?? unlisted) }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let layout = FileLayout(version: version, listing: listing, unlisted: unlisted, slots: slots,
                                unitRects: TreemapLayout.squarifySorted(weights, into: unit))
        fileLayouts[id] = layout
        fileLayoutOrder.removeAll { $0 == id }
        fileLayoutOrder.append(id)
        if fileLayoutOrder.count > Self.fileLayoutCap {
            fileLayouts.removeValue(forKey: fileLayoutOrder.removeFirst())
        }
        return layout
    }

    // MARK: Entries — lazy build + ε-stable revalidation ("local moves")

    private func validatedEntry(for node: FSNode, rect: CGRect) -> Entry {
        let id = ObjectIdentifier(node)
        if let entry = entries[id] {
            if entry.stamp != version { revalidate(entry, node: node, rect: rect) }
            return entry
        }
        let built = TreemapLayout.buildItems(node: node)
        let entry = Entry(items: built.items, weights: built.weights, stamp: version)
        decide(entry, rect: rect)
        entries[id] = entry
        return entry
    }

    /// The version moved under this entry: rebuild its items and compare against
    /// the *decision-time* snapshot. Same children, shares within ε of the decided
    /// shares, node aspect near the decided aspect, and a placement that still
    /// looks good → keep the discrete decisions and re-flow the continuous
    /// geometry only (bit-stable structure, exact areas). Otherwise re-decide
    /// this node alone — a local move, animated by the caller's morph.
    private func revalidate(_ entry: Entry, node: FSNode, rect: CGRect) {
        let built = TreemapLayout.buildItems(node: node)
        defer { entry.stamp = version }
        let sameSet = built.items.count == entry.items.count && zip(built.items, entry.items).allSatisfy {
            $0.node === $1.node && $0.isFileBlock == $1.isFileBlock
        }
        if sameSet, entry.decisionShares.count == built.weights.count {
            let newTotal = built.weights.reduce(0, +)
            if newTotal > 0 {
                var maxDrift = 0.0
                for i in built.weights.indices {
                    let drift = abs(built.weights[i] / newTotal - entry.decisionShares[i])
                    if drift > maxDrift { maxDrift = drift }
                }
                let aspect = rect.height > 0 ? rect.width / rect.height : 1
                let aspectDrift = aspect / max(entry.decisionAspect, .leastNormalMagnitude)
                if maxDrift <= Self.epsilon, aspectDrift > 0.8, aspectDrift < 1.25 {
                    // Continuous-only refresh: same rows, exact new areas — kept
                    // only while the result still reads as a squarified map.
                    entry.items = built.items
                    entry.weights = built.weights
                    place(entry, rect: rect)
                    if worstTileAspect(entry, rect: rect) <= Self.aspectQualityLimit { return }
                }
            }
        }
        entry.items = built.items
        entry.weights = built.weights
        decide(entry, rect: rect)
    }

    /// Decide rows at this node's *world aspect* (scale-invariant), derive the
    /// parent-relative unit rects, and snapshot the decision context (ε baseline).
    private func decide(_ entry: Entry, rect: CGRect) {
        let decided = TreemapLayout.decideRows(entry.weights, rect: CGRect(origin: .zero, size: rect.size))
        entry.breaks = decided.breaks
        entry.orientations = decided.orientations
        let total = entry.weights.reduce(0, +)
        entry.decisionShares = total > 0 ? entry.weights.map { $0 / total } : []
        entry.decisionAspect = rect.height > 0 ? rect.width / rect.height : 1
        place(entry, rect: rect)
    }

    /// Sliver guard: worst width/height ratio the unit rects produce at this
    /// node's aspect. Above `aspectQualityLimit` the kept decisions are stale
    /// enough to hurt (long thin tiles — ugly and barely clickable): re-decide.
    static let aspectQualityLimit: CGFloat = 5
    private func worstTileAspect(_ entry: Entry, rect: CGRect) -> CGFloat {
        var worst: CGFloat = 1
        for u in entry.unitRects {
            let w = u.width * rect.width
            let h = u.height * rect.height
            guard w > 0, h > 0 else { continue }
            worst = max(worst, max(w / h, h / w))
        }
        return worst
    }

    private func place(_ entry: Entry, rect: CGRect) {
        let placed = TreemapLayout.placeRows(entry.weights,
                                             rect: CGRect(origin: .zero, size: rect.size),
                                             breaks: entry.breaks,
                                             orientations: entry.orientations)
        let w = max(rect.width, .leastNormalMagnitude)
        let h = max(rect.height, .leastNormalMagnitude)
        entry.unitRects = placed.map {
            CGRect(x: $0.minX / w, y: $0.minY / h, width: $0.width / w, height: $0.height / h)
        }
    }

    // MARK: World queries

    /// Absolute world rect of a node: compose the parent-relative rects down the
    /// ancestor chain (entries build on demand along the path). `nil` when the
    /// node isn't reachable from the root (e.g. freed subtree mid-refresh).
    func worldRect(of node: FSNode, root: FSNode) -> CGRect? {
        var chain: [FSNode] = []
        var cur: FSNode? = node
        while let n = cur, n !== root { chain.append(n); cur = n.parent }
        guard cur === root else { return nil }
        var rect = worldBounds
        for child in chain.reversed() {
            let entry = validatedEntry(for: child.parent ?? root, rect: rect)
            guard let i = entry.items.firstIndex(where: { $0.node === child && !$0.isFileBlock })
            else { return nil }
            let u = entry.unitRects[i]
            rect = CGRect(x: rect.minX + u.minX * rect.width,
                          y: rect.minY + u.minY * rect.height,
                          width: u.width * rect.width,
                          height: u.height * rect.height)
        }
        return rect
    }

    /// The viewport that shows `rect` whole, at the world's aspect (so a navigation
    /// never changes the on-screen stretch) and with a little room around it.
    func framing(of rect: CGRect) -> CGRect {
        guard rect.width > 0, rect.height > 0 else { return worldBounds }
        var w = rect.width, h = rect.height
        if w / h > aspect { h = w / aspect } else { w = h * aspect }
        w *= 1.02; h *= 1.02
        return clamped(CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
    }

    /// Keep a viewport inside the world (when smaller) and snap to the whole world
    /// (when it would exceed it). Also bounds the zoom-in so Double math stays sane.
    func clamped(_ viewport: CGRect) -> CGRect {
        var r = viewport
        let wb = worldBounds
        let minW = wb.width / 1_000_000
        if r.width < minW {
            let f = minW / r.width
            r = CGRect(x: r.midX - r.width * f / 2, y: r.midY - r.height * f / 2,
                       width: r.width * f, height: r.height * f)
        }
        if r.width >= wb.width || r.height >= wb.height { return wb }
        if r.minX < wb.minX { r.origin.x = wb.minX }
        if r.minY < wb.minY { r.origin.y = wb.minY }
        if r.maxX > wb.maxX { r.origin.x = wb.maxX - r.width }
        if r.maxY > wb.maxY { r.origin.y = wb.maxY - r.height }
        return r
    }

    /// The folder a viewport is about, which the breadcrumb and the list follow
    /// while the camera moves (`zoomRoot` as a derived value): the deepest one that
    /// fills the view, give or take, about as well as any view this size could be
    /// filled by it.
    ///
    /// Asking for the folder that *contains* the view would not do: a folder rarely
    /// has the shape of the pane, so the view of one always shows some of its
    /// neighbours, and the answer would be an ancestor several levels up.
    ///
    /// It stays `current` as long as the view is still about that one: at the edge of
    /// the world, or for a folder as tall as its parent, the view alone cannot tell.
    func focusNode(root: FSNode, visible: CGRect, current: FSNode? = nil) -> FSNode {
        guard visible.width * 1.001 < worldBounds.width else { return root }
        let middle = CGPoint(x: visible.midX, y: visible.midY)
        var (focus, rect) = (root, worldBounds)
        if let current, let r = worldRect(of: current, root: root),
           framing(of: r).width * 1.001 >= visible.width, fills(visible, r) {
            (focus, rect) = (current, r)
        }
        var node = focus
        var outerWidth = framing(of: rect).width
        for _ in 0..<LOD().maxDepth {
            guard let (child, r) = folder(at: middle, in: node, rect: rect) else { break }
            let ownWidth = framing(of: r).width
            guard ownWidth * 1.001 >= visible.width else { break }
            // Seen through the very same viewport as its parent, it is the parent.
            if visible.width * 1.001 < outerWidth, fills(visible, r) { focus = child }
            (node, rect, outerWidth) = (child, r, ownWidth)
        }
        return focus
    }

    /// Whether `rect` takes up about as much of a viewport as it ever could.
    private func fills(_ visible: CGRect, _ rect: CGRect) -> Bool {
        let shown = rect.intersection(visible)
        guard !shown.isNull else { return false }
        let share = (shown.width / visible.width) * (shown.height / visible.height)
        return share >= 0.6 * min(1, rect.width / visible.width) * min(1, rect.height / visible.height)
    }

    /// The sub-folder of `node` laid out under a world point, and where it is.
    private func folder(at point: CGPoint, in node: FSNode, rect: CGRect) -> (node: FSNode, rect: CGRect)? {
        let entry = validatedEntry(for: node, rect: rect)
        for i in entry.items.indices where !entry.items[i].isFileBlock {
            let u = entry.unitRects[i]
            let r = CGRect(x: rect.minX + u.minX * rect.width,
                           y: rect.minY + u.minY * rect.height,
                           width: u.width * rect.width,
                           height: u.height * rect.height)
            if r.contains(point) { return (entry.items[i].node, r) }
        }
        return nil
    }
}
