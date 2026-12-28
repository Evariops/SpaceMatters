import SwiftUI
import AppKit
import Metal
import QuartzCore

// What the treemap (SPEC-10) and the sunburst (SPEC-13) share besides their chrome:
// a GPU layer seen through a camera, the gestures that move it, the one clock that
// animates it, when a change of the data is worth drawing, and what a click does.
// Each map adds its own geometry in a subclass of `MapNSView`.
//
// The map is drawn by a plain AppKit `NSView` rather than a SwiftUI `Canvas`, so a
// window resize is driven straight by AppKit (`setFrameSize` → camera → redraw)
// with no SwiftUI recompute, reconcile or display-list trip per frame. Profiling
// showed that per-frame machinery, not the drawing, was the resize bottleneck.

// MARK: - SwiftUI side

/// Everything a map reads from the controller. Reading it in a `body` is what has
/// SwiftUI call back when any of it changes.
struct MapInputs {
    let controller: ScanController
    let theme: Theme
    let version: UInt64
    let zoomRoot: FSNode?
    let zoomRequestID: Int
    let selection: FSNode?
    let selectedFile: String?
    let selectedExt: ExtKey?
    let searchMatchIDs: Set<ObjectIdentifier>
    let highlightVersion: Int
    let verdictVersion: Int
    let deletingRows: Set<ScanController.RowID>
    let isScanning: Bool

    @MainActor init(_ controller: ScanController, theme: Theme) {
        self.controller = controller
        self.theme = theme
        version = controller.version
        zoomRoot = controller.zoomRoot
        zoomRequestID = controller.zoomRequestID
        selection = controller.selection
        selectedFile = controller.selectedFileName
        selectedExt = controller.selectedExt
        searchMatchIDs = controller.searchMatchIDs
        highlightVersion = controller.highlightVersion
        verdictVersion = controller.verdictVersion
        deletingRows = controller.deletingRows
        isScanning = controller.isScanning
    }

    /// Whether the same tiles would get the same colours.
    func paints(like other: MapInputs) -> Bool {
        theme.isDark == other.theme.isDark && selectedExt == other.selectedExt
            && highlightVersion == other.highlightVersion && searchMatchIDs == other.searchMatchIDs
            && verdictVersion == other.verdictVersion && deletingRows == other.deletingRows
    }

    func selects(like other: MapInputs) -> Bool {
        selection === other.selection && selectedFile == other.selectedFile
    }
}

/// A map in the window: the AppKit view, the hover pill over it (interaction chrome,
/// not perf-critical) and what VoiceOver says of it. The size is not observed here:
/// AppKit drives a resize.
struct MapSurface<Map: MapNSView>: View {
    let controller: ScanController
    let label: String
    /// Shows why a Move to Trash asked from the map removed nothing.
    let reportError: (String) -> Void
    let make: @MainActor () -> Map
    @Environment(\.theme) private var theme
    /// Hover lives in its own observable box so a mouse move only re-evaluates
    /// the pill overlay — not this whole body (which would re-diff the
    /// representable's inputs and recompute the a11y summary per event).
    @State private var hoverModel = HoverModel()

    var body: some View {
        MapRepresentable(inputs: MapInputs(controller, theme: theme), make: make,
                         onHover: { [hoverModel] in hoverModel.info = $0 }, reportError: reportError)
            .overlay(alignment: .bottomLeading) {
                HoverPill(model: hoverModel)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(mapAccessibilitySummary(controller))
    }
}

/// Bridges the AppKit view into SwiftUI: `updateNSView` pushes the observable
/// inputs, the view decides what that implies.
private struct MapRepresentable<Map: MapNSView>: NSViewRepresentable {
    let inputs: MapInputs
    let make: @MainActor () -> Map
    let onHover: (HoverInfo?) -> Void
    let reportError: (String) -> Void

    func makeNSView(context: Context) -> Map {
        let view = make()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: Map, context: Context) {
        view.onHover = onHover
        view.reportError = reportError
        view.apply(inputs)
    }
}

// MARK: - What is on a map

/// A shape of the map in world terms, to outline it.
enum MapShape: Equatable {
    case rect(CGRect)
    case sector(a0: Double, a1: Double, r0: CGFloat, r1: CGFloat)
    /// The hole of the wheel.
    case hole

    /// Part of the way from `start` to this one.
    func from(_ start: MapShape, _ t: Double) -> MapShape {
        let c = CGFloat(t)
        switch (start, self) {
        case (.rect(let a), .rect(let b)):
            return .rect(a.lerp(to: b, c))
        case (.sector(let a0, let a1, let r0, let r1), .sector(let b0, let b1, let s0, let s1)):
            return .sector(a0: a0 + (b0 - a0) * t, a1: a1 + (b1 - a1) * t,
                           r0: r0 + (s0 - r0) * c, r1: r1 + (s1 - r1) * c)
        default:
            return self
        }
    }
}

extension CGRect {
    func lerp(to other: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: minX + (other.minX - minX) * t, y: minY + (other.minY - minY) * t,
               width: width + (other.width - width) * t, height: height + (other.height - height) * t)
    }
}

/// What a point of a map stands for, whatever the projection.
struct MapTarget {
    enum Part {
        /// The folder itself, or one of its files when `file` is set.
        case whole
        /// Its own files, or those of them that are not drawn one by one.
        case looseFiles
        /// Its sub-folders too small to draw, merged.
        case smallItems
        /// The hub of the wheel.
        case hub
    }
    let node: FSNode
    var part = Part.whole
    var file: FileTileInfo?
    let bytes: Int64
    let shape: MapShape
}

