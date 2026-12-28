import SwiftUI
import AppKit
import QuartzCore

/// Treemap view (SPEC-10). The tiles live in a persistent *world* (`TreemapWorld`)
/// and the view looks at it through a camera. Resize, pan and zoom are camera moves
/// (no relayout); navigation is map-like (scroll or drag to pan, pinch/wheel to zoom,
/// double click to dive); detail follows the camera (projected-size LOD); and every
/// structural change of the world is morph-animated instead of teleporting.
struct TreemapView: View {
    let controller: ScanController
    /// Shows why a Move to Trash asked from the map removed nothing.
    let reportError: (String) -> Void

    var body: some View {
        if let renderer = TreemapMetalRenderer.shared {
            MapSurface(controller: controller, label: "Treemap", reportError: reportError) {
                TreemapNSView(renderer: renderer)
            }
        } else {
            MapUnavailableView()
        }
    }
}

/// The drawn treemap: tiles from the persistent `TreemapWorld`, rendered by the GPU
/// through the camera of `MapNSView`.
final class TreemapNSView: MapNSView {
    private let renderer: TreemapMetalRenderer
    private let world = TreemapWorld()

    /// A draw list (world coordinates) and its GPU twin (floats, relative to `origin`
    /// so that they stay precise at any zoom).
    private struct Drawing {
        var tiles: [TreemapWorld.Tile] = []
        var looks: [MapLook] = []
        var instances: [TileInstance] = []
        var origin = CGPoint.zero
        /// The viewport it was made for; it covers a margin around it (`reach`).
        var view = CGRect.zero
        var reach = CGRect.zero
        var scale: (sx: CGFloat, sy: CGFloat) = (1, 1)
        /// Brightness follows size relative to the biggest tile in view.
        var gain = 1.0
    }
    private var drawing = Drawing()
    /// Where each tile of `drawing` comes from, while it morphs.
    private var previous: [TileInstance]?
    /// The gain `drawing` fades from.
    private var previousGain: Double?
    /// What the flight under way lands on.
    private var arrival: Drawing?
    /// What the coordinates of the tiles on the GPU are relative to.
    private var uploadOrigin = CGPoint.zero

    /// The folder the map is on: what the camera follows when the map moves.
    private struct Focus {
        let node: FSNode
        let depth: Int
        /// Where it is, or the first folder above it that has a place on the map.
        let rect: CGRect
    }
    private var focus: Focus?
    /// The camera was moved by hand since `focus` was worked out.
    private var isFocusStale = false
    /// Debounced camera-settle work: tell the breadcrumb.
    private var focusWork: DispatchWorkItem?

    private static let morphDuration: CFTimeInterval = 0.22
    private static let flightDuration: CFTimeInterval = 0.5
    /// Aspect drift (view vs world) beyond which the world is laid out again at the
    /// aspect of the view. Below it, the bounded stretch is kept — decisions stay put.
    private static let aspectHysteresis: CGFloat = 0.10

    private var backgroundComps = SIMD4<Float>(0, 0, 0, 1)
    private var borderComps = SIMD4<Float>(0, 0, 0, 0.45)

