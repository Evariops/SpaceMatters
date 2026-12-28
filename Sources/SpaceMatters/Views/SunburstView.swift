import SwiftUI
import AppKit
import QuartzCore

/// Sunburst view (SPEC-13) — the polar projection of the same scan the treemap
/// draws. It reads the *same* `ScanController` observables (tree, version, zoom root,
/// selection, highlight, search), so switching between the two map modes never
/// re-scans and keeps the navigation state; only the geometry changes: depth becomes
/// concentric rings, size becomes angular extent, and the current zoom root becomes
/// the hole in the middle (its total inside).
struct SunburstView: View {
    let controller: ScanController
    /// Shows why a Move to Trash asked from the map removed nothing.
    let reportError: (String) -> Void

    var body: some View {
        if let renderer = SunburstMetalRenderer.shared {
            MapSurface(controller: controller, label: "Sunburst", reportError: reportError) {
                SunburstNSView(renderer: renderer)
            }
        } else {
            MapUnavailableView()
        }
    }
}

/// The drawn sunburst: arcs from the persistent `SunburstWorld`, rendered by the GPU
/// through the camera of `MapNSView`.
///
/// One deliberate difference from the treemap: the camera is **isotropic**
/// (circles must stay circles), so the viewport letterboxes the square world
/// instead of stretching with the window, and there is no aspect re-bake. And
/// `zoomRoot` is not derived from the camera — the wheel re-roots explicitly
/// (double-click, breadcrumb, outline), the camera is free inspection on top.
final class SunburstNSView: MapNSView, CALayerDelegate {
    private let renderer: SunburstMetalRenderer
    private let world = SunburstWorld()
    /// The wheel's layout root (= the controller's zoom root), and how deep it is.
    private var hub: FSNode?
    private var hubDepth = 0

    /// A draw list (world terms) and its GPU twin (floats, boxes relative to `origin`).
    private struct Drawing {
        var arcs: [SunburstWorld.Arc] = []
        var looks: [MapLook] = []
        var instances: [ArcInstance] = []
        var origin = CGPoint.zero
        /// The viewport it was made for; it covers a margin around it (`reach`).
        var view = CGRect.zero
        var reach = CGRect.zero
        var scale: CGFloat = 1
        /// Brightness follows size relative to the biggest arc in view.
        var gain = 1.0
    }
    private var drawing = Drawing()
    /// Where each arc of `drawing` comes from, while it morphs.
    private var previous: [ArcInstance]?
    /// The gain `drawing` fades from.
    private var previousGain: Double?
    /// What the flight under way lands on.
    private var arrival: Drawing?
    private var uploadOrigin = CGPoint.zero

    private static let morphDuration: CFTimeInterval = 0.32
    private static let fadeDuration: CFTimeInterval = 0.22
    private static let flightDuration: CFTimeInterval = 0.5

    /// The hole and what it says, under the veil.
    private let holeLayer = CAShapeLayer()
    private let labelLayer = CALayer()
    private struct Label: Equatable {
        let caption: MapCaption
        let radius: CGFloat
        let textScale: CGFloat
        let isDark: Bool
    }
    private var label: Label?

    private var textPrimary = NSColor.white
    private var textSecondary = NSColor.white
    private var backgroundComps = SIMD4<Float>(0, 0, 0, 1)
    private var borderComps = SIMD4<Float>(0, 0, 0, 0.45)