/// A name and a size, written on the map itself.
struct MapCaption: Equatable {
    let title: String
    let bytes: Int64
}

// MARK: - Paint

/// The palette as the GPU wants it. A colour goes through `NSColor` once per theme,
/// hue and brightness step: maps ask for tens of thousands at a time.
@MainActor
final class MapColors {
    private static let dark = MapColors(Theme(isDark: true))
    private static let light = MapColors(Theme(isDark: false))
    static func of(_ theme: Theme) -> MapColors { theme.isDark ? dark : light }

    private static let steps = 256
    private static let hueCount = Theme.paletteHues.count
    /// What a type is coloured never changes, whatever the folder.
    private static var hues: [ExtKey: Int] = [:]
    private let theme: Theme
    private var table: [SIMD4<Float>?]

    private init(_ theme: Theme) {
        self.theme = theme
        table = Array(repeating: nil, count: Self.hueCount * Self.steps)
    }

    static func hue(of type: ExtKey) -> Int {
        if let known = hues[type] { return known }
        let hue = hue(ofName: type.displayName)
        hues[type] = hue
        return hue
    }

    static func hue(ofName name: String) -> Int { Theme.stableIndex(name, hueCount) }

    func color(hue: Int, weight: Double) -> SIMD4<Float> {
        let step = min(Self.steps - 1, max(0, Int(weight * Double(Self.steps))))
        let index = hue * Self.steps + step
        if let known = table[index] { return known }
        let color = Self.components(theme.treemapTypeColor(
            hueIndex: hue, weight: (Double(step) + 0.5) / Double(Self.steps)))
        table[index] = color
        return color
    }

    static func components(_ color: Color) -> SIMD4<Float> {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        return SIMD4<Float>(Float(ns.redComponent), Float(ns.greenComponent),
                            Float(ns.blueComponent), Float(ns.alphaComponent))
    }
}

/// What the colour of a tile is made of, short of the brightness of the view.
struct MapLook {
    let hue: Int
    /// Size, on the scale brightness follows.
    let strength: Double
    let verdict: Verdict?
    /// 1 when a search, a type or a deletion under way pushes the tile back.
    let dim: Float
}

/// Works out the looks of one draw list. One per pass: it remembers what each folder
/// passes on to its tiles.
@MainActor
struct MapPainter {
    private let colors: MapColors
    private let type: (key: ExtKey, name: String)?
    private var matches: InheritedMark<Bool>?
    private var verdicts: InheritedMark<Verdict>?
    private var leaving: InheritedMark<Bool>?
    private let leavingRows: Set<ScanController.RowID>

    init(_ inputs: MapInputs) {
        colors = .of(inputs.theme)
        type = inputs.selectedExt.map { ($0, $0.displayName) }
        if type == nil, !inputs.searchMatchIDs.isEmpty {
            let found = inputs.searchMatchIDs
            matches = InheritedMark { found.contains(ObjectIdentifier($0)) ? true : nil }
        }
        // A verdict on a folder paints the whole region (SPEC-14 §3.5).
        let notes = inputs.controller.verdictsByNode
        if !notes.isEmpty { verdicts = InheritedMark { notes[ObjectIdentifier($0)]?.verdict } }
        let rows = inputs.deletingRows
        leavingRows = rows
        if !rows.isEmpty { leaving = InheritedMark { rows.contains(.dir(ObjectIdentifier($0))) ? true : nil } }
    }

    /// Whether what a tile stands for is being removed from the disk.
    mutating func isLeaving(_ node: FSNode, file: FileTileInfo?) -> Bool {
        guard !leavingRows.isEmpty else { return false }
        if let file, leavingRows.contains(.file(ObjectIdentifier(node), file.name)) { return true }
        return leaving?.mark(for: node) ?? false
    }

    mutating func look(_ node: FSNode, file: FileTileInfo?, bytes: Int64) -> MapLook {
        var isBack = isLeaving(node, file: file)
        if let type {
            isBack = isBack || (file.map { $0.extName != type.name } ?? (node.dominantExt != type.key))
        } else if matches != nil {
            isBack = isBack || matches?.mark(for: node) == nil
        }
        return MapLook(hue: file.map { MapColors.hue(ofName: $0.extName) } ?? MapColors.hue(of: node.dominantExt),
                       strength: pow(Double(max(bytes, 0)), 0.40),
                       verdict: verdicts?.mark(for: node),
                       dim: isBack ? 1 : 0)
    }

    /// The gain that gives the biggest tile of a view its full brightness.
    static func gain(for largest: Int64) -> Double { pow(Double(max(largest, 1)), -0.40) }

    /// sRGB, `w` being the dimming. The verdict comes after the table, so that it
    /// never ends up in the colours of a type.
    func paint(_ look: MapLook, gain: Double) -> SIMD4<Float> {
        var color = colors.color(hue: look.hue, weight: min(1, look.strength * gain))
        if let verdict = look.verdict { color = verdict.applied(to: color) }
        color.w = look.dim
        return color
    }
}

// MARK: - Overlay

/// The outlines above the tiles, as shape layers: following the camera only moves
/// their paths, where one big Core Graphics layer was repainted in full, veil
/// included, for every frame of a pan.
@MainActor
final class MapOverlay {
    let layer = CALayer()
    /// Everything but the selection, darkened.
    private let veil = CAShapeLayer()
    private let innerEdge = CAShapeLayer()
    private let outerEdge = CAShapeLayer()
    private let hover = CAShapeLayer()

