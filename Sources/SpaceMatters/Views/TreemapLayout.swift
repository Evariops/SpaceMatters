import CoreGraphics

/// One file rendered as its own tile, inside its folder's block (SPEC-05).
struct FileTileInfo: Equatable {
    let name: String
    let size: Int64      // on-disk bytes (the only metric the map is weighted by)
    let extName: String  // ".png" etc — colours the tile, matches the legend
    /// Apparent-vs-on-disk gap, when notable (sparse image…) — hover pill only.
    let divergence: SizeDivergence?

    init(name: String, size: Int64, extName: String, divergence: SizeDivergence? = nil) {
        self.name = name
        self.size = size
        self.extName = extName
        self.divergence = divergence
    }
}

/// Squarified treemap layout (Bruls, Huizing & van Wijk). Produces tiles whose
/// aspect ratios stay close to 1. The recursion, the level of detail and what is
/// remembered between two builds belong to the worlds (`TreemapWorld`,
/// `SunburstWorld`); this is only what one folder's children weigh, and where
/// they go in one rectangle.
enum TreemapLayout {
    /// One child slot of a folder's layout: a sub-folder, or the folder's own files
    /// as a block (`node` is then the folder itself).
    struct Item {
        let weight: Double
        let node: FSNode
        let isFileBlock: Bool
    }

    /// Build a node's size-independent items, sorted by weight (descending) so the
    /// squarify decisions and placement can run without re-sorting on every frame.
    static func buildItems(node: FSNode) -> (items: [Item], weights: [Double]) {
        var items: [Item] = []
        for child in node.children {
            let w = Double(child.sizeOnDisk)
            if w > 0 { items.append(Item(weight: w, node: child, isFileBlock: false)) }
        }
        let directFiles = Double(node.directFilesPhysical)
        if directFiles > 0 { items.append(Item(weight: directFiles, node: node, isFileBlock: true)) }
        items.sort { $0.weight > $1.weight }
        return (items, items.map(\.weight))
    }

    /// What `node`'s own files weigh beyond those in `listing`, which stops at the
    /// largest ones. Laid out without it, the listed files would fill the whole
    /// block and look bigger than they are.
    ///
    /// Zero as long as no file is missing from the list: the two totals were read at
    /// different moments, and a gap between them is not a file.
    static func unlistedBytes(of node: FSNode, listing: [FileTileInfo]) -> Int64 {
        guard node.directFileCount > Int64(listing.count) else { return 0 }
        return max(0, node.directFilesPhysical - listing.reduce(0) { $0 + $1.size })
    }

    /// The discrete squarify pass: greedily group already-sorted `weights` into rows
    /// and record each row's break index and orientation (does it span the height —
    /// a vertical column — or the width). No rects; that's `placeRows`. Splitting the
    /// decision from the geometry is what lets the geometry rerun continuously under
    /// resize while the decisions stay put.
    static func decideRows(_ weights: [Double], rect: CGRect) -> (breaks: [Int], orientations: [Bool]) {
        var breaks: [Int] = []
        var orientations: [Bool] = []
        let total = weights.reduce(0, +)
        guard total > 0 else { return (breaks, orientations) }
        let scale = (Double(rect.width) * Double(rect.height)) / total

        var w = Double(rect.width)
        var h = Double(rect.height)
        var i = 0
        let n = weights.count
        while i < n {
            let shorter = min(w, h)
            var rowSum = weights[i] * scale
            var rowMax = rowSum
            var rowMin = rowSum
            var k = i + 1
            while k < n {
                let v = weights[k] * scale
                let withNext = worstRatio(rowSum: rowSum + v, maxV: max(rowMax, v), minV: min(rowMin, v), side: shorter)
                let without = worstRatio(rowSum: rowSum, maxV: rowMax, minV: rowMin, side: shorter)
                if withNext <= without {
                    rowSum += v
                    rowMax = max(rowMax, v)
                    rowMin = min(rowMin, v)
                    k += 1
                } else {
                    break
                }
            }
            let thickness = shorter == 0 ? 0 : rowSum / shorter
            let spansHeight = w >= h
            orientations.append(spansHeight)
            breaks.append(k)
            if spansHeight { w -= thickness } else { h -= thickness }
            i = k
        }
        return (breaks, orientations)
    }

    /// The continuous squarify pass: place a *fixed* row decomposition (`breaks` +
    /// `orientations`) inside `rect`, one rect per weight. Replaying a fixed
    /// decomposition on any rect pieces it out exactly and continuously — the whole
    /// point of the split (`decideRows` freezes the shape, this flows the geometry).
    /// At the rect the decomposition was decided on, the output equals `squarifySorted`.
    static func placeRows(_ weights: [Double], rect: CGRect, breaks: [Int], orientations: [Bool]) -> [CGRect] {
        var result = [CGRect](repeating: .zero, count: weights.count)
        let total = weights.reduce(0, +)
        guard total > 0 else { return result }
        let scale = (Double(rect.width) * Double(rect.height)) / total

        var x = Double(rect.minX)
        var y = Double(rect.minY)
        var w = Double(rect.width)
        var h = Double(rect.height)

        var i = 0
        for row in breaks.indices {
            let k = breaks[row]
            let spansHeight = orientations[row]
            var rowSum = 0.0
            for m in i..<k { rowSum += weights[m] * scale }
            let side = spansHeight ? h : w
            let thickness = side <= 0 ? 0 : rowSum / side
            if spansHeight {
                var yy = y
                for m in i..<k {
                    let len = thickness == 0 ? 0 : (weights[m] * scale) / thickness
                    result[m] = CGRect(x: x, y: yy, width: thickness, height: len)
                    yy += len
                }
                x += thickness
                w -= thickness
            } else {
                var xx = x
                for m in i..<k {
                    let len = thickness == 0 ? 0 : (weights[m] * scale) / thickness
                    result[m] = CGRect(x: xx, y: y, width: len, height: thickness)
                    xx += len
                }
                y += thickness
                h -= thickness
            }
            i = k
        }
        return result
    }

    /// Place already-sorted (descending) `weights` inside `rect` in one shot (decide +
    /// place), for what is laid out again as a whole when it changes.
    static func squarifySorted(_ weights: [Double], into rect: CGRect) -> [CGRect] {
        let decided = decideRows(weights, rect: rect)
        return placeRows(weights, rect: rect, breaks: decided.breaks, orientations: decided.orientations)
    }

    /// Lay out `weights` (any positive scale) inside `rect`, returning one rect
    /// per input in input order.
    static func squarify(_ weights: [Double], into rect: CGRect) -> [CGRect] {
        let order = weights.indices.sorted { weights[$0] > weights[$1] }
        let sorted = order.map { weights[$0] }
        let placed = squarifySorted(sorted, into: rect)
        var result = [CGRect](repeating: .zero, count: weights.count)
        for (slot, original) in order.enumerated() { result[original] = placed[slot] }
        return result
    }

    private static func worstRatio(rowSum: Double, maxV: Double, minV: Double, side: Double) -> Double {
        guard rowSum > 0, minV > 0, side > 0 else { return .infinity }
        let s2 = side * side
        let sum2 = rowSum * rowSum
        return max(s2 * maxV / sum2, sum2 / (s2 * minV))
    }
}
