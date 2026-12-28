import Testing
import Metal
@testable import SpaceMatters

/// The treemap shader is MSL source compiled by the app itself (SwiftPM has no Metal
/// build step), so a broken shader edit can't fail the build — only the runtime init. The
/// GPU renderer is the *only* tile renderer (no CG fallback), so that failure must
/// be caught here, on any machine that has a Metal device, not discovered in the app.
struct TreemapMetalRendererTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func rendererInitialisesOnMetalHardware() {
        #expect(TreemapMetalRenderer() != nil,
                "shader compile or pipeline creation failed — the treemap cannot render")
    }

    // After a refresh the map compares what it would draw with what it shows, and
    // leaves the GPU alone when nobody could tell the difference.
    @Test func onlyAVisibleChangeIsAChange() {
        let tile = TileInstance(origin: SIMD4(100, 0, 50, 0), size: SIMD4(20, 0, 10, 0),
                                color: SIMD4(0.5, 0.4, 0.3, 1))
        #expect(tile.looksLike(tile, scale: (sx: 1, sy: 1)))
        var moved = tile
        moved.origin.x += 0.1
        #expect(moved.looksLike(tile, scale: (sx: 1, sy: 1)))
        #expect(!moved.looksLike(tile, scale: (sx: 10, sy: 1)))   // the same, seen from closer
        // Two small steps the same way end up further than one.
        var grown = moved
        grown.size.x += 0.2
        #expect(!grown.looksLike(tile, scale: (sx: 1, sy: 1)))
        var deeper = tile
        deeper.size.z += 1
        #expect(!deeper.looksLike(tile, scale: (sx: 1, sy: 1)))
        var painted = tile
        painted.color.y += 0.01
        #expect(!painted.looksLike(tile, scale: (sx: 1, sy: 1)))
        var dimmed = tile
        dimmed.size.w = 1
        #expect(!dimmed.looksLike(tile, scale: (sx: 1, sy: 1)))
    }

    @Test func onlyAVisibleChangeOfAnArcIsAChange() {
        let arc = ArcInstance(bbox: .zero, arc: SIMD4(0, 1, 90, 160), color: SIMD4(0.5, 0.4, 0.3, 0))
        var wider = arc
        wider.arc.y += 0.001                                      // 0.16 pt along the rim
        wider.bbox = SIMD4(1, 2, 3, 4)                            // only what the quad covers
        #expect(wider.looksLike(arc, scale: 1))
        #expect(!wider.looksLike(arc, scale: 4))
        var dimmed = arc
        dimmed.color.w = 1
        #expect(!dimmed.looksLike(arc, scale: 1))
    }
}