    init(renderer: SunburstMetalRenderer) {
        self.renderer = renderer
        super.init(device: renderer.device)
        holeLayer.lineWidth = 1
        labelLayer.delegate = self
        overlay.layer.insertSublayer(holeLayer, at: 0)
        overlay.layer.insertSublayer(labelLayer, at: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func themeChanged(_ theme: Theme) {
        // The wheel floats on the app's panel colour (the treemap keeps its
        // dedicated darker canvas — its tiles cover it entirely, the disc
        // doesn't); the hole digs below it, on the window colour.
        layer?.backgroundColor = NSColor(theme.panelBackground).cgColor
        overlay.setAccent(NSColor(theme.accent).withAlphaComponent(0.9).cgColor)
        holeLayer.fillColor = NSColor(theme.windowBackground).cgColor
        holeLayer.strokeColor = NSColor(theme.separator).cgColor
        textPrimary = NSColor(theme.textPrimary)
        textSecondary = NSColor(theme.textSecondary)
        backgroundComps = MapColors.components(theme.panelBackground)
        borderComps = MapColors.components(theme.treemapBorder)
    }

    // MARK: Camera (isotropic — circles stay circles)

    /// Points per world unit. One number: the viewport always has the view's
    /// aspect, so the two axes scale identically.
    private func scale(of viewport: CGRect) -> CGFloat {
        viewport.width > 0 ? bounds.width / viewport.width : 1
    }

    /// The smallest viewport with the view's aspect that contains the whole
    /// (square) world, centred — the sunburst's "fit" framing. Letterboxing in
    /// world coordinates is what keeps the mapping isotropic at any window shape.
    override var wholeView: CGRect {
        let wb = world.worldBounds
        guard bounds.width > 1, bounds.height > 1 else { return wb }
        let aspect = bounds.width / bounds.height
        var w = wb.width, h = wb.height
        if aspect >= 1 { w = h * aspect } else { h = w / aspect }
        return CGRect(x: wb.midX - w / 2, y: wb.midY - h / 2, width: w, height: h)
    }

    /// Keep the viewport inside the fit framing (when smaller) and snap to fit
    /// (when it would exceed it). Also bounds the zoom-in: arcs reach the GPU as
    /// single-precision angles, which past this drift by more than a point. Diving
    /// into a folder re-roots the wheel and starts over with full precision.
    override func clamped(_ viewport: CGRect) -> CGRect {
        var r = viewport
        let fit = wholeView
        let minW = fit.width / 10_000
        if r.width < minW {
            let f = minW / r.width
            r = CGRect(x: r.midX - r.width * f / 2, y: r.midY - r.height * f / 2,
                       width: r.width * f, height: r.height * f)
        }
        if r.width >= fit.width || r.height >= fit.height { return fit }
        if r.minX < fit.minX { r.origin.x = fit.minX }
        if r.minY < fit.minY { r.origin.y = fit.minY }
        if r.maxX > fit.maxX { r.origin.x = fit.maxX - r.width }
        if r.maxY > fit.maxY { r.origin.y = fit.maxY - r.height }
        return r
    }

    override var isLaidOutFromZoomRoot: Bool { true }

    // MARK: Drawing the world

    /// The arcs for a viewport and their colours.
    private func makeDrawing(for view: CGRect, _ inputs: MapInputs) -> Drawing {
        var new = Drawing()
        new.view = view
        new.scale = scale(of: view)
        new.reach = view.insetBy(dx: -view.width * SunburstWorld.buildMargin,
                                 dy: -view.height * SunburstWorld.buildMargin)
        new.origin = new.reach.origin
        guard let hub else { return new }
        new.arcs = world.build(root: hub, visible: view, scale: new.scale, needsSpans: false,
                               files: { [weak self] in self?.files(of: $0) }).arcs
        color(&new, inputs)
        return new
    }

    private func color(_ drawing: inout Drawing, _ inputs: MapInputs) {
        var painter = MapPainter(inputs)
        var largest: Int64 = 1
        drawing.looks.removeAll(keepingCapacity: true)
        drawing.looks.reserveCapacity(drawing.arcs.count)
        for arc in drawing.arcs {
            let bytes = Self.bytes(of: arc)
            largest = max(largest, bytes)
            drawing.looks.append(painter.look(arc.node, file: arc.file, bytes: bytes))
        }
        drawing.gain = MapPainter.gain(for: largest)
        drawing.instances.removeAll(keepingCapacity: true)
        drawing.instances.reserveCapacity(drawing.arcs.count)
        for (arc, look) in zip(drawing.arcs, drawing.looks) {
            drawing.instances.append(ArcInstance(arc, from: drawing.origin,
                                                 color: painter.paint(look, gain: drawing.gain)))
        }
    }

    private static func bytes(of arc: SunburstWorld.Arc) -> Int64 {
        if let file = arc.file { return file.size }
        if arc.isTail { return arc.tailBytes }
        return arc.isFileBlock ? arc.node.directFilesPhysical : arc.node.sizeOnDisk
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

    /// The arcs as they are on screen now, mid-morph included.
    private var shownInstances: [ArcInstance] {
        guard let previous, let transition, previous.count == drawing.instances.count else { return drawing.instances }
        let t = Float(transition.progress)
        return zip(previous, drawing.instances).map { $0.mixed(with: $1, t) }
    }

    private func upload() {
        uploadOrigin = drawing.origin
        renderer.upload(instances: drawing.instances, previous: previous)
    }

    /// Show `new` at once.
    private func replaceDrawing(with new: Drawing) {
        drawing = new
        arrival = nil
        previous = nil
        previousGain = nil
        upload()
    }

    override func clear() {
        hub = nil
        replaceDrawing(with: Drawing())
    }

    override func render(progress: Float) -> Bool {
        let viewport = camera.rect.offsetBy(dx: -uploadOrigin.x, dy: -uploadOrigin.y)
        return renderer.draw(
            into: metalLayer,
            camera: Camera.ortho(viewport: viewport),
            pointsPerUnit: scale(of: camera.rect),
            center: SIMD2<Float>(Float(SunburstWorld.center.x - uploadOrigin.x),
                                 Float(SunburstWorld.center.y - uploadOrigin.y)),
            morph: progress,
            clearColor: backgroundComps,
            borderColor: borderComps)
    }

    // MARK: Changes

    /// Root the wheel at the zoom root. Returns whether it is another folder.
    private func moveHub(_ inputs: MapInputs) -> Bool {
        let isNew = hub !== inputs.zoomRoot
        hub = inputs.zoomRoot
        hubDepth = 0
        var above = hub?.parent
        while let n = above { hubDepth += 1; above = n.parent }
        return isNew
    }

    override func reset(_ inputs: MapInputs, root: FSNode) {
        world.sync(root: root, version: inputs.version)
        _ = moveHub(inputs)
        camera.rect = wholeView
        replaceDrawing(with: makeDrawing(for: camera.rect, inputs))
    }

    override func refresh(_ inputs: MapInputs, root: FSNode, animated: Bool) -> Bool {
        let oldHub = hub, oldDepth = hubDepth
        world.sync(root: root, version: inputs.version)
        _ = moveHub(inputs)
        // The folder is gone and the wheel is now what was around it: a close-up of
        // the old one shows nothing in particular of this one.
        let isLifted = oldHub.map { !isInTree($0) } == true && hubDepth < oldDepth
        let goal = self.goal
        let end = isLifted ? wholeView : goal

        // The same viewport as last time if nothing moved: drawn for another one, the
        // same arcs would not compare.
        let stays = end == goal && !needsRebuild(at: end)
        let new = makeDrawing(for: stays ? drawing.view : end, inputs)
        if stays, new.instances.count == drawing.instances.count,
           zip(new.instances, drawing.instances).allSatisfy({ $0.looksLike($1, scale: drawing.scale) }) {
            // Other nodes perhaps, but nothing to see: whatever moves goes on moving.
            drawing.arcs = new.arcs
            drawing.looks = new.looks
            return false
        }
        if animated {
            morph(to: new)
            begin(Self.morphDuration, camera: end == camera.rect ? nil : (camera.rect, end))
        } else {
            endTransition()
            camera.rect = end
            replaceDrawing(with: new)
        }
        return true
    }

    /// Show `new`, each arc sweeping from where the screen has it. One that was not
    /// there appears in place.
    private func morph(to new: Drawing) {
        let old = drawing
        let shown = shownInstances
        var pairing = TilePairing(count: old.arcs.count) { SunburstWorld.ArcKey(old.arcs[$0]) }
        var start = new.instances
        var end = new.instances
        for (i, arc) in new.arcs.enumerated() {
            guard let pair = pairing.index(of: SunburstWorld.ArcKey(arc)) else { continue }
            start[i].arc = shown[pair].arc
            start[i].color = shown[pair].color
            // The quad must cover the whole sweep: union of both sectors' boxes,
            // stored on both buffers (the vertex reads the current).
            let from = shown[pair].arc
            let box = SunburstWorld.arcBounds(a0: Double(from.x), a1: Double(from.y),
                                              r0: CGFloat(from.z), r1: CGFloat(from.w))
            let own = SunburstWorld.arcBounds(a0: arc.a0, a1: arc.a1, r0: arc.r0, r1: arc.r1)
            end[i].place(own.union(box), from: new.origin)
            start[i].bbox = end[i].bbox
        }
        drawing = new
        drawing.instances = end
        arrival = nil
        previous = start
        previousGain = nil
        upload()
    }

    override func needsRebuild(at viewport: CGRect) -> Bool {
        let drift = scale(of: viewport) / drawing.scale
        return !drawing.reach.contains(viewport) || drift > 1.3 || drift < 0.77
    }

    override func rebuildForCamera(_ inputs: MapInputs, root: FSNode) {
        let shown = shownGain
        let new = makeDrawing(for: camera.rect, inputs)
        // The world does not move with the camera, but the biggest arc in view, which
        // brightness is measured against, may just have left it.
        guard canAnimate, abs(shown / new.gain - 1) > 0.004 else {
            endTransition()
            return replaceDrawing(with: new)
        }
        drawing = new
        arrival = nil
        var start = new.instances
        for (i, paint) in paints(of: new, gain: shown, inputs).enumerated() { start[i].color = paint }
        previous = start
        previousGain = shown
        upload()
        begin(Self.fadeDuration)
    }

    override func repaint(_ inputs: MapInputs) {
        // A morph under way goes on; what it started from is painted over too.
        let boxes = drawing.instances.map(\.bbox)
        color(&drawing, inputs)
        if var start = previous, start.count == drawing.instances.count {
            for i in start.indices {
                start[i].color = drawing.instances[i].color
                drawing.instances[i].bbox = boxes[i]
            }
            previous = start
        }
        previousGain = nil
        upload()
    }

    override func settle() {
        guard arrival != nil || previous != nil else { return }
        replaceDrawing(with: arrival ?? drawing)
    }

    // MARK: Navigation (same gestures as the treemap)

    /// Explicit navigation: the wheel re-roots, its shared arcs sweeping to their new
    /// spans, and the camera flies back to the whole of it.
    override func navigate(_ inputs: MapInputs, root: FSNode, dataChanged: Bool, animated: Bool) {
        world.sync(root: root, version: inputs.version)
        let isNewWheel = moveHub(inputs)
        let end = wholeView
        let path: (from: CGRect, to: CGRect)? = camera.rect == end ? nil : (camera.rect, end)
        guard isNewWheel || dataChanged || path != nil else { return }
        let there = isNewWheel || dataChanged || needsRebuild(at: end) ? makeDrawing(for: end, inputs) : drawing
        guard animated else {
            endTransition()
            camera.rect = end
            return replaceDrawing(with: there)
        }
        if isNewWheel || dataChanged {
            morph(to: there)
        } else if needsRebuild(at: end) {
            takeOff(to: there, inputs)
        } else {
            settle()
        }
        begin(path == nil ? Self.morphDuration : Self.flightDuration, camera: path, isFlight: path != nil)
    }

    /// Have the arcs of the whole wheel before leaving a close-up: the camera used to
    /// pull back over the few it could see. The details lie on top, and sink into the
    /// arcs that will stand for them.
    private func takeOff(to there: Drawing, _ inputs: MapInputs) {
        let shown = shownGain
        let here = drawing
        let end = there.instances.map(\.color)
        var cover = TileCover(count: there.arcs.count) { SunburstWorld.ArcKey(there.arcs[$0]) }
        let sunk = here.arcs.indices.map { i in
            let arc = here.arcs[i]
            return cover.index(of: SunburstWorld.ArcKey(arc), group: SunburstWorld.ArcKey(groupOf: arc),
                               depth: arc.depth).map { end[$0] } ?? here.instances[i].color
        }
        // Relative to the close-up, where precision matters.
        let origin = here.origin
        var from: [ArcInstance] = [], to: [ArcInstance] = []
        for (list, start, stop) in [(there.arcs, paints(of: there, gain: shown, inputs), end),
                                    (here.arcs, paints(of: here, gain: shown, inputs), sunk)] {
            for i in list.indices {
                from.append(ArcInstance(list[i], from: origin, color: start[i]))
                to.append(ArcInstance(list[i], from: origin, color: stop[i]))
            }
        }
        arrival = there
        previous = nil
        previousGain = shown
        uploadOrigin = origin
        renderer.upload(instances: to, previous: from)
    }

    // MARK: Overlay

    /// Sector of a selected node, through to the rim (the descendants live outward),
    /// or of a selected file. `nil` when it isn't in the wheel — an ancestor of the
    /// hole, another branch — or is the hole itself, which would spotlight everything.
    override func shape(of node: FSNode, file: String?, root: FSNode) -> MapShape? {
        if let file, let arc = (arrival ?? drawing).arcs.first(where: { $0.node === node && $0.file?.name == file }) {
            return .sector(a0: arc.a0, a1: arc.a1, r0: arc.r0, r1: arc.r1)
        }
        guard let hub, node !== hub, let span = world.worldSpan(of: node, root: hub) else { return nil }
        return .sector(a0: span.a0, a1: span.a1, r0: span.rInner, r1: SunburstWorld.discRadius)
    }

    override func outline(of shape: MapShape, inset: CGFloat) -> CGPath? {
        switch shape {
        case .rect: return nil
        case .hole:
            return ringPath(a0: 0, a1: 2 * .pi, r0: 0, r1: SunburstWorld.holeRadius * scale(of: camera.rect) - inset)
        case .sector(let a0, let a1, let r0, let r1):
            let s = scale(of: camera.rect)
            return ringPath(a0: a0, a1: a1, r0: r0 * s, r1: r1 * s)
        }
    }

    /// The centre of the wheel in top-left view coordinates.
    private var center: CGPoint {
        let s = scale(of: camera.rect)
        return CGPoint(x: (SunburstWorld.center.x - camera.rect.minX) * s,
                       y: (SunburstWorld.center.y - camera.rect.minY) * s)
    }

    /// The part of an annular sector that is in view (radii in points), as a polygon
    /// in the overlay's y-up space. Zoomed in, the disc is hundreds of screens wide:
    /// its curves drawn whole are wrong by whole points, and slow.
    private func ringPath(a0: Double, a1: Double, r0: CGFloat, r1: CGFloat) -> CGPath? {
        let c = center
        // A little more than the view, for the cuts to be out of sight.
        let area = bounds.insetBy(dx: -12, dy: -12)
        let corners = [CGPoint(x: area.minX, y: area.minY), CGPoint(x: area.maxX, y: area.minY),
                       CGPoint(x: area.minX, y: area.maxY), CGPoint(x: area.maxX, y: area.maxY)]
        func distance(_ p: CGPoint) -> CGFloat { sqrt((p.x - c.x) * (p.x - c.x) + (p.y - c.y) * (p.y - c.y)) }
        let nearest = distance(CGPoint(x: min(max(c.x, area.minX), area.maxX), y: min(max(c.y, area.minY), area.maxY)))
        let inner = max(r0, nearest), outer = min(r1, corners.map(distance).max() ?? r1)
        guard outer > inner else { return nil }

        // The angles in view, as spans of the sector.
        let isFull = a1 - a0 >= 2 * .pi - 1e-9
        var spans = [(a0, a1)]
        var isCut = false
        if !area.contains(c) {
            let toward = atan2(Double(area.midY - c.y), Double(area.midX - c.x))
            let turns = corners.map { corner -> Double in
                let turn = atan2(Double(corner.y - c.y), Double(corner.x - c.x)) - toward
                return atan2(sin(turn), cos(turn))
            }
            let from = toward + (turns.min() ?? 0), to = toward + (turns.max() ?? 0)
            // Turn by turn, for the sweep starts at noon and the view may straddle it.
            spans = isFull ? [(from, to)] : [-2 * Double.pi, 0, 2 * Double.pi].compactMap { turn in
                let lo = max(a0, from + turn), hi = min(a1, to + turn)
                return hi > lo ? (lo, hi) : nil
            }
            isCut = true
        }

        // Steps short enough to stay within a twentieth of a point of the curve.
        let step = Double(sqrt(0.4 / max(outer, 1)))
        func curve(_ lo: Double, _ hi: Double, _ r: CGFloat) -> [CGPoint] {
            let count = max(1, Int(((hi - lo) / step).rounded(.up)))
            return (0...count).map { i in
                let a = lo + (hi - lo) * Double(i) / Double(count)
                return CGPoint(x: c.x + CGFloat(cos(a)) * r, y: bounds.height - (c.y + CGFloat(sin(a)) * r))
            }
        }
        let path = CGMutablePath()
        for (lo, hi) in spans {
            if isFull, !isCut {
                path.addLines(between: curve(lo, hi, outer))
                path.closeSubpath()
                if inner > 0 {
                    path.addLines(between: curve(lo, hi, inner))
                    path.closeSubpath()
                }
            } else {
                let back = inner > 0 ? Array(curve(lo, hi, inner).reversed())
                                     : [CGPoint(x: c.x, y: bounds.height - c.y)]
                path.addLines(between: curve(lo, hi, outer) + back)
                path.closeSubpath()
            }
        }
        return path.isEmpty ? nil : path
    }

    /// The hole is the wheel's readout: the selected subtree when one is active, the
    /// root otherwise.
    override var caption: MapCaption? {
        guard let hub else { return nil }
        var shown = hub
        if let selection = inputs?.selection, selection !== hub, world.worldSpan(of: selection, root: hub) != nil {
            shown = selection
        }
        return MapCaption(title: pathFromHere(shown), bytes: shown.sizeOnDisk)
    }

    /// The hole: the wheel's root's own disc — a subtle panel over the map
    /// background, the total in the middle (the dotMemory centre).
    override func placeDecorations(_ caption: MapCaption?) {
        let radius = SunburstWorld.holeRadius * scale(of: camera.rect)
        guard let caption, let theme = inputs?.theme, radius > 4 else {
            holeLayer.path = nil
            labelLayer.isHidden = true
            return
        }
        holeLayer.contentsScale = metalLayer.contentsScale
        holeLayer.path = ringPath(a0: 0, a1: 2 * .pi, r0: 0, r1: radius - 0.5)
        guard radius > 30 else {
            labelLayer.isHidden = true
            return
        }
        // Text stops growing long before the hole does: past that, a zoom moves it.
        place(Label(caption: caption, radius: min(radius, 240).rounded(),
                    textScale: theme.scale, isDark: theme.isDark))
        let center = self.center
        labelLayer.position = CGPoint(x: center.x, y: bounds.height - center.y)
    }

    private func place(_ new: Label) {
        labelLayer.isHidden = false
        let scale = metalLayer.contentsScale
        guard new != label || labelLayer.contentsScale != scale else { return }
        label = new
        labelLayer.contentsScale = scale
        labelLayer.bounds = CGRect(x: 0, y: 0, width: new.radius * 2, height: new.radius * 2)
        labelLayer.setNeedsDisplay()
    }

    func draw(_ layer: CALayer, in ctx: CGContext) {
        guard layer === labelLayer, let label else { return }
        // Native Core Graphics space: y-up, text upright.
        let center = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
        let maxWidth = label.radius * 1.6
        let sizeText = Format.bytes(label.caption.bytes)
        // The hole does not grow with the interface, and a figure cut in the
        // middle is wrong rather than short: it grows only as far as it fits.
        let designSize = min(28, max(11, label.radius * 0.26))
        let scaled = designSize * label.textScale
        let scaledWidth = (sizeText as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: scaled, weight: .semibold)]).width
        let fit = min(1, maxWidth / max(scaledWidth, 1))
        let sizeFont = NSFont.systemFont(ofSize: max(min(designSize, scaled), scaled * fit), weight: .semibold)
        let nameFont = NSFont.systemFont(ofSize: min(13, max(9, label.radius * 0.13)) * label.textScale,
                                         weight: .medium)
        let sizeLine = truncatedLine(sizeText, font: sizeFont, color: textPrimary, width: maxWidth)
        let nameLine = truncatedLine(label.caption.title, font: nameFont, color: textSecondary, width: maxWidth)
        let sizeBounds = CTLineGetBoundsWithOptions(sizeLine, .useOpticalBounds)
        let nameBounds = CTLineGetBoundsWithOptions(nameLine, .useOpticalBounds)
        let gap = min(label.radius * 0.10, 14)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: center.x - sizeBounds.width / 2,
                                   y: center.y - sizeBounds.height * 0.36)
        CTLineDraw(sizeLine, ctx)
        ctx.textPosition = CGPoint(x: center.x - nameBounds.width / 2,
                                   y: center.y + gap + sizeBounds.height * 0.55)
        CTLineDraw(nameLine, ctx)
    }

