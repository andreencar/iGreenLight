import Foundation
import Metal
import Testing
@testable import iGreenLight

/// Spatial Fill's generated bars with the HUD kept out of what the network is given (`GeneratedBarsHUDMask`):
/// the geometry, the limit, and the tile pass against the CPU reference.
@Suite(.serialized) struct SpatialFillGeneratedHUDTests {
    static let wide = GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false)
    static let widePerBar = GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false, tiles: 2)
    static let tallPerBar = GeneratedBarsLayout(expansion: 1.15, sourceAspect: 16.0 / 9, vertical: true, tiles: 2)
    /// A minimap at the bottom left.
    static let minimap = HUDBox(x0: 0, y0: 0.6, x1: 0.15, y1: 0.95)

    // MARK: Geometry

    @Test func aBoxIsGrownByTheMarginAndClippedToThePicture() {
        let m = GeneratedBarsHUDMask(boxes: [Self.minimap], layout: Self.wide)
        #expect(m.boxes.count == 1)
        let b = m.boxes[0], mx = GeneratedBarsHUDMask.margin / (16.0 / 9), my = GeneratedBarsHUDMask.margin
        // The same distance on screen both ways: the margin is in picture heights.
        #expect(b.x0 == 0 && abs(b.x1 - (0.15 + mx)) < 1e-12 && abs(b.y0 - (0.6 - my)) < 1e-12 && abs(b.y1 - (0.95 + my)) < 1e-12)
        #expect(m.tiles == [true, false])
        #expect(m.masks(tile: 0, u: 0.05, v: 0.8))
        #expect(m.masks(tile: 0, u: 0.15 + mx / 2, v: 0.6 - my / 2), "inside the margin")
        #expect(!m.masks(tile: 0, u: 0.15 + 2 * mx, v: 0.8) && !m.masks(tile: 0, u: 0.05, v: 0.5))
        let values = m.shaderValues
        #expect(values.count == 1 + GeneratedBarsHUDMask.maxBoxes)
        #expect(values[0] == SIMD4(1, 1, 0, 0))
        #expect(values[1] == SIMD4(0, Float(0.6 - my), Float(0.15 + mx), Float(0.95 + my)))
        #expect(values[2] == .zero)
    }

    @Test func noBoxesMaskNothing() {
        #expect(GeneratedBarsHUDMask(boxes: [], layout: Self.wide) == .none)
        #expect(GeneratedBarsHUDMask.none.shaderValues.allSatisfy { $0 == .zero })
        #expect(!GeneratedBarsHUDMask.none.masks(tile: 0, u: 0.5, v: 0.5))
    }

    @Test func theShareIsOfThePictureATileHoldsAndOverlapsCountOnce() {
        let grown = GeneratedBarsHUDMask(boxes: [Self.minimap], layout: Self.wide).boxes
        let area = (grown[0].x1 - grown[0].x0) * (grown[0].y1 - grown[0].y0)
        // One tile holds the whole picture.
        #expect(GeneratedBarsHUDMask.known(tile: 0, layout: Self.wide) == 0...1)
        #expect(abs(GeneratedBarsHUDMask.share(grown, tile: 0, layout: Self.wide) - area) < 1e-12)
        #expect(abs(GeneratedBarsHUDMask.share(grown + grown, tile: 0, layout: Self.wide) - area) < 1e-12)
        // Two that overlap in part: the union.
        let a = HUDBox(x0: 0, y0: 0, x1: 0.2, y1: 0.2), b = HUDBox(x0: 0.1, y0: 0.1, x1: 0.3, y1: 0.3)
        #expect(abs(GeneratedBarsHUDMask.share([a, b], tile: 0, layout: Self.wide) - 0.07) < 1e-12)
        // A tile per bar: the left one holds the picture up to `context`, the right one the rest; a box counts
        // only where it is in the tile's part.
        let two = Self.widePerBar
        #expect(GeneratedBarsHUDMask.known(tile: 0, layout: two) == 0...two.context)
        #expect(GeneratedBarsHUDMask.known(tile: 1, layout: two) == (1 - two.context)...1)
        #expect(abs(GeneratedBarsHUDMask.share(grown, tile: 0, layout: two) - area / two.context) < 1e-12)
        #expect(GeneratedBarsHUDMask.share(grown, tile: 1, layout: two) == 0)
        let across = HUDBox(x0: 0.2, y0: 0, x1: 0.8, y1: 0.5)
        #expect(abs(GeneratedBarsHUDMask.share([across], tile: 0, layout: two) - (two.context - 0.2) * 0.5 / two.context) < 1e-12)
    }

    @Test func aTileWithTooMuchHUDIsNotMaskedAtAll() {
        // Both sides of the picture from top to bottom: 42 % with the margin, over the limit of a third.
        let sides = [HUDBox(x0: 0, y0: 0, x1: 0.2, y1: 1), HUDBox(x0: 0.8, y0: 0, x1: 1, y1: 1)]
        let one = GeneratedBarsHUDMask(boxes: sides, layout: Self.wide)
        #expect(one == .none)
        #expect(!one.masks(tile: 0, u: 0.1, v: 0.5))
        // Just under the limit, it is masked.
        let under = GeneratedBarsHUDMask(boxes: [HUDBox(x0: 0, y0: 0, x1: 0.3, y1: 1)], layout: Self.wide)
        #expect(under.tiles == [true, false] && under.masks(tile: 0, u: 0.1, v: 0.5))
        #expect(GeneratedBarsHUDMask.share(under.boxes, tile: 0, layout: Self.wide) <= GeneratedBarsHUDMask.maxShare)

        // A tile per bar, each judged on its own: a panel down the whole left side is most of the left tile's
        // picture, a small box at the right is little of the right one's.
        let mixed = GeneratedBarsHUDMask(boxes: [HUDBox(x0: 0, y0: 0, x1: 0.3, y1: 1), HUDBox(x0: 0.9, y0: 0.1, x1: 1, y1: 0.3)], layout: Self.widePerBar)
        #expect(mixed.tiles == [false, true])
        #expect(!mixed.masks(tile: 0, u: 0.1, v: 0.5) && mixed.masks(tile: 1, u: 0.95, v: 0.2))
        // Over the limit in both: nothing left.
        let both = GeneratedBarsHUDMask(boxes: [HUDBox(x0: 0, y0: 0, x1: 0.3, y1: 1), HUDBox(x0: 0.7, y0: 0, x1: 1, y1: 1)], layout: Self.widePerBar)
        #expect(both == .none)
    }

    @Test func barsAboveAndBelowUseTheSameBoxes() {
        // A compass along the top: in the top tile's part of the picture, not in the bottom one's.
        let m = GeneratedBarsHUDMask(boxes: [HUDBox(x0: 0.3, y0: 0, x1: 0.7, y1: 0.1)], layout: Self.tallPerBar)
        #expect(m.tiles == [true, false])
        #expect(m.masks(tile: 0, u: 0.5, v: 0.05) && !m.masks(tile: 1, u: 0.5, v: 0.05))
        let range = GeneratedBarsHUDMask.known(tile: 0, layout: Self.tallPerBar)
        #expect(range.lowerBound == 0 && abs(range.upperBound - Self.tallPerBar.context) < 1e-12)
    }

    @Test func noMoreBoxesThanTheShaderHasRoomFor() {
        let many = (0..<12).map { HUDBox(x0: 0, y0: Double($0) * 0.05, x1: 0.02, y1: Double($0) * 0.05 + 0.01) }
        let m = GeneratedBarsHUDMask(boxes: many, layout: Self.wide)
        #expect(m.boxes.count == GeneratedBarsHUDMask.maxBoxes)
        #expect(m.shaderValues.count == 1 + GeneratedBarsHUDMask.maxBoxes)
    }

    /// The detector Smart mode uses, on its own as the renderer runs it for the generated modes: a panel that
    /// stays put over a moving world ends up masked, a world without one doesn't.
    @Test func whatTheDetectorFindsIsMasked() {
        let d = SpatialFillHUD(), plain = SpatialFillHUD()
        for i in 0..<120 {
            d.update(SpatialFillHUDTests.frame(shift: i * 2, hud: true), dt: 1.0 / 60)
            plain.update(SpatialFillHUDTests.frame(shift: i * 2, hud: false), dt: 1.0 / 60)
        }
        for layout in [Self.wide, Self.widePerBar] {
            let m = GeneratedBarsHUDMask(boxes: d.boxes, layout: layout)
            // The panel is at 6…40 × 6…36 of 256 × 144, next to the left bar.
            #expect(m.tiles == [true, false], "\(layout)")
            for (x, y) in [(6.5, 6.5), (39.5, 35.5), (23.0, 21.0)] { #expect(m.masks(tile: 0, u: x / 256, v: y / 144)) }
            #expect(!m.masks(tile: 0, u: 0.5, v: 0.5))
            #expect(GeneratedBarsHUDMask(boxes: plain.boxes, layout: layout) == .none)
        }
    }

    // MARK: The tile pass

    @Test func theTilePassMasksTheHUDAsTheCPUTilesDo() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let lib = try device.makeDefaultLibrary(bundle: .main)
        let queue = try #require(device.makeCommandQueue())
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
        pd.fragmentFunction = lib.makeFunction(name: "spatial_fill_tiles_fragment")
        pd.colorAttachments[0].pixelFormat = .rgba8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: pd)

        let img = SpatialFillGPUTests.picture()
        let sd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: img.width, height: img.height, mipmapped: false)
        let src = try #require(device.makeTexture(descriptor: sd))
        src.replace(region: MTLRegionMake2D(0, 0, img.width, img.height), mipmapLevel: 0, withBytes: img.pixels, bytesPerRow: img.width * 4)
        let r = GeneratedBarsRenderer.resolution

        func draw(_ layout: GeneratedBarsLayout, _ hud: GeneratedBarsHUDMask) throws -> [UInt8] {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: r, height: r * layout.tiles, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            let out = try #require(device.makeTexture(descriptor: d))
            let cmd = try #require(queue.makeCommandBuffer())
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = out
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
            var values = layout.shaderValues(resolution: r), hudValues = hud.shaderValues
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(src, index: 0)
            enc.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 0)
            enc.setFragmentBytes(&hudValues, length: MemoryLayout<SIMD4<Float>>.stride * hudValues.count, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            var bytes = [UInt8](repeating: 0, count: r * r * layout.tiles * 4)
            out.getBytes(&bytes, bytesPerRow: r * 4, from: MTLRegionMake2D(0, 0, r, r * layout.tiles), mipmapLevel: 0)
            return bytes
        }
        /// The tile pixel that has the picture at `u`, `v` in tile `k`.
        func offset(_ layout: GeneratedBarsLayout, tile k: Int, u: Double, v: Double) -> Int {
            let along = ((layout.vertical ? v : u) - layout.origin(tile: k)) / layout.span, cross = layout.vertical ? u : v
            let a = min(max(Int(along * Double(r)), 0), r - 1), c = min(max(Int(cross * Double(r)), 0), r - 1)
            return (k * r * r + (layout.vertical ? a : c) * r + (layout.vertical ? c : a)) * 4
        }
        func holes(_ tiles: [UInt8]) -> Int { stride(from: 3, to: tiles.count, by: 4).reduce(0) { $0 + (tiles[$1] == 0 ? 1 : 0) } }

        // (layout, boxes, a point of the picture that is masked and the tile it is in, the other tile unmasked there)
        let top = HUDBox(x0: 0.3, y0: 0, x1: 0.7, y1: 0.1), right = HUDBox(x0: 0.88, y0: 0.05, x1: 1, y1: 0.3)
        let cases: [(GeneratedBarsLayout, [HUDBox], Int, Double, Double)] = [
            (Self.wide, [Self.minimap, right], 0, 0.07, 0.8),
            (Self.widePerBar, [Self.minimap, right], 1, 0.95, 0.2),
            (GeneratedBarsLayout(expansion: 2, sourceAspect: 16.0 / 9, vertical: false, tiles: 2), [Self.minimap], 0, 0.07, 0.8),
            (Self.tallPerBar, [top], 0, 0.5, 0.05),
        ]
        for (layout, boxes, tile, u, v) in cases {
            let hud = GeneratedBarsHUDMask(boxes: boxes, layout: layout)
            #expect(hud.tiles[tile], "\(layout)")
            let gpu = try draw(layout, hud)
            let cpu = SpatialFillGeneratedReference.tiles(from: img, layout: layout, resolution: r, hud: hud)
            var worst = 0, masks = 0
            for i in stride(from: 0, to: gpu.count, by: 4) {
                if gpu[i + 3] != cpu[i + 3] { masks += 1; continue }
                for c in 0..<3 { worst = max(worst, abs(Int(gpu[i + c]) - Int(cpu[i + c]))) }
                // To fill means black as well, like the bar.
                if gpu[i + 3] == 0 { #expect(gpu[i] == 0 && gpu[i + 1] == 0 && gpu[i + 2] == 0) }
            }
            #expect(worst <= 2, "worst difference \(worst) of 255, \(layout)")
            // A pixel whose centre is exactly on an edge (of the picture, of a box) may fall either way.
            #expect(masks <= r * layout.tiles, "\(masks) mask pixels differ, \(layout)")

            // The HUD is a hole in the tile that has it, and more is to fill than the bars alone.
            let plain = try draw(layout, .none)
            let empty = try draw(layout, GeneratedBarsHUDMask(boxes: [], layout: layout))
            #expect(plain == empty)
            let at = offset(layout, tile: tile, u: u, v: v)
            #expect(plain[at + 3] == 255 && gpu[at + 3] == 0, "\(layout)")
            #expect(holes(gpu) > holes(plain))
            // Away from the boxes the tile is as it was.
            let centre = offset(layout, tile: tile, u: 0.5, v: 0.5)
            #expect(Array(gpu[centre..<(centre + 4)]) == Array(plain[centre..<(centre + 4)]))
        }

        // Over the limit: the tiles are exactly the unmasked ones.
        let over = GeneratedBarsHUDMask(boxes: [HUDBox(x0: 0, y0: 0, x1: 0.2, y1: 1), HUDBox(x0: 0.8, y0: 0, x1: 1, y1: 1)], layout: Self.wide)
        let overTiles = try draw(Self.wide, over), plainTiles = try draw(Self.wide, .none)
        #expect(overTiles == plainTiles)

        // A tile per bar, the HUD only at the left: the right tile is untouched.
        let leftOnly = GeneratedBarsHUDMask(boxes: [Self.minimap], layout: Self.widePerBar)
        let a = try draw(Self.widePerBar, leftOnly), b = try draw(Self.widePerBar, .none)
        #expect(a[(r * r * 4)...] == b[(r * r * 4)...])
        #expect(a[..<(r * r * 4)] != b[..<(r * r * 4)])
    }
}