    init() {
        veil.fillRule = .evenOdd
        veil.fillColor = CGColor(gray: 0, alpha: 0.5)
        for (edge, width, color) in [(innerEdge, 4.0, CGColor(gray: 0, alpha: 0.85)),
                                     (outerEdge, 2.0, CGColor(gray: 1, alpha: 1)),
                                     (hover, 1.5, CGColor(gray: 1, alpha: 0.95))] {
            edge.fillColor = nil
            edge.strokeColor = color
            edge.lineWidth = width
        }
        outerEdge.shadowOffset = .zero
        outerEdge.shadowRadius = 3
        outerEdge.shadowOpacity = 1
        for shape in [veil, innerEdge, outerEdge, hover] { layer.addSublayer(shape) }
    }

    func setScale(_ scale: CGFloat) {
        for shape in [layer, veil, innerEdge, outerEdge, hover] { shape.contentsScale = scale }
    }

    func setAccent(_ color: CGColor) { outerEdge.shadowColor = color }

    /// The paths of a selection: the hole in the veil and both its edges.
    struct Selection {
        let area: CGPath
        let inner: CGPath
        let outer: CGPath
    }

    func show(selection: Selection?, hover outline: CGPath?, in bounds: CGRect) {
        if let selection {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addPath(selection.area)
            veil.path = path
        } else {
            veil.path = nil
        }
        innerEdge.path = selection?.inner
        outerEdge.path = selection?.outer
        // Without it the glow is worked out from the pixels, on every change.
        outerEdge.shadowPath = selection?.outer.copy(strokingWithWidth: 2, lineCap: .butt,
                                                     lineJoin: .miter, miterLimit: 10)
        hover.path = outline
    }
}

// MARK: - The view

/// A map looked at through a camera. Resize, pan and zoom only move the camera: a new
/// matrix, no layout, no packing, no allocation. The draw list is made again when the
/// camera leaves what it covers, when the level of detail no longer fits, or when the
/// data changes; and what moved then slides instead of jumping.
class MapNSView: NSView {
    final var onHover: ((HoverInfo?) -> Void)?
    final var reportError: ((String) -> Void)?

    final var camera = WorldCamera(rect: .zero)
    final let metalLayer = CAMetalLayer()
    final let overlay = MapOverlay()

    private(set) final var inputs: MapInputs?
    /// The root of the scan: the map navigates inside it.
    private(set) final var scanRoot: FSNode?

    // MARK: What a projection has to say

    /// The camera that shows everything.
    var wholeView: CGRect { .zero }
    /// Whether another zoom root is another drawing, and not only another place.
    var isLaidOutFromZoomRoot: Bool { false }
    /// The camera that shows the whole of the folder the map is on.
    var homeView: CGRect { wholeView }
    func clamped(_ viewport: CGRect) -> CGRect { viewport }

    /// A new tree: camera and drawing start over.
    func reset(_ inputs: MapInputs, root: FSNode) {}
    /// Same tree, new data. Returns whether there is anything new to see.
    func refresh(_ inputs: MapInputs, root: FSNode, animated: Bool) -> Bool { false }
    /// Go to the zoom root, the data having changed too or not.
    func navigate(_ inputs: MapInputs, root: FSNode, dataChanged: Bool, animated: Bool) {}
    /// Whether the drawing is not made for this viewport.
    func needsRebuild(at viewport: CGRect) -> Bool { false }
    /// Draw again for the current camera. Nothing moves; colours may fade.
    func rebuildForCamera(_ inputs: MapInputs, root: FSNode) {}
    /// Same tiles, other colours.
    func repaint(_ inputs: MapInputs) {}
    /// The movement that just ended leaves this drawing.
    func settle() {}
    /// The pane has kept its size for a moment.
    func sizeSettled(_ inputs: MapInputs, root: FSNode, animated: Bool) -> Bool { false }
    /// The user moved the camera.
    func cameraMovedByHand() {}
    func clear() {}
    func render(progress: Float) -> Bool { true }
    func themeChanged(_ theme: Theme) {}
    /// Where a folder or one of its files is, or `nil` when it is not on the map.
    func shape(of node: FSNode, file: String?, root: FSNode) -> MapShape? { nil }
    /// Whether there is nothing but this shape in view.
    func fillsView(_ shape: MapShape) -> Bool { false }
    /// A shape in the overlay's coordinates, `inset` points inside its edge.
    func outline(of shape: MapShape, inset: CGFloat) -> CGPath? { nil }
    func target(at point: CGPoint) -> MapTarget? { nil }
    /// What the map says in words, and whatever else of its own follows the camera.
    var caption: MapCaption? { nil }
    func placeDecorations(_ caption: MapCaption?) {}

    // MARK: Setup

    init(device: MTLDevice) {
        super.init(frame: .zero)
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm    // non-sRGB: the colours are already sRGB-encoded
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        // `presentsWithTransaction` is turned on only while resizing (see
        // viewWillStartLiveResize / setFrameSize): the synchronous commit +
        // waitUntilScheduled it implies must not tax every ordinary frame.
        metalLayer.presentsWithTransaction = false
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        wantsLayer = true
        // The CAMetalLayer is the view's *backing* layer (see makeBackingLayer), so
        // AppKit resizes it in lockstep with the view — no sublayer-frame lag / black
        // bands during a live drag. The overlay is a sublayer above it. AppKit must not
        // try to CG-redraw the metal layer, so its content-redraw policy is `.never`.
        layerContentsRedrawPolicy = .never
        layer?.masksToBounds = true
        overlay.setScale(2)
        overlay.layer.frame = bounds
        layer?.addSublayer(overlay.layer)
        themeChanged(Theme(isDark: true))
    }

