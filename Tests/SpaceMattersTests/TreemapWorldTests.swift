import Testing
import Foundation
@testable import SpaceMatters

/// SPEC-10 property tests: the world's geometry is a pure function of the data
/// (the camera never changes it), entries revalidate ε-locally under version
/// bumps, LOD expansion follows projected size with hysteresis, and the camera
/// math holds its invariants (anchor-fixed zoom, view↔world roundtrip).
@MainActor
@Suite struct TreemapWorldTests {

    /// root ── a (600) / b (300) / 100 B of direct files.
    private func makeTree() -> (root: FSNode, a: FSNode, b: FSNode) {
        let root = FSNode(name: "root", parent: nil)
        let a = FSNode(name: "a", parent: root)
        let b = FSNode(name: "b", parent: root)
        a.finishScan(children: [], filesLogical: 600, filesPhysical: 600, fileCount: 6)
        a.aggPhysical.store(600, ordering: .relaxed)
        a.aggLogical.store(600, ordering: .relaxed)
        b.finishScan(children: [], filesLogical: 300, filesPhysical: 300, fileCount: 3)
        b.aggPhysical.store(300, ordering: .relaxed)
        b.aggLogical.store(300, ordering: .relaxed)
        root.finishScan(children: [a, b], filesLogical: 100, filesPhysical: 100, fileCount: 2)
        root.aggPhysical.store(1000, ordering: .relaxed)
        root.aggLogical.store(1000, ordering: .relaxed)
        return (root, a, b)
    }

    private func build(_ world: TreemapWorld, root: FSNode,
                       scale: CGFloat = 1,
                       visible: CGRect? = nil) -> TreemapWorld.BuildResult {
        world.build(root: root, visible: visible ?? world.worldBounds,
                    scale: (sx: scale, sy: scale), files: { _ in [] })
    }

    // The world is viewport-independent: two builds with different cameras give
    // identical rects for the tiles they share — the anti-"re-roll" guarantee.
    @Test func cameraNeverMovesTheWorld() {
        let (root, a, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)

        let full = build(world, root: root, scale: 1)
        let zoomedVisible = CGRect(x: 0, y: 0,
                                   width: world.worldSize.width / 4,
                                   height: world.worldSize.height / 4)
        let zoomed = build(world, root: root, scale: 8, visible: zoomedVisible)

        let rectsFull = Dictionary(uniqueKeysWithValues: full.tiles.map { (TreemapWorld.TileKey($0), $0.rect) })
        for tile in zoomed.tiles {
            if let r = rectsFull[TreemapWorld.TileKey(tile)] {
                #expect(abs(r.minX - tile.rect.minX) < 1e-9)
                #expect(abs(r.width - tile.rect.width) < 1e-9)
            }
        }
        // worldRect(of:) composes to the same geometry the build emits.
        let aRect = world.worldRect(of: a, root: root)
        let aTile = full.tiles.first { $0.node === a && !$0.isFileBlock }?.rect
        #expect(aRect != nil && aTile != nil)
        if let aRect, let aTile {
            #expect(abs(aRect.minX - aTile.minX) < 1e-9)
            #expect(abs(aRect.width - aTile.width) < 1e-9)
        }
    }