    init(renderer: TreemapMetalRenderer) {
        self.renderer = renderer
        super.init(device: renderer.device)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func themeChanged(_ theme: Theme) {
        layer?.backgroundColor = NSColor(theme.treemapBackground).cgColor
        overlay.setAccent(NSColor(theme.accent).withAlphaComponent(0.9).cgColor)
        backgroundComps = MapColors.components(theme.treemapBackground)
        borderComps = MapColors.components(theme.treemapBorder)
    }

    // MARK: Camera

    override var wholeView: CGRect { world.worldBounds }

    override func clamped(_ viewport: CGRect) -> CGRect { world.clamped(viewport) }

    override var homeView: CGRect { focus.map { world.framing(of: $0.rect) } ?? wholeView }

    private func locate(_ node: FSNode, root: FSNode) -> Focus {
        var depth = 0
        var above = node.parent
        while let n = above { depth += 1; above = n.parent }
        var shown: FSNode? = node
        while let n = shown {
            if let rect = world.worldRect(of: n, root: root), rect.width > 0, rect.height > 0 {
                return Focus(node: node, depth: depth, rect: rect)
            }
            shown = n.parent
        }
        return Focus(node: node, depth: depth, rect: world.worldBounds)
    }

    private func framing(of focus: Focus, root: FSNode) -> CGRect {
        focus.node === root ? world.worldBounds : world.framing(of: focus.rect)
    }

    // MARK: Drawing the world

    /// The tiles for a viewport and their colours.
    private func makeDrawing(for view: CGRect, scale: (sx: CGFloat, sy: CGFloat)? = nil,
                             _ inputs: MapInputs, root: FSNode) -> Drawing {
        var new = Drawing()
        new.view = view
        new.scale = scale ?? WorldCamera(rect: view).scale(viewSize: bounds.size)
        new.reach = view.insetBy(dx: -view.width * TreemapWorld.buildMargin,
                                 dy: -view.height * TreemapWorld.buildMargin)
        new.origin = new.reach.origin
        new.tiles = world.build(root: root, visible: view, scale: new.scale, files: { [weak self] in
            self?.files(of: $0)
        }).tiles
        color(&new, inputs)
        return new
    }

    private func color(_ drawing: inout Drawing, _ inputs: MapInputs) {
        var painter = MapPainter(inputs)
        var largest: Int64 = 1
        drawing.looks.removeAll(keepingCapacity: true)
        drawing.looks.reserveCapacity(drawing.tiles.count)
        for tile in drawing.tiles {
            let bytes = Self.bytes(of: tile)
            // An underlay is as big as everything on top of it: measured against
            // the scan root's, every tile of a zoomed-in folder is equally dark.
            if !tile.isUnderlay { largest = max(largest, bytes) }
            drawing.looks.append(painter.look(tile.node, file: tile.file, bytes: bytes))
        }
        drawing.gain = MapPainter.gain(for: largest)
        drawing.instances.removeAll(keepingCapacity: true)
        drawing.instances.reserveCapacity(drawing.tiles.count)
        for (tile, look) in zip(drawing.tiles, drawing.looks) {
            var instance = TileInstance(origin: .zero, size: .zero, color: .zero)
            instance.place(tile.rect, from: drawing.origin)
            instance.paint = painter.paint(look, gain: drawing.gain)
            drawing.instances.append(instance)
        }
    }

    private static func bytes(of tile: TreemapWorld.Tile) -> Int64 {
        if let file = tile.file { return file.size }
        if tile.unlistedBytes > 0 { return tile.unlistedBytes }
        return tile.isFileBlock ? tile.node.directFilesPhysical : tile.node.sizeOnDisk
    }

    private func paints(of drawing: Drawing, gain: Double, _ inputs: MapInputs) -> [SIMD4<Float>] {
        let painter = MapPainter(inputs)
        return drawing.looks.map { painter.paint($0, gain: gain) }
    }

    /// The brightness on screen now, mid-fade included.
    private var shownGain: Double {
        guard let transition else { return drawing.gain }
        let end = arrival?.gain ?? drawing.gain
        return (previousGain ?? end) + (end - (previousGain ?? end)) * transition.progress
    }

    /// The tiles as they are on screen now, mid-morph included.
    private var shownInstances: [TileInstance] {
        guard let previous, let transition, previous.count == drawing.instances.count else { return drawing.instances }
        let t = Float(transition.progress)
        return zip(previous, drawing.instances).map { $0.mixed(with: $1, t) }
    }

    private func upload() {
        uploadOrigin = drawing.origin
        renderer.upload(instances: drawing.instances, previous: previous)
    }

    override func clear() {
        focusWork?.cancel()
        drawing = Drawing()
        previous = nil
        previousGain = nil
        arrival = nil
        focus = nil
        upload()
    }

    override func render(progress: Float) -> Bool {
        let viewport = camera.rect.offsetBy(dx: -uploadOrigin.x, dy: -uploadOrigin.y)
        return renderer.draw(
            into: metalLayer,
            camera: Camera.ortho(viewport: viewport),
            pointsPerUnit: camera.scale(viewSize: bounds.size),
            morph: progress,
            clearColor: backgroundComps,
            borderColor: borderComps)
    }

    // MARK: Changes

    override func reset(_ inputs: MapInputs, root: FSNode) {
        focusWork?.cancel()
        isFocusStale = false
        world.sync(root: root, version: inputs.version)
        if isAspectOff { world.rebake(aspect: bounds.width / bounds.height) }
        // A view (re)created while zoomed — a map-mode switch, typically — must land
        // on the zoomed folder, not the whole world: the breadcrumb, the list and the
        // other projection all point there.
        let here = locate(inputs.zoomRoot ?? root, root: root)
        focus = here
        camera.rect = framing(of: here, root: root)
        drawing = makeDrawing(for: camera.rect, inputs, root: root)
        previous = nil
        previousGain = nil
        upload()
    }

    override func refresh(_ inputs: MapInputs, root: FSNode, animated: Bool) -> Bool {
        relayout(inputs, root: root, animated: animated) {
            world.sync(root: root, version: inputs.version)
        }
    }

    private var isAspectOff: Bool {
        abs(bounds.width / bounds.height / world.aspect - 1) > Self.aspectHysteresis
    }

    /// A pane that has taken another shape lays the world out again at that shape —
    /// the one global re-decide allowed, and it morphs (SPEC-10 §3.1).
    override func sizeSettled(_ inputs: MapInputs, root: FSNode, animated: Bool) -> Bool {
        guard isAspectOff else { return false }
        let aspect = bounds.width / bounds.height
        let before = world.aspect
        return relayout(inputs, root: root, animated: animated) {
            world.rebake(aspect: aspect)
        } && world.aspect != before
    }

    /// Let the world move — its data or its shape — without losing what one is
    /// looking at: the camera goes with the folder it is on. Returns whether there is
    /// anything new to see.
    private func relayout(_ inputs: MapInputs, root: FSNode, animated: Bool, _ change: () -> Void) -> Bool {
        if isFocusStale || focus == nil { deriveFocus(root: root) }
        let before = focus ?? Focus(node: root, depth: 0, rect: world.worldBounds)
        let goal = self.goal
        let wasFramed = WorldCamera(rect: goal).isNearly(framing(of: before, root: root))
        let oldAspect = world.aspect
        change()
        // A folder read again is another node at the same place. One that is gone
        // leaves the map on what is left above it.
        let node = isInTree(before.node) ? before.node : inputs.zoomRoot ?? root
        let after = locate(node, root: root)
        focus = after
        let end = wasFramed || after.depth < before.depth
            ? framing(of: after, root: root)
            : world.clamped(WorldCamera(rect: goal).following(
                before.rect, to: after.rect, aspect: world.aspect == oldAspect ? nil : world.aspect))

        // The same viewport as last time if nothing moved: drawn for another one, the
        // same tiles would not compare.
        let stays = WorldCamera(rect: end).isNearly(goal) && !needsRebuild(at: end)
            && world.aspect == oldAspect
        var new = makeDrawing(for: stays ? drawing.view : end, scale: stays ? drawing.scale : nil,
                              inputs, root: root)
        if stays, new.instances.count == drawing.instances.count,
           zip(new.instances, drawing.instances).allSatisfy({ $0.looksLike($1, scale: drawing.scale) }) {
            // Other nodes perhaps, but nothing to see: whatever moves goes on moving.
            drawing.tiles = new.tiles
            drawing.looks = new.looks
            return false
        }
        if animated {
            previous = morph(from: drawing, shown: shownInstances, to: &new)
            previousGain = nil
            drawing = new
            upload()
            begin(Self.morphDuration, camera: end == camera.rect ? nil : (camera.rect, end))
        } else {
            endTransition()
            previous = nil
            previousGain = nil
            camera.rect = end
            drawing = new
            upload()
        }
        return true
    }

    /// Where every tile of `new` starts from: where the screen has it, or in the
    /// folder it appears in, wherever the screen has that one.
    private func morph(from old: Drawing, shown: [TileInstance], to new: inout Drawing) -> [TileInstance] {
        var pairing = TilePairing(count: old.tiles.count) { TreemapWorld.TileKey(old.tiles[$0]) }
        let pairs = new.tiles.map { pairing.index(of: TreemapWorld.TileKey($0)) }
        let origins = TreemapWorld.origins(of: new.tiles, shown: pairs.map { pair in
            pair.map { shown[$0].rect(from: old.origin) }
        })
        var result = new.instances
        for i in result.indices {
            result[i].place(origins[i], from: new.origin)
            if let pair = pairs[i] { result[i].paint = shown[pair].paint }
        }
        return result
    }

    override func needsRebuild(at viewport: CGRect) -> Bool {
        let scale = WorldCamera(rect: viewport).scale(viewSize: bounds.size)
        let drift = max(scale.sx / drawing.scale.sx, scale.sy / drawing.scale.sy)
        return !drawing.reach.contains(viewport) || drift > 1.3 || drift < 0.77
    }

    override func rebuildForCamera(_ inputs: MapInputs, root: FSNode) {
        let shown = shownGain
        arrival = nil
        drawing = makeDrawing(for: camera.rect, inputs, root: root)
        fade(from: shown, inputs)
    }

    /// Show `drawing` from the brightness on screen to its own. The world does not
    /// move with the camera, but the biggest tile in view, which brightness is
    /// measured against, may just have left it.
    private func fade(from shown: Double, _ inputs: MapInputs) {
        previous = nil
        previousGain = nil
        if canAnimate, abs(shown / drawing.gain - 1) > 0.004 {
            var start = drawing.instances
            for (i, paint) in paints(of: drawing, gain: shown, inputs).enumerated() { start[i].paint = paint }
            previous = start
            previousGain = shown
        }
        upload()
        if previous != nil { begin(Self.morphDuration) } else { endTransition() }
    }

    override func repaint(_ inputs: MapInputs) {
        // A morph under way goes on; what it started from is painted over too.
        let start = previous
        color(&drawing, inputs)
        if var start, start.count == drawing.instances.count {
            for i in start.indices { start[i].paint = drawing.instances[i].paint }
            previous = start
        }
        previousGain = nil
        upload()
    }

    override func settle() {
        guard arrival != nil || previous != nil else { return }
        if let arrival { drawing = arrival }
        arrival = nil
        previous = nil
        previousGain = nil
        upload()
    }

    // MARK: Navigation (SPEC-10 M2 — the map)

    /// Explicit navigation (double-click, outline, breadcrumb, menu): an animated
    /// camera fit — the world does not move.
    override func navigate(_ inputs: MapInputs, root: FSNode, dataChanged: Bool, animated: Bool) {
        focusWork?.cancel()
        isFocusStale = false
        if dataChanged {
            _ = refresh(inputs, root: root, animated: false)
        }
        let target = locate(inputs.zoomRoot ?? root, root: root)
        focus = target
        let end = framing(of: target, root: root)
        guard end != camera.rect else { return }
        guard animated else {
            endTransition()
            camera.rect = end
            drawing = makeDrawing(for: end, inputs, root: root)
            previous = nil
            previousGain = nil
            upload()
            return
        }
        if needsRebuild(at: end) { takeOff(for: end, inputs, root: root) } else { settle() }
        begin(Self.flightDuration, camera: (camera.rect, end), isFlight: true)
    }

    /// Have the tiles of the arrival before leaving. The camera used to fly over what
    /// was drawn for the departure: a zoom out crossed the void, a dive went into
    /// tiles without details, and the arrival popped in on landing.
    ///
    /// The coarser of the two drawings lies underneath, the finer one on top. Details
    /// come out of the colour of the tile that stood for them, or sink back into it.
    private func takeOff(for end: CGRect, _ inputs: MapInputs, root: FSNode) {
        let shown = shownGain
        let here = drawing
        let there = makeDrawing(for: end, inputs, root: root)
        let herePaint = paints(of: here, gain: shown, inputs)
        let therePaint = there.instances.map(\.paint)
        var scene = Scene(origin: here.view.width < there.view.width ? here.origin : there.origin)
        if there.reach.contains(here.view) {
            scene.add(there, from: paints(of: there, gain: shown, inputs), to: therePaint)
            scene.add(here, from: herePaint, to: covered(here, by: there, therePaint), onTop: true)
        } else if here.reach.contains(there.view) {
            scene.add(here, from: herePaint, to: paints(of: here, gain: there.gain, inputs))
            scene.add(there, from: covered(there, by: here, herePaint), to: therePaint, onTop: true)
        } else {
            // From one place to another: what lies between them, underneath both.
            let wide = makeDrawing(for: world.clamped(here.view.union(there.view)), inputs, root: root)
            scene.add(wide, from: paints(of: wide, gain: shown, inputs), to: paints(of: wide, gain: there.gain, inputs))
            scene.add(here, from: herePaint, to: paints(of: here, gain: there.gain, inputs), onTop: true)
            scene.add(there, from: paints(of: there, gain: shown, inputs), to: therePaint, onTop: true)
        }
        arrival = there
        previous = nil
        previousGain = shown
        uploadOrigin = scene.origin
        renderer.upload(instances: scene.end, previous: scene.start)
    }

    /// Both ends of the flight, in one list.
    private struct Scene {
        let origin: CGPoint
        var start: [TileInstance] = []
        var end: [TileInstance] = []

        /// A drawing on top of another must leave alone what it does not know: the
        /// underlay of a folder that sticks out of its view hides everything beyond.
        mutating func add(_ drawing: Drawing, from: [SIMD4<Float>], to: [SIMD4<Float>], onTop: Bool = false) {
            for i in drawing.tiles.indices {
                let tile = drawing.tiles[i]
                if onTop, tile.isUnderlay, !drawing.reach.contains(tile.rect) { continue }
                var instance = drawing.instances[i]
                instance.place(tile.rect, from: origin)
                instance.paint = from[i]
                start.append(instance)
                instance.paint = to[i]
                end.append(instance)
            }
        }
    }

    /// For each tile of `fine`, the paint of the tile of `coarse` it is in.
    private func covered(_ fine: Drawing, by coarse: Drawing, _ paint: [SIMD4<Float>]) -> [SIMD4<Float>] {
        var cover = TileCover(count: coarse.tiles.count) { TreemapWorld.TileKey(coarse.tiles[$0]) }
        return fine.tiles.indices.map { i in
            let tile = fine.tiles[i]
            let index = cover.index(of: TreemapWorld.TileKey(tile), group: TreemapWorld.TileKey(blockOf: tile),
                                    depth: tile.depth)
            return index.map { paint[$0] } ?? fine.instances[i].paint
        }
    }

    // MARK: The folder the camera is on

    private func deriveFocus(root: FSNode) {
        let node = world.focusNode(root: root, visible: camera.rect, current: focus?.node)
        focus = locate(node, root: root)
        isFocusStale = false
    }

    /// Once the camera has settled, the breadcrumb and the list follow the map
    /// (`zoomRoot` as a derived value). Not after a navigation: that one said where
    /// the map is.
    override func cameraMovedByHand() {
        isFocusStale = true
        focusWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let inputs = self.inputs, let root = self.scanRoot else { return }
            if self.isFocusStale { self.deriveFocus(root: root) }
            guard let focus = self.focus else { return }
            inputs.controller.cameraDidFocus(focus.node)
            self.reportCamera()
        }
        focusWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    // MARK: Overlay

    override func fillsView(_ shape: MapShape) -> Bool {
        guard case .rect(let rect) = shape else { return false }
        return rect.contains(camera.rect)
    }

    /// The tile of the selection, or of the first folder around it that is large
    /// enough to have one.
    override func shape(of node: FSNode, file: String?, root: FSNode) -> MapShape? {
        let drawing = arrival ?? drawing
        if let file, let tile = drawing.tiles.first(where: { $0.node === node && $0.file?.name == file }) {
            return .rect(tile.rect)
        }
        var shown: FSNode? = node
        while let n = shown {
            if let rect = world.worldRect(of: n, root: root),
               min(rect.width * drawing.scale.sx, rect.height * drawing.scale.sy) >= TreemapWorld.LOD().cullSide {
                return .rect(rect)
            }
            shown = n.parent
        }
        return nil
    }

    override func outline(of shape: MapShape, inset: CGFloat) -> CGPath? {
        guard case .rect(let rect) = shape else { return nil }
        let top = camera.worldToView(rect, viewSize: bounds.size)
        // The overlay is y-up. Cut a little outside the view: the edges of a tile a
        // thousand screens wide are not worth a thousand screens of outline.
        let flipped = CGRect(x: top.minX, y: bounds.height - top.maxY, width: top.width, height: top.height)
        let visible = flipped.intersection(bounds.insetBy(dx: -12, dy: -12))
        guard !visible.isNull else { return nil }
        let inset = min(inset, visible.width / 2, visible.height / 2)
        return CGPath(rect: visible.insetBy(dx: inset, dy: inset), transform: nil)
    }

    // MARK: Hit testing

    /// The topmost tile at `point` (a mouse location in view coordinates). Mouse
    /// coordinates arrive bottom-left; the camera converts to world space. Tiles
    /// below the sub-pixel cull can't be hit — hover/click/menu must never land
    /// on a tile the user can't see.
    override func target(at point: CGPoint) -> MapTarget? {
        let p = camera.viewToWorld(CGPoint(x: point.x, y: bounds.height - point.y), viewSize: bounds.size)
        guard let tile = drawing.tiles.last(where: { $0.rect.contains(p) }) else { return nil }
        return MapTarget(node: tile.node, part: tile.isFileBlock ? .looseFiles : .whole, file: tile.file,
                         bytes: Self.bytes(of: tile), shape: .rect(tile.rect))
    }
}

private extension TileInstance {
    /// Flat on the ground plane, relative to `base`.
    mutating func place(_ rect: CGRect, from base: CGPoint) {
        origin = SIMD4<Float>(Float(rect.minX - base.x), 0, Float(rect.minY - base.y), 0)
        size = SIMD4<Float>(Float(rect.width), 0, Float(rect.height), size.w)
    }

    func rect(from base: CGPoint) -> CGRect {
        CGRect(x: CGFloat(origin.x) + base.x, y: CGFloat(origin.z) + base.y,
               width: CGFloat(size.x), height: CGFloat(size.z))
    }

    /// Colour, `w` being the dimming.
    var paint: SIMD4<Float> {
        get { SIMD4<Float>(color.x, color.y, color.z, size.w) }
        set {
            color = SIMD4<Float>(newValue.x, newValue.y, newValue.z, 1)
            size.w = newValue.w
        }
    }

    func mixed(with end: TileInstance, _ t: Float) -> TileInstance {
        TileInstance(origin: origin + (end.origin - origin) * t, size: size + (end.size - size) * t,
                     color: color + (end.color - color) * t)
    }
}