    override func makeBackingLayer() -> CALayer { metalLayer }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: On screen or not

    /// Nobody sees a minimised or fully covered window. Its map waits: what happened
    /// meanwhile is drawn once, when it shows again.
    private var isShown: Bool { window?.occlusionState.contains(.visible) ?? false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        guard let window else { return leaveWindow() }
        center.addObserver(self, selector: #selector(occlusionChanged(_:)),
                           name: NSWindow.didChangeOcclusionStateNotification, object: window)
        watchEscape(true)
        // (Re)attached — e.g. after a map-mode switch: size the drawable for
        // this screen and present. Presenting while detached drains the
        // drawable pool (frames go to an uncomposited layer) and used to leave
        // the map black for seconds after a switch.
        setScale(window.backingScaleFactor)
        showAgain()
    }

    private func leaveWindow() {
        watchEscape(false)
        endDrag()
        finishMovement()     // breaks the CADisplayLink → self cycle on teardown
        sizeWork?.cancel()
        if let controller = inputs?.controller {
            DispatchQueue.main.async { controller.mapCamera(isInsideFolder: false) }
        }
    }

    @objc private func occlusionChanged(_ notification: Notification) {
        if isShown { showAgain() } else { finishMovement() }
    }

    private func showAgain() {
        guard isShown else { return }
        flush(animated: false)
        settleSize(animated: false)
        if isBuilt, needsRebuild(at: camera.rect), let inputs, let scanRoot {
            rebuildForCamera(inputs, root: scanRoot)      // resized while out of sight
            contentChanged()
        }
        placeOverlay()
        present()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard !inLiveResize else { return }   // don't fight the live-resize scale-down
        setScale(window?.backingScaleFactor ?? 2)
        present()
    }

    private func setScale(_ scale: CGFloat) {
        metalLayer.contentsScale = scale
        updateDrawableSize()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.setScale(scale)
        CATransaction.commit()
        placedOverlay = nil
        placeOverlay()
    }

    /// Size the drawable to the view exactly. (A pooled drawable + `contentsRect`
    /// crop was tried per SPEC-10 §3.6 to avoid per-frame IOSurface reallocation
    /// during a drag, but the crop mapping produced black bands — reverted; with
    /// resize now being camera-only, the realloc is the only remaining cost.)
    private func updateDrawableSize() {
        let scale = metalLayer.contentsScale
        metalLayer.drawableSize = CGSize(width: max(bounds.width * scale, 1),
                                         height: max(bounds.height * scale, 1))
    }

    // MARK: Resize (AppKit-driven: a camera move)