    // ε-revalidation: a version bump with a small weight drift keeps the discrete
    // structure — tiles stay where they were (bounded slide, no re-roll).
    @Test func smallDriftKeepsTheTiling() {
        let (root, a, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let before = build(world, root: root, scale: 1)

        // +1 % on `a` — well under ε.
        a.aggPhysical.store(606, ordering: .relaxed)
        root.aggPhysical.store(1006, ordering: .relaxed)
        world.sync(root: root, version: 2)
        let after = build(world, root: root, scale: 1)

        #expect(after.tiles.count == before.tiles.count)
        let rectsBefore = Dictionary(uniqueKeysWithValues: before.tiles.map { (TreemapWorld.TileKey($0), $0.rect) })
        let slack = world.worldSize.width * 0.05
        for tile in after.tiles {
            guard let r = rectsBefore[TreemapWorld.TileKey(tile)] else { continue }
            #expect(abs(r.minX - tile.rect.minX) < slack)
            #expect(abs(r.minY - tile.rect.minY) < slack)
        }
    }

    // LOD: a scale too small to matter aggregates children; zooming in expands
    // them; sitting back in the hysteresis band keeps the expansion.
    @Test func lodExpansionFollowsProjectedSizeWithHysteresis() {
        let (root, a, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)

        // Children project far below collapseSide → the root (always expanded)
        // renders its underlay + aggregated children, nothing deeper.
        let coarse = build(world, root: root, scale: 0.005)
        #expect(coarse.tiles.count <= 4)
        #expect(coarse.tiles.allSatisfy { $0.file == nil })
        // The underlay comes first — children paint over it.
        #expect(coarse.tiles.first?.node === root)

        // At scale 1 the children are hundreds of points wide → expanded: each
        // leaf is painted under the block of its own files.
        let fine = build(world, root: root, scale: 1)
        #expect(fine.tiles.contains { $0.node === a && $0.isUnderlay })
        #expect(fine.tiles.contains { $0.node === a && $0.isFileBlock })

        // Hysteresis: expansion state persists inside the band. Build at an
        // in-between scale twice; the expanded set must not flap.
        let mid1 = build(world, root: root, scale: 0.011)
        let mid2 = build(world, root: root, scale: 0.011)
        #expect(mid1.tiles.count == mid2.tiles.count)
    }

    // File LOD: once a folder's file block projects large enough, its files
    // become individual tiles laid out inside the block.
    @Test func fileBlockRefinesAtFileLODThreshold() {
        let (root, _, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)

        let files = [
            FileTileInfo(name: "big.bin", size: 70, extName: ".bin"),
            FileTileInfo(name: "small.bin", size: 30, extName: ".bin"),
        ]
        // Only the root's listing resolves; the leaf folders stay aggregate blocks.
        let result = world.build(root: root, visible: world.worldBounds,
                                 scale: (sx: 50, sy: 50),
                                 files: { node in node === root ? files : [] })
        let fileTiles = result.tiles.filter { $0.file != nil }
        #expect(fileTiles.count == 2)
        // File tiles partition their block: no overlap.
        if fileTiles.count == 2 {
            #expect(!fileTiles[0].rect.insetBy(dx: 1e-6, dy: 1e-6).intersects(fileTiles[1].rect))
        }

        // A pending listing (nil) keeps the aggregate block and flags the build
        // so the view schedules a follow-up once the listing lands.
        let freshWorld = TreemapWorld()
        freshWorld.sync(root: root, version: 1)
        let pending = freshWorld.build(root: root, visible: freshWorld.worldBounds,
                                       scale: (sx: 50, sy: 50),
                                       files: { _ in nil })
        #expect(pending.pendingFiles)
        #expect(pending.tiles.contains { $0.isFileBlock })
    }

    // SPEC-05: a folder's own files become tiles once it is large on screen; a
    // sub-folder beside them stays one tile, and nothing is left over when every
    // file is listed. From further away, they are a single block.
    @Test func filesRefineInTheirFolderOnly() {
        let root = FSNode(name: "root", parent: nil)
        let sub = FSNode(name: "sub", parent: root)
        // `sub` carries an aggregate size but no direct files of its own, so it
        // stays a single tile — isolating the refinement of the root's files.
        sub.aggPhysical.store(500, ordering: .relaxed)
        root.finishScan(children: [sub], filesLogical: 400, filesPhysical: 400, fileCount: 2)
        root.aggPhysical.store(900, ordering: .relaxed) // 400 direct + 500 sub
        let files = [FileTileInfo(name: "a.png", size: 300, extName: ".png"),
                     FileTileInfo(name: "b.png", size: 100, extName: ".png")]
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        func tiles(scale: CGFloat) -> [TreemapWorld.Tile] {
            world.build(root: root, visible: world.worldBounds, scale: (sx: scale, sy: scale),
                        files: { $0 === root ? files : [] }).tiles
        }

        let refined = tiles(scale: 1)
        #expect(Set(refined.compactMap { $0.file?.name }) == ["a.png", "b.png"])
        #expect(refined.filter { $0.file != nil }.count == 2)
        #expect(refined.contains { $0.node === sub && $0.file == nil && !$0.isUnderlay })
        #expect(!refined.contains { $0.isFileBlock && !$0.isUnderlay })

        let overview = tiles(scale: 0.1)
        #expect(overview.allSatisfy { $0.file == nil })
        #expect(overview.filter { $0.isFileBlock }.count == 1)
    }

    // A listing stops at the largest files. What it leaves out keeps its own tile,
    // or each listed file would be drawn larger than it is.
    @Test func unlistedFilesKeepTheirShare() {
        let root = FSNode(name: "photos", parent: nil)
        root.finishScan(children: [], filesLogical: 1000, filesPhysical: 1000, fileCount: 100)
        root.aggPhysical.store(1000, ordering: .relaxed)
        let listed = (0..<4).map { FileTileInfo(name: "\($0).raw", size: 100, extName: ".raw") }
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let tiles = world.build(root: root, visible: world.worldBounds, scale: (sx: 1, sy: 1),
                                files: { _ in listed }).tiles.filter { !$0.isUnderlay }
        #expect(tiles.count == 5)
        let whole = world.worldBounds.width * world.worldBounds.height
        for tile in tiles {
            let bytes = tile.file?.size ?? tile.unlistedBytes
            #expect(abs(tile.rect.width * tile.rect.height / whole - CGFloat(bytes) / 1000) < 1e-9)
        }
        let rest = tiles.filter { $0.file == nil }
        #expect(rest.count == 1)
        #expect(rest.first?.isFileBlock == true && rest.first?.unlistedBytes == 600)

        // The rest and the block it is in are two tiles of one folder: the morph,
        // which goes by name, must not take one for the other.
        let all = world.build(root: root, visible: world.worldBounds, scale: (sx: 1, sy: 1),
                              files: { _ in listed }).tiles
        #expect(Set(all.map(TreemapWorld.TileKey.init)).count == all.count)
    }

    // Every file is listed, and they have grown since the folder was read: there is
    // no other file, whatever the difference.
    @Test func aCompleteListingLeavesNoRest() {
        let root = FSNode(name: "logs", parent: nil)
        root.finishScan(children: [], filesLogical: 1000, filesPhysical: 1000, fileCount: 2)
        root.aggPhysical.store(1000, ordering: .relaxed)
        let half = [FileTileInfo(name: "a.log", size: 300, extName: ".log"),
                    FileTileInfo(name: "b.log", size: 200, extName: ".log")]
        #expect(TreemapLayout.unlistedBytes(of: root, listing: half) == 0)
        #expect(TreemapLayout.unlistedBytes(of: root, listing: Array(half.prefix(1))) == 700)
        let over = [FileTileInfo(name: "a.log", size: 5000, extName: ".log")]
        #expect(TreemapLayout.unlistedBytes(of: root, listing: over) == 0)
    }

    // Cumulative drift can't produce slivers: many small weight steps (each a
    // few % — under ε per tick against the *last* baseline, which is exactly how
    // stale decisions used to walk away) end up re-decided, keeping the worst
    // tile aspect bounded by the quality guard.
    @Test func cumulativeDriftKeepsTilesSquarish() {
        let root = FSNode(name: "root", parent: nil)
        var kids: [FSNode] = []
        var sizes: [Int64] = [600, 500, 400, 300, 200, 100]
        for (i, s) in sizes.enumerated() {
            let k = FSNode(name: "k\(i)", parent: root)
            k.finishScan(children: [], filesLogical: s, filesPhysical: s, fileCount: 1)
            k.aggPhysical.store(s, ordering: .relaxed)
            kids.append(k)
        }
        root.finishScan(children: kids, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        root.aggPhysical.store(sizes.reduce(0, +), ordering: .relaxed)

        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        _ = build(world, root: root, scale: 1)

        // 40 ticks: the biggest child triples gradually (~3 % of total per step,
        // ranking preserved) — the shares walk far from the decided ones.
        for step in 1...40 {
            sizes[0] = 600 + Int64(step) * 30
            kids[0].aggPhysical.store(sizes[0], ordering: .relaxed)
            root.aggPhysical.store(sizes.reduce(0, +), ordering: .relaxed)
            world.sync(root: root, version: UInt64(1 + step))
            let result = build(world, root: root, scale: 1)
            var worst: CGFloat = 1
            for tile in result.tiles where tile.node !== root {
                guard tile.rect.width > 0, tile.rect.height > 0 else { continue }
                worst = max(worst, max(tile.rect.width / tile.rect.height,
                                       tile.rect.height / tile.rect.width))
            }
            #expect(worst <= TreemapWorld.aspectQualityLimit + 0.5, "worst aspect \(worst) at step \(step)")
        }
    }

    // focusNode derives the deepest folder containing the viewport.
    @Test func focusNodeFollowsTheCamera() {
        let (root, a, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        _ = build(world, root: root, scale: 1)

        #expect(world.focusNode(root: root, visible: world.worldBounds) === root)
        if let aRect = world.worldRect(of: a, root: root) {
            let inside = aRect.insetBy(dx: aRect.width * 0.2, dy: aRect.height * 0.2)
            #expect(world.focusNode(root: root, visible: inside) === a)
        }
    }

    // Sending the camera to a folder shows some of its neighbours: the pane has
    // another shape. The breadcrumb must still say that folder, not an ancestor.
    @Test func focusNodeIsTheFolderTheCameraWasSentTo() {
        let (root, folders) = makeDeepTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        var framed = 0
        for folder in folders {
            guard let rect = world.worldRect(of: folder, root: root) else { Issue.record("no rect"); continue }
            let view = world.framing(of: rect)
            // A folder as tall as the world is seen through a view of the world.
            guard view != world.worldBounds else { continue }
            framed += 1
            #expect(world.focusNode(root: root, visible: view, current: folder) === folder)
            // Nor does a nudge change what one is looking at.
            let nudged = view.offsetBy(dx: view.width * 0.02, dy: -view.height * 0.02)
            #expect(world.focusNode(root: root, visible: nudged, current: folder) === folder)
            // Coming from elsewhere, a folder its parent hides behind says the parent.
            if let above = folder.parent, let outer = world.worldRect(of: above, root: root),
               world.framing(of: outer).width > view.width * 1.01 {
                #expect(world.focusNode(root: root, visible: view) === folder)
            }
        }
        #expect(framed >= 2)
        // Half on one folder and half on the next: neither, what holds both.
        let (a, b) = (folders[0], folders[1])
        if let ra = world.worldRect(of: a, root: root), let rb = world.worldRect(of: b, root: root) {
            let side = min(ra.width, ra.height, rb.width, rb.height) * 0.5
            let edge = ra.maxX <= rb.minX + 1e-6
                ? CGPoint(x: ra.maxX, y: max(ra.minY, rb.minY) + side / 2)
                : CGPoint(x: max(ra.minX, rb.minX) + side / 2, y: ra.maxY)
            let between = CGRect(x: edge.x - side / 2, y: edge.y - side / 2, width: side, height: side)
            #expect(world.focusNode(root: root, visible: between) === root)
        }
    }

    // Framed, a wide and short folder at the edge of the world is not in the middle
    // of the view: the camera stops at the edge. It is still what the view is about.
    @Test func focusNodeKeepsAFolderAtTheEdge() throws {
        let root = FSNode(name: "root", parent: nil)
        let folders = [("tall", 500), ("wide", 440), ("strip", 60)].map { name, bytes -> FSNode in
            let folder = FSNode(name: name, parent: root)
            folder.finishScan(children: [], filesLogical: Int64(bytes), filesPhysical: Int64(bytes), fileCount: 1)
            folder.aggPhysical.store(Int64(bytes), ordering: .relaxed)
            return folder
        }
        root.finishScan(children: folders, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        root.aggPhysical.store(1000, ordering: .relaxed)
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let strip = folders[2]
        let rect = try #require(world.worldRect(of: strip, root: root))
        let view = world.framing(of: rect)
        #expect(!rect.contains(CGPoint(x: view.midX, y: view.midY)))   // what this is about
        #expect(world.focusNode(root: root, visible: view, current: strip) === strip)
        // Until the camera leaves it for good: up, for its neighbour, or away.
        #expect(world.focusNode(root: root, visible: world.worldBounds, current: strip) === root)
        let next = try #require(world.worldRect(of: folders[1], root: root))
        #expect(world.focusNode(root: root, visible: world.framing(of: next), current: strip) === folders[1])
        #expect(world.focusNode(root: root, visible: next.insetBy(dx: next.width / 4, dy: next.height / 4),
                                current: strip) === folders[1])
    }

    /// root ── a (500) ⊃ a/x (300) ⊃ a/x/y (200) ; b (400), each with files.
    private func makeDeepTree() -> (root: FSNode, folders: [FSNode]) {
        let root = FSNode(name: "root", parent: nil)
        let a = FSNode(name: "a", parent: root), b = FSNode(name: "b", parent: root)
        let x = FSNode(name: "x", parent: a), y = FSNode(name: "y", parent: x)
        func fill(_ node: FSNode, _ children: [FSNode], own: Int64, total: Int64) {
            node.finishScan(children: children, filesLogical: own, filesPhysical: own, fileCount: 1)
            node.aggPhysical.store(total, ordering: .relaxed)
        }
        fill(y, [], own: 200, total: 200)
        fill(x, [y], own: 100, total: 300)
        fill(a, [x], own: 200, total: 500)
        fill(b, [], own: 400, total: 400)
        fill(root, [a, b], own: 100, total: 1000)
        return (root, [a, b, x, y])
    }

    // The map moves when the data does. The camera has to follow the folder it is
    // on, or deleting something in it leaves one looking at its neighbours.
    @Test func cameraFollowsItsFolderWhenTheMapMoves() {
        let root = FSNode(name: "root", parent: nil)
        let work = FSNode(name: "work", parent: root)
        let kids = (0..<6).map { FSNode(name: "k\($0)", parent: work) }
        let others = (0..<5).map { FSNode(name: "o\($0)", parent: root) }
        for (i, kid) in kids.enumerated() { kid.aggPhysical.store(i == 0 ? 600 : 80, ordering: .relaxed) }
        for (i, other) in others.enumerated() { other.aggPhysical.store(Int64(900 - i * 150), ordering: .relaxed) }
        work.finishScan(children: kids, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        work.aggPhysical.store(1000, ordering: .relaxed)
        root.finishScan(children: [work] + others, filesLogical: 0, filesPhysical: 0, fileCount: 0)
        root.aggPhysical.store(4000, ordering: .relaxed)
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        guard let before = world.worldRect(of: work, root: root) else { Issue.record("no rect"); return }
        // One camera on the whole folder, one on a corner of it.
        let whole = WorldCamera(rect: world.framing(of: before))
        let corner = WorldCamera(rect: CGRect(x: before.minX + before.width * 0.05, y: before.minY + before.height * 0.6,
                                              width: before.width * 0.3, height: before.height * 0.3))

        work.removeChild(kids[0])
        work.aggPhysical.store(400, ordering: .relaxed)
        root.aggPhysical.store(3400, ordering: .relaxed)
        world.sync(root: root, version: 2)
        guard let after = world.worldRect(of: work, root: root) else { Issue.record("no rect"); return }
        #expect(!before.insetBy(dx: 1, dy: 1).contains(CGPoint(x: after.midX, y: after.midY))
                || after.width < before.width * 0.9 || after.height < before.height * 0.9)   // it did move

        func share(_ view: CGRect, of folder: CGRect) -> CGFloat {
            let shown = view.intersection(folder)
            return shown.isNull ? 0 : shown.width * shown.height / (view.width * view.height)
        }
        #expect(whole.isNearly(world.framing(of: before)))
        #expect(!corner.isNearly(world.framing(of: before)))
        let followed = corner.following(before, to: after)
        #expect(share(followed, of: after) > 0.999)
        // Same share of the folder, same proportions on screen.
        #expect(abs(followed.width * followed.height / (after.width * after.height) - 0.09) < 1e-6)
        #expect(abs(followed.width / followed.height - corner.rect.width / corner.rect.height) < 1e-6)
    }

    @Test func followingKeepsItsInvariants() {
        let old = CGRect(x: 100, y: 100, width: 200, height: 100)
        // Nothing moved: neither does the camera, wherever it is.
        for rect in [CGRect(x: 120, y: 110, width: 50, height: 30), CGRect(x: 0, y: 0, width: 800, height: 500)] {
            let same = WorldCamera(rect: rect).following(old, to: old)
            #expect(abs(same.minX - rect.minX) < 1e-9 && abs(same.width - rect.width) < 1e-9)
            #expect(abs(same.minY - rect.minY) < 1e-9 && abs(same.height - rect.height) < 1e-9)
        }
        // A folder turned from wide to narrow: the view of it is still centred on it.
        let wide = WorldCamera(rect: CGRect(x: 110, y: 105, width: 180, height: 90))
        let narrow = CGRect(x: 500, y: 300, width: 50, height: 400)
        let view = wide.following(old, to: narrow)
        #expect(abs(view.midX - narrow.midX) < 1e-9)
        #expect(view.minY >= narrow.minY && view.maxY <= narrow.maxY)
        // Another shape for the world gives the viewport that shape.
        #expect(abs({ $0.width / $0.height }(wide.following(old, to: narrow, aspect: 2.5)) - 2.5) < 1e-9)
        // A folder without an area anchors nothing.
        #expect(wide.following(.zero, to: narrow) == wide.rect)
        #expect(wide.following(old, to: .zero) == wide.rect)
    }

    // Pairs by name, in any order, whether the lists part or not.
    @Test func pairingFindsWhatBothListsHave() {
        func pairs(_ old: [String], _ new: [String]) -> [Int?] {
            var pairing = TilePairing(count: old.count) { old[$0] }
            return new.map { pairing.index(of: $0) }
        }
        #expect(pairs(["a", "b", "c"], ["a", "b", "c"]) == [0, 1, 2])
        #expect(pairs(["a", "b", "c", "d"], ["a", "x", "c", "d", "b"]) == [0, nil, 2, 3, 1])
        #expect(pairs([], ["a"]) == [nil])
        #expect(pairs(["a", "b"], []) == [])
    }

    // A tile that was not on screen moves with the folder it is in; one that was
    // comes from where it was.
    @Test func newTilesMoveWithTheirFolder() {
        let (root, folders) = makeDeepTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let tiles = build(world, root: root, scale: 1).tiles
        let (a, x) = (folders[0], folders[2])
        #expect(tiles.contains { $0.node === x })
        // The map as it is, except that `a` was half the size, in a corner.
        func shrunk(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX / 2, y: r.minY / 2, width: r.width / 2, height: r.height / 2)
        }
        let shown: [CGRect?] = tiles.map { tile in
            if tile.node === a, !tile.isFileBlock { return shrunk(tile.rect) }
            var node: FSNode? = tile.node
            while let n = node, n !== a { node = n.parent }
            return node == nil ? tile.rect : nil
        }
        let origins = TreemapWorld.origins(of: tiles, shown: shown)
        for (i, tile) in tiles.enumerated() {
            var expected = tile.rect
            var node: FSNode? = tile.node
            while let n = node, n !== a { node = n.parent }
            if node != nil { expected = shrunk(tile.rect) }
            #expect(abs(origins[i].minX - expected.minX) < 1e-6 && abs(origins[i].maxY - expected.maxY) < 1e-6)
        }
        // Nothing around it, nothing to follow: in place.
        #expect(TreemapWorld.origins(of: Array(tiles.prefix(1)), shown: [nil]) == [tiles[0].rect])
    }

    // Each detail knows what stands for it from further away.
    @Test func detailsKnowTheirCover() {
        let (root, _) = makeDeepTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let coarse = build(world, root: root, scale: 0.02).tiles
        let fine = build(world, root: root, scale: 1).tiles
        #expect(fine.count > coarse.count)
        func holds(_ outer: CGRect, _ r: CGRect) -> Bool {
            r.minX > outer.minX - 1e-6 && r.maxX < outer.maxX + 1e-6
                && r.minY > outer.minY - 1e-6 && r.maxY < outer.maxY + 1e-6
        }
        var hidden = 0
        var cover = TileCover(count: coarse.count) { TreemapWorld.TileKey(coarse[$0]) }
        for tile in fine {
            let i = cover.index(of: TreemapWorld.TileKey(tile), group: .init(blockOf: tile), depth: tile.depth)
            guard let i else { Issue.record("no cover for \(tile.node.name)"); continue }
            if coarse.contains(where: { TreemapWorld.TileKey($0) == TreemapWorld.TileKey(tile) }) {
                #expect(TreemapWorld.TileKey(coarse[i]) == TreemapWorld.TileKey(tile))
                continue
            }
            hidden += 1
            // The cover is there, around the tile, and no deeper folder is.
            #expect(holds(coarse[i].rect, tile.rect))
            #expect(!coarse.contains { $0.depth > coarse[i].depth && holds($0.rect, tile.rect) })
        }
        #expect(hidden >= 2)
    }

    // Marking a folder paints everything in it, up to the next mark below.
    @Test func marksAreInherited() {
        let (root, folders) = makeDeepTree()
        let (a, b, x, y) = (folders[0], folders[1], folders[2], folders[3])
        let marks = [ObjectIdentifier(a): "review", ObjectIdentifier(y): "keep"]
        var inherited = InheritedMark { marks[ObjectIdentifier($0)] }
        #expect(inherited.mark(for: root) == nil)
        #expect(inherited.mark(for: x) == "review")
        #expect(inherited.mark(for: y) == "keep")
        #expect(inherited.mark(for: b) == nil)
        #expect(inherited.mark(for: a) == "review")
        #expect(inherited.mark(for: x) == "review")
    }

    // Camera invariants: view↔world roundtrip, and zoom keeps the anchor fixed.
    @Test func cameraMathHoldsItsInvariants() {
        var cam = WorldCamera(rect: CGRect(x: 100, y: 50, width: 800, height: 500))
        let viewSize = CGSize(width: 400, height: 250)

        let p = CGPoint(x: 123, y: 77)
        let w = cam.viewToWorld(p, viewSize: viewSize)
        let back = cam.worldToView(CGRect(origin: w, size: .zero), viewSize: viewSize)
        #expect(abs(back.origin.x - p.x) < 1e-9)
        #expect(abs(back.origin.y - p.y) < 1e-9)

        let anchorWorldBefore = cam.viewToWorld(p, viewSize: viewSize)
        cam.zoom(by: 2.5, anchorView: p, viewSize: viewSize)
        let anchorWorldAfter = cam.viewToWorld(p, viewSize: viewSize)
        #expect(abs(anchorWorldBefore.x - anchorWorldAfter.x) < 1e-9)
        #expect(abs(anchorWorldBefore.y - anchorWorldAfter.y) < 1e-9)
        #expect(abs(cam.rect.width - 800 / 2.5) < 1e-9)
    }

    // Deep-zoom precision: a viewport a millionth of the world still roundtrips
    // exactly in Double (the Float conversion is camera-rebased view-side).
    @Test func deepZoomPrecisionHolds() {
        let world = TreemapWorld()
        let tiny = CGRect(x: world.worldSize.width * 0.7,
                          y: world.worldSize.height * 0.3,
                          width: world.worldSize.width / 1_000_000,
                          height: world.worldSize.height / 1_000_000)
        let cam = WorldCamera(rect: tiny)
        let viewSize = CGSize(width: 1000, height: 700)
        let p = CGPoint(x: 500, y: 350)
        let w = cam.viewToWorld(p, viewSize: viewSize)
        let back = cam.worldToView(CGRect(origin: w, size: .zero), viewSize: viewSize)
        #expect(abs(back.origin.x - p.x) < 1e-6)
        #expect(abs(back.origin.y - p.y) < 1e-6)
    }

    /// The file names drawn for `root`'s own block, when `files` answers `listing`.
    private func drawnFiles(_ world: TreemapWorld, root: FSNode, listing: [FileTileInfo]) -> [String] {
        world.build(root: root, visible: world.worldBounds, scale: (sx: 50, sy: 50),
                    files: { node in node === root ? listing : [] })
            .tiles.compactMap { $0.file?.name }
    }

    // An empty listing means "not now" (scan running, folder still being read).
    // Remembering it hid the files for as long as the folder's count held.
    @Test func emptyListingIsNotRemembered() {
        let (root, _, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        #expect(drawnFiles(world, root: root, listing: []).isEmpty)
        let listing = [FileTileInfo(name: "x.bin", size: 100, extName: ".bin")]
        #expect(drawnFiles(world, root: root, listing: listing) == ["x.bin"])
    }

    // One file replaced by another: same count, other content.
    @Test func listingFollowsTheDataNotTheFileCount() {
        let (root, _, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let old = [FileTileInfo(name: "old.log", size: 90, extName: ".log"),
                   FileTileInfo(name: "b.bin", size: 10, extName: ".bin")]
        #expect(drawnFiles(world, root: root, listing: old) == ["old.log", "b.bin"])
        let new = [FileTileInfo(name: "b.bin", size: 10, extName: ".bin"),
                   FileTileInfo(name: "new.iso", size: 900, extName: ".iso")]
        world.sync(root: root, version: 2)
        #expect(drawnFiles(world, root: root, listing: new) == ["new.iso", "b.bin"])
    }

    // A deleted folder leaves memory with its whole subtree at the next version.
    @Test func deletedSubtreeIsReleased() {
        let (root, a, _) = makeTree()
        let world = TreemapWorld()
        weak var gone: FSNode?
        do {
            let doomed = FSNode(name: "doomed", parent: a)
            let inside = FSNode(name: "inside", parent: doomed)
            inside.aggPhysical.store(400, ordering: .relaxed)
            doomed.finishScan(children: [inside], filesLogical: 0, filesPhysical: 0, fileCount: 0)
            doomed.aggPhysical.store(400, ordering: .relaxed)
            a.finishScan(children: [doomed], filesLogical: 200, filesPhysical: 200, fileCount: 2)
            gone = inside
            world.sync(root: root, version: 1)
            #expect(build(world, root: root).tiles.contains { $0.node === inside })
            a.removeChild(doomed)
        }
        #expect(gone != nil)   // still held by the layout of the version on screen
        a.aggPhysical.store(200, ordering: .relaxed)
        root.aggPhysical.store(600, ordering: .relaxed)
        world.sync(root: root, version: 2)
        _ = build(world, root: root)
        let released = gone == nil   // a plain Bool: printing a survivor would read its freed parent
        #expect(released)
    }

    // The brightness reference is the biggest tile one can see. A folder painted
    // under its children is flagged, or the scan root would win every time.
    @Test func foldersUnderTheirChildrenAreUnderlays() {
        let (root, a, _) = makeTree()
        let world = TreemapWorld()
        world.sync(root: root, version: 1)
        let tiles = build(world, root: root).tiles
        #expect(tiles.first { $0.node === root && !$0.isFileBlock }?.isUnderlay == true)
        let biggest = tiles.filter { !$0.isUnderlay }.max { $0.node.sizeOnDisk < $1.node.sizeOnDisk }
        #expect(tiles.contains { !$0.isUnderlay && $0.node === a })
        #expect(biggest?.isFileBlock == true || biggest?.node === a)
    }
}