    private func truncatedLine(_ text: String, font: NSFont, color: NSColor, width: CGFloat) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        if CTLineGetBoundsWithOptions(line, .useOpticalBounds).width <= width { return line }
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        return CTLineCreateTruncatedLine(line, Double(width), .middle, ellipsis) ?? line
    }

    // MARK: Hit testing

    /// The arc (or the hole) at a mouse location in view coordinates. Rings are
    /// radially disjoint, so the first containing arc is the arc. Arcs below
    /// the sub-pixel cull aren't in the list — can't hover what you can't see.
    override func target(at point: CGPoint) -> MapTarget? {
        let p = camera.viewToWorld(CGPoint(x: point.x, y: bounds.height - point.y), viewSize: bounds.size)
        let dx = p.x - SunburstWorld.center.x
        let dy = p.y - SunburstWorld.center.y
        let r = sqrt(dx * dx + dy * dy)
        if r <= SunburstWorld.holeRadius {
            return hub.map { MapTarget(node: $0, part: .hub, bytes: $0.sizeOnDisk, shape: .hole) }
        }
        let theta = atan2(Double(dy), Double(dx))
        guard let arc = drawing.arcs.last(where: { SunburstWorld.contains($0, r: r, theta: theta) }) else { return nil }
        return MapTarget(node: arc.node, part: arc.isFileBlock ? .looseFiles : arc.isTail ? .smallItems : .whole,
                         file: arc.file, bytes: Self.bytes(of: arc),
                         shape: .sector(a0: arc.a0, a1: arc.a1, r0: arc.r0, r1: arc.r1))
    }

    override func canDive(into target: MapTarget) -> Bool {
        target.part == .whole || target.part == .smallItems
    }
}

@MainActor
private extension ArcInstance {
    init(_ arc: SunburstWorld.Arc, from origin: CGPoint, color: SIMD4<Float>) {
        self.init(bbox: .zero,
                  arc: SIMD4<Float>(Float(arc.a0), Float(arc.a1), Float(arc.r0), Float(arc.r1)),
                  color: color)   // `w` carries the dim factor (the shader's alpha is coverage)
        place(SunburstWorld.arcBounds(a0: arc.a0, a1: arc.a1, r0: arc.r0, r1: arc.r1), from: origin)
    }

    mutating func place(_ box: CGRect, from origin: CGPoint) {
        bbox = SIMD4<Float>(Float(box.minX - origin.x), Float(box.minY - origin.y),
                            Float(box.width), Float(box.height))
    }

    func mixed(with end: ArcInstance, _ t: Float) -> ArcInstance {
        ArcInstance(bbox: end.bbox, arc: arc + (end.arc - arc) * t, color: color + (end.color - color) * t)
    }
}