    // Synchronous presents (`presentsWithTransaction`) only while the window is
    // actually being resized — they keep the drawable atomic with the bounds, but
    // block the main thread until the GPU schedules, which is too expensive to pay
    // on every ordinary frame (zoom animation at 120 Hz, scan ticks).
    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        metalLayer.presentsWithTransaction = true
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        metalLayer.presentsWithTransaction = false
        settleSize(animated: true)
        present()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        let wasWhole = goal == wholeView
        let wasHome = WorldCamera(rect: goal).isNearly(homeView)
        super.setFrameSize(newSize)
        guard newSize != oldSize else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.layer.frame = bounds
        CATransaction.commit()
        updateDrawableSize()
        guard isBuilt, let inputs, let scanRoot else { return flush(animated: false) }
        // This frame's present must stay atomic with the bounds change (no
        // band behind a split-divider drag); reverted below unless a window
        // live-resize keeps the synchronous path on.
        metalLayer.presentsWithTransaction = true
        finishMovement()
        if wasWhole {
            camera.rect = wholeView
        } else if wasHome {
            camera.rect = homeView
        } else if oldSize.width > 1, oldSize.height > 1 {
            // Free camera: keep the scale, reveal more/less world (map-window feel).
            let w = camera.rect.width * newSize.width / oldSize.width
            let h = camera.rect.height * newSize.height / oldSize.height
            camera.rect = clamped(CGRect(x: camera.rect.midX - w / 2, y: camera.rect.midY - h / 2,
                                         width: w, height: h))
        }
        if needsRebuild(at: camera.rect), isShown {
            rebuildForCamera(inputs, root: scanRoot)
            contentChanged()
        }
        placeOverlay()
        present()
        if !inLiveResize {
            metalLayer.presentsWithTransaction = false
            waitForSize()
        }
    }

    /// The divider of the split view, a full-screen switch or a tiled window change
    /// the size without a live resize: wait for it to hold still.
    private var sizeWork: DispatchWorkItem?
    private func waitForSize() {
        sizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settleSize(animated: true) }
        sizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func settleSize(animated: Bool) {
        guard isBuilt, isShown, !inLiveResize, transition?.isFlight != true,
              bounds.width > 1, bounds.height > 1, let inputs, let scanRoot else { return }
        let veil = shownSelection
        guard sizeSettled(inputs, root: scanRoot,
                          animated: animated && canAnimate && !inputs.isScanning) else { return }
        selectionOrigin = veil
        contentChanged()
        present()
    }

    // MARK: SwiftUI → view

    private struct Changes: OptionSet {
        let rawValue: Int
        static let tree = Changes(rawValue: 1)
        static let data = Changes(rawValue: 2)
        static let place = Changes(rawValue: 4)
        static let paint = Changes(rawValue: 8)
        static let selection = Changes(rawValue: 16)
    }
    /// Told by SwiftUI and not drawn yet.
    private var changes: Changes = []
    private var isBuilt = false

    final func apply(_ new: MapInputs) {
        let old = inputs
        inputs = new
        var root = new.zoomRoot
        while let parent = root?.parent { root = parent }
        let isNewTree = old == nil || root !== scanRoot
        scanRoot = root
        if old?.theme.isDark != new.theme.isDark || old?.theme.scale != new.theme.scale {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            themeChanged(new.theme)
            CATransaction.commit()
            placedOverlay = nil
            changes.insert(.selection)
        }
        guard root != nil else {
            finishMovement()
            changes = []
            isBuilt = false
            clear()
            contentChanged()
            present()
            return
        }
        if isNewTree { changes.insert(.tree) }
        if let old {
            // The files of a folder are not listed during a scan: its end is a change.
            if new.version != old.version || new.isScanning != old.isScanning { changes.insert(.data) }
            if isLaidOutFromZoomRoot, new.zoomRoot !== old.zoomRoot { changes.insert(.data) }
            if new.zoomRequestID != old.zoomRequestID { changes.insert(.place) }
            if !new.paints(like: old) { changes.insert(.paint) }
            if !new.selects(like: old) { changes.insert(.selection) }
        }
        flush(animated: true)
    }

    /// A live scan publishes ten times a second. Fewer drawings are easier to follow,
    /// and leave the main thread to the window.
    private static let scanInterval: CFTimeInterval = 0.4
    private var lastRefresh: CFTimeInterval = 0
    private var refreshScheduled = false

    /// Draw what changed, now or as soon as it makes sense.
    private func flush(animated: Bool) {
        guard !changes.isEmpty, isShown, bounds.width > 1, bounds.height > 1,
              let inputs, let scanRoot else { return }
        let animated = animated && canAnimate
        var isNew = true
        if changes.contains(.tree) || !isBuilt {
            finishMovement()
            changes = []
            fileAttempts.removeAll()
            reset(inputs, root: scanRoot)
            isBuilt = true
            lastRefresh = CACurrentMediaTime()
        } else if changes.contains(.place) {
            let dataChanged = changes.contains(.data)
            let paintChanged = changes.contains(.paint)
            changes = []
            stopMovement()
            if paintChanged, !dataChanged { repaint(inputs) }
            navigate(inputs, root: scanRoot, dataChanged: dataChanged, animated: animated)
        } else {
            isNew = false
            // A flight has its tiles for both ends: they change once it has landed.
            let isFlying = transition?.isFlight == true
            if changes.contains(.data), !isFlying, isRefreshDue(inputs) {
                changes.subtract([.data, .paint])
                lastRefresh = CACurrentMediaTime()
                // A live scan restructures the map violently: sliding tiles would
                // never land, and read as scattered squares. Every frame of it is a
                // coherent tiling instead.
                let veil = shownSelection
                isNew = refresh(inputs, root: scanRoot, animated: animated && !inputs.isScanning)
                if isNew { selectionOrigin = veil }
                changes.insert(.selection)
            }
            if changes.contains(.paint), !isFlying {
                changes.remove(.paint)
                repaint(inputs)
                isNew = true
            }
            guard isNew || changes.contains(.selection) else { return }
            changes.remove(.selection)
        }
        contentChanged()
        if isNew { present() }
    }

    private func isRefreshDue(_ inputs: MapInputs) -> Bool {
        let wait = inputs.isScanning ? lastRefresh + Self.scanInterval - CACurrentMediaTime() : 0
        guard wait > 0 else { return true }
        if !refreshScheduled {
            refreshScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.refreshScheduled = false
                self?.flush(animated: true)
            }
        }
        return false
    }

    /// The tiles or the selection are not the same: find again what is outlined.
    private func contentChanged() {
        if let inputs, let scanRoot, let node = inputs.selection {
            selectionShape = shape(of: node, file: inputs.selectedFile, root: scanRoot)
        } else {
            selectionShape = nil
        }
        if transition == nil { selectionOrigin = nil }
        hovered = isDragging ? nil : targetUnderPointer()
        placeOverlay()
        scheduleReport()
    }

    /// Where the camera is, or where it is going by itself.
    final var goal: CGRect { transition?.camera?.to ?? camera.rect }

    /// The camera is closer than the folder the map is on.
    private var isInsideFolder: Bool { goal.width < 0.97 * homeView.width }

    /// Tell the breadcrumb. Never from inside a view update.
    final func reportCamera() { inputs?.controller.mapCamera(isInsideFolder: isInsideFolder) }

    /// Whether a folder is still on the map. A node replaced by a new reading of its
    /// folder leaves the tree at once, but learns it a moment later.
    final func isInTree(_ node: FSNode) -> Bool {
        var top = node
        while let parent = top.parent { top = parent }
        return top === scanRoot
    }

    // MARK: Files

    private var fileAttempts: [ObjectIdentifier: Int] = [:]
    private var fileRetryScheduled = false

    /// The files of a folder whose block is large enough to show them one by one.
    /// `nil` = still being listed: the listing publishes a new version when it
    /// lands, and the map looks again by itself in case it doesn't.
    final func files(of node: FSNode) -> [FileTileInfo]? {
        guard let controller = inputs?.controller, controller.isHostScan, !controller.isScanning else { return [] }
        let items = controller.filesIn(node)
        let id = ObjectIdentifier(node)
        if items.isEmpty && node.directFileCount > 0 {
            let attempts = fileAttempts[id, default: 0]
            guard attempts < 3 else { return [] }   // failed/blocked: keep the aggregate block
            fileAttempts[id] = attempts + 1
            scheduleFileRetry()
            return nil
        }
        fileAttempts[id] = nil
        return items.map {
            FileTileInfo(name: $0.name, size: $0.physical, extName: OutlineRowView.extDisplay($0.name),
                         divergence: $0.divergence)
        }
    }

    private func scheduleFileRetry() {
        guard !fileRetryScheduled else { return }
        fileRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.fileRetryScheduled = false
            self.changes.insert(.data)
            self.flush(animated: true)
        }
    }

    // MARK: The clock

    /// The one movement under way: tiles sliding or fading, and the camera going along
    /// with them, or flying.
    struct Transition {
        /// Both ends of the way, when the camera moves by itself.
        let camera: (from: CGRect, to: CGRect)?
        let isFlight: Bool
        let duration: CFTimeInterval
        fileprivate var start: CFTimeInterval?
        /// 0 → 1, eased.
        fileprivate(set) var progress = 0.0
    }
    private(set) final var transition: Transition?
    private var clock: CADisplayLink?

    final var canAnimate: Bool { isShown && !inLiveResize && !prefersReducedMotion }

    final func begin(_ duration: CFTimeInterval, camera path: (from: CGRect, to: CGRect)? = nil,
                     isFlight: Bool = false) {
        transition = Transition(camera: path, isFlight: isFlight, duration: duration)
        guard clock == nil else { return }
        let link = displayLink(target: self, selector: #selector(advanceClock(_:)))
        link.add(to: .main, forMode: .common)
        clock = link
    }

    /// Drop a movement the new drawing has nothing to do with.
    final func endTransition() { transition = nil }

    @objc private func advanceClock(_ link: CADisplayLink) {
        guard var now = transition else { return stopClock() }
        let start = now.start ?? link.timestamp
        let t = min(1, max(0, (link.timestamp - start) / now.duration))
        now.start = start
        now.progress = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
        transition = now
        if t >= 1 {
            finishMovement()
            contentChanged()
            present()
            flush(animated: true)      // what waited for the landing
            settleSize(animated: true)
            return
        }
        if let path = now.camera {
            camera.rect = now.isFlight ? Self.flight(path.from, path.to, now.progress)
                                       : path.from.lerp(to: path.to, CGFloat(now.progress))
        }
        placeOverlay()
        present()
    }

    private func stopClock() {
        clock?.invalidate()
        clock = nil
    }

    /// End the movement where it was going.
    private func finishMovement() {
        stopClock()
        guard let last = transition else { return }
        transition = nil
        selectionOrigin = nil
        if let path = last.camera { camera.rect = path.to }
        settle()
    }

    /// End it here: the camera is wanted elsewhere. Colours may go on fading.
    private func stopMovement() {
        guard let last = transition, last.camera != nil else { return }
        guard last.isFlight, let inputs, let scanRoot else { return finishMovement() }
        // The tiles of a flight are those of its two ends, not of here.
        rebuildForCamera(inputs, root: scanRoot)
        contentChanged()
    }

    /// Geometric interpolation of the viewport (constant-velocity zoom) between two
    /// framings.
    ///
    /// The centre moves with the zoom, not with the time: every viewport on the way is
    /// then between the two ends, and what is drawn for them covers the whole flight.
    /// Linear in time, a dive was close long before it was above its target.
    private static func flight(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        guard abs(b.width - a.width) > a.width * 1e-6 else { return a.lerp(to: b, CGFloat(t)) }
        let width = a.width * CGFloat(pow(Double(b.width / a.width), t))
        return a.lerp(to: b, (width - a.width) / (b.width - a.width))
    }

    // MARK: Drawing

    private var presentRetryScheduled = false

    /// Push the current drawing to screen through the camera — a pure GPU render.
    /// Never while detached or hidden (drawables presented to an uncomposited layer
    /// are lost and drain the pool); a dropped frame schedules one retry so the map
    /// can't stay blank until the next data tick.
    private func present() {
        guard isShown, bounds.width > 1, bounds.height > 1 else { return }
        guard !render(progress: Float(transition?.progress ?? 1)), !presentRetryScheduled else { return }
        presentRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.presentRetryScheduled = false
            self?.present()
        }
    }

    private struct OverlayState: Equatable {
        let camera: CGRect
        let size: CGSize
        let selection: MapShape?
        let hover: MapShape?
        let caption: MapCaption?
    }
    private var placedOverlay: OverlayState?
    /// Where the selection is, and where it comes from during a morph.
    private var selectionShape: MapShape?
    private var selectionOrigin: MapShape?

    /// The selection where the screen has it now.
    private var shownSelection: MapShape? {
        guard let origin = selectionOrigin, let transition else { return selectionShape }
        return selectionShape?.from(origin, transition.progress)
    }

    private func placeOverlay() {
        // Around the whole view there is nothing left to darken.
        let selection = shownSelection.flatMap { fillsView($0) ? nil : $0 }
        let state = OverlayState(camera: camera.rect, size: bounds.size, selection: selection,
                                 hover: hovered?.shape, caption: caption)
        guard state != placedOverlay else { return }
        placedOverlay = state
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.show(selection: selection.flatMap(selectionPaths),
                     hover: hovered.flatMap { outline(of: $0.shape, inset: 0.75) }, in: bounds)
        placeDecorations(state.caption)
        CATransaction.commit()
    }

    private func selectionPaths(_ shape: MapShape) -> MapOverlay.Selection? {
        guard let area = outline(of: shape, inset: 0), let inner = outline(of: shape, inset: 2),
              let outer = outline(of: shape, inset: 1) else { return nil }
        return MapOverlay.Selection(area: area, inner: inner, outer: outer)
    }

    // MARK: Moving the camera by hand

    private func moveCamera(_ move: (inout WorldCamera) -> Void) {
        guard isBuilt, let inputs, let scanRoot else { return }
        let wasMoving = transition?.camera != nil
        stopMovement()
        let before = camera.rect
        move(&camera)
        camera.rect = clamped(camera.rect)
        guard camera.rect != before || wasMoving else { return }
        if needsRebuild(at: camera.rect) {
            rebuildForCamera(inputs, root: scanRoot)
            contentChanged()
        } else {
            placeOverlay()
            scheduleReport()
        }
        present()
        cameraMovedByHand()
    }

    override func scrollWheel(with event: NSEvent) {
        if event.phase != [] || event.momentumPhase != [] {
            // The tail of a swipe must not stop a flight that started after it.
            if event.momentumPhase != [], transition?.isFlight == true { return }
            // Trackpad: two-finger pan — the content follows the fingers
            // (`scrollingDelta` already folds in the natural-scrolling preference).
            let delta = CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)
            moveCamera { $0.pan(byView: delta, viewSize: bounds.size) }
        } else {
            // Mouse wheel: zoom toward the cursor (the Maps convention). Precise
            // devices report pixel deltas (±tens per notch) where a classic wheel
            // reports lines (±1–3): normalise to "steps" and bound the per-event
            // factor so one notch is a smooth ×1.15, never a teleport.
            guard event.scrollingDeltaY != 0 else { return }
            let steps = event.hasPreciseScrollingDeltas
                ? event.scrollingDeltaY / 12
                : event.scrollingDeltaY
            let factor = min(2.0, max(0.5, pow(1.15, steps)))
            let anchor = topLeftPoint(event)
            moveCamera { $0.zoom(by: factor, anchorView: anchor, viewSize: bounds.size) }
        }
    }

    override func magnify(with event: NSEvent) {
        let factor = 1 + event.magnification
        guard factor > 0 else { return }
        let anchor = topLeftPoint(event)
        moveCamera { $0.zoom(by: factor, anchorView: anchor, viewSize: bounds.size) }
    }

    /// Mouse location in top-left view coordinates (the world's orientation).
    private func topLeftPoint(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    // MARK: Mouse

    /// A mouse without a wheel to scroll sideways still has to pan: hold and drag.
    /// Shorter than this it is a click that slipped.
    private static let dragThreshold: CGFloat = 4
    private var pressPoint: CGPoint?
    private var isDragging = false

    override func mouseDown(with event: NSEvent) {
        // Control-click is a right-click: AppKit's to handle.
        guard !event.modifierFlags.contains(.control) else { return super.mouseDown(with: event) }
        pressPoint = topLeftPoint(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let from = pressPoint else { return }
        let p = topLeftPoint(event)
        let delta = CGSize(width: p.x - from.x, height: p.y - from.y)
        if !isDragging {
            guard isBuilt, transition?.isFlight != true, camera.rect != wholeView,
                  delta.width * delta.width + delta.height * delta.height
                    >= Self.dragThreshold * Self.dragThreshold else { return }
            isDragging = true
            NSCursor.closedHand.push()
            setHover(nil)
        }
        pressPoint = p
        moveCamera { $0.pan(byView: delta, viewSize: bounds.size) }
    }

    override func mouseUp(with event: NSEvent) {
        pressPoint = nil
        guard !isDragging else { return endDrag() }
        guard transition?.isFlight != true, let inputs else { return }   // let a flight finish
        let target = target(at: convert(event.locationInWindow, from: nil))
        if event.clickCount >= 2 {
            open(target, inputs.controller)
        } else {
            select(target, inputs)
        }
    }

    private func endDrag() {
        guard isDragging else { return }
        isDragging = false
        pressPoint = nil
        NSCursor.pop()
        scheduleReport()
    }

    /// Double-click: open a file, dive into a folder, or pull back where there is
    /// nothing to dive into.
    private func open(_ target: MapTarget?, _ controller: ScanController) {
        guard let target else { return controller.zoomOut() }
        if let file = target.file {
            guard let base = controller.path(for: target.node) else { return }
            controller.openItem((base == "/" ? "/" : base + "/") + file.name)
        } else if target.node.isDirectory, canDive(into: target) {
            controller.zoom(into: target.node)
        } else {
            controller.zoomOut()
        }
    }

    func canDive(into target: MapTarget) -> Bool { target.part != .hub }

    /// Click: select, or let go of what is already selected and of the veil around it.
    private func select(_ target: MapTarget?, _ inputs: MapInputs) {
        let controller = inputs.controller
        guard let target, target.part != .hub else {
            if let whole = inputs.zoomRoot { controller.reveal(whole) }
            return
        }
        if inputs.selection === target.node, inputs.selectedFile == target.file?.name {
            controller.clearSelection()
        } else if let file = target.file {
            controller.reveal(fileNamed: file.name, in: target.node)
        } else {
            controller.reveal(target.node)
        }
    }

    // MARK: Escape

    private var escapeMonitor: Any?

    /// Escape lifts the veil. Through a monitor rather than as first responder: the
    /// keyboard belongs to the list, whose arrows and ⌘⌫ must go on working after a
    /// click on the map.
    private func watchEscape(_ isOn: Bool) {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        guard isOn else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.liftsVeil(event) == true ? nil : event
        }
    }

    private func liftsVeil(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53,
              event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
              let window, event.window === window, window.attachedSheet == nil,
              !(window.firstResponder is NSText),      // leaving a text field comes first
              placedOverlay?.selection != nil, let controller = inputs?.controller else { return false }
        controller.clearSelection()
        return true
    }

    // MARK: Hover

    private var hovered: MapTarget?
    /// What the pill shows now, so a refresh that changes nothing stays silent.
    private var shownHover: HoverInfo?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard transition?.isFlight != true else { return }
        let target = target(at: convert(event.locationInWindow, from: nil))
        if target?.shape != hovered?.shape { setHover(target) }
    }

    override func mouseExited(with event: NSEvent) { setHover(nil) }

    private func setHover(_ target: MapTarget?) {
        hovered = target
        placeOverlay()
        let info = target.map(hoverInfo)
        guard info != shownHover else { return }
        shownHover = info
        onHover?(info)
    }

    private var reportScheduled = false

    /// The map can change under a still pointer (wheel zoom, live refresh, a
    /// deletion), and AppKit only reports pointers that move: look again. Deferred,
    /// like what the breadcrumb wants to know of the camera, because a rebuild runs
    /// inside SwiftUI's own update, where no observed state must be written.
    private func scheduleReport() {
        guard !reportScheduled else { return }
        reportScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportScheduled = false
            if !self.isDragging { self.setHover(self.targetUnderPointer()) }
            guard self.isBuilt, self.window != nil, self.transition?.isFlight != true else { return }
            self.reportCamera()
        }
    }

    private func targetUnderPointer() -> MapTarget? {
        guard let window, window.isKeyWindow, transition?.isFlight != true else { return nil }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(p) ? target(at: p) : nil
    }

    private func hoverInfo(for target: MapTarget) -> HoverInfo {
        let node = target.node
        var painter = inputs.map { MapPainter($0) }
        let isLeaving = painter?.isLeaving(node, file: target.file) ?? false
        if let file = target.file {
            return HoverInfo(title: file.name, isDirectory: false,
                             sizeText: Self.sizeText(onDisk: file.size, divergence: file.divergence),
                             typeName: mapTypeName(file: file, node: node, isFileBlock: false),
                             isBeingRemoved: isLeaving)
        }
        // Only a whole folder has the size of the folder; the rest are parts of it.
        let title: String
        switch target.part {
        case .whole, .hub:
            title = pathFromHere(node)
        case .looseFiles:
            title = (target.bytes < node.directFilesPhysical ? "Other files in " : "Files in ") + pathFromHere(node)
        case .smallItems:
            title = "Small items in " + pathFromHere(node)
        }
        let isWhole = target.part == .whole || target.part == .hub
        return HoverInfo(title: title, isDirectory: node.isDirectory && target.part != .looseFiles,
                         sizeText: Self.sizeText(onDisk: target.bytes, divergence: isWhole ? node.divergence : nil),
                         typeName: target.part == .smallItems || target.part == .hub ? nil
                            : mapTypeName(file: nil, node: node, isFileBlock: target.part == .looseFiles),
                         verdict: target.part == .hub ? nil : inputs?.controller.verdict(for: node),
                         isBeingRemoved: isLeaving)
    }

    /// "75 MB · 512 GB apparent (sparse)" when the tile hides a divergence;
    /// plain on-disk size otherwise.
    private static func sizeText(onDisk: Int64, divergence: SizeDivergence?) -> String {
        guard let d = divergence else { return Format.bytes(onDisk) }
        return "\(Format.bytes(onDisk)) · \(Format.bytes(d.apparent)) apparent (\(d.label))"
    }

    /// Path of a node relative to the current zoom root — so identical folder names
    /// (`Caches`, `node_modules`) are distinguishable on hover.
    final func pathFromHere(_ node: FSNode) -> String {
        guard let zoom = inputs?.zoomRoot, node !== zoom else { return node.name }
        var parts: [String] = []
        var cur: FSNode? = node
        while let n = cur, n !== zoom { parts.append(n.name); cur = n.parent }
        return parts.reversed().joined(separator: "/")
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard transition?.isFlight != true, let inputs,
              let target = target(at: convert(event.locationInWindow, from: nil)) else { return nil }
        var painter = MapPainter(inputs)
        let menu = NSMenu()
        menu.autoenablesItems = false
        MapContextMenu.fill(menu, for: target, controller: inputs.controller,
                            isBeingRemoved: painter.isLeaving(target.node, file: target.file),
                            window: window, reportError: { [weak self] in self?.reportError?($0) })
        return menu.numberOfItems > 0 ? menu : nil
    }
}
