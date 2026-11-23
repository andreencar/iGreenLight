import Foundation
import Metal
import simd
import Testing
@testable import iGreenLight

@Suite struct SpatialFillTests {
    /// 16:9 into the two screens the harness uses.
    static let expansions = [SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 2560.0 / 1080),
                             SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 32.0 / 9)]

    @Test func expansionIsOneWhenTheScreenIsNotWider() {
        #expect(SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 16.0 / 10) == 1)
        #expect(abs(SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 32.0 / 9) - 2) < 1e-9)
    }

    @Test(arguments: expansions)
    func panoramicTableShowsTheWholePictureInOrder(r: Double) {
        let lut = PanoramicWarp(expansion: r).lut
        #expect(lut.nodes.count == SpatialFillLUT.nodeCount)
        #expect(lut.nodes.first == 0)
        #expect(abs(lut.nodes.last! - 1) < 1e-6)
        for i in 1..<lut.nodes.count { #expect(lut.nodes[i] > lut.nodes[i - 1], "node \(i)") }
        // Symmetric about the middle.
        for i in 0..<lut.nodes.count / 2 { #expect(abs(lut.nodes[i] + lut.nodes[lut.nodes.count - 1 - i] - 1) < 1e-5) }
    }

    @Test(arguments: expansions)
    func panoramicSharesTheStretchBetweenMiddleAndSides(r: Double) {
        let w = PanoramicWarp(expansion: r)
        let lut = w.lut
        let middle = lut.stretch(at: 0.5, expansion: r), edge = lut.stretch(at: 0.002, expansion: r)
        #expect(middle >= 1 && middle < r, "the middle is stretched less than a uniform stretch")
        #expect(edge > r, "the sides take the rest")
        #expect(abs(middle - w.centreStretch) < 0.01)
        #expect(edge <= 1.5 * r + 0.05, "capped at 1.5 × the expansion")
    }

    @Test func noExpansionIsTheIdentity() {
        let lut = PanoramicWarp(expansion: 1).lut
        for (i, v) in lut.nodes.enumerated() { #expect(abs(Double(v) - Double(i) / 256) < 1e-6) }
    }

    @Test func warpBufferMatchesTheShaderLayout() {
        let b = MetalVideoRenderer.SpatialFillWarpBuffer(lut: .identity)
        #expect(b.bytes.count == 2336)   // float4 + 2 × 257 + 64 floats, rounded up to 16 bytes
        b.bytes.withUnsafeBytes { raw in
            let f = raw.bindMemory(to: Float.self)
            #expect(f[0] == 257)
            #expect(f[4] == 0 && f[4 + 128] == 0.5 && f[4 + 256] == 1)
        }
    }

    /// Renders a 256×144 source whose grey level is its column through `present_spatial_fill_fragment` into a
    /// 512×144 (32:9) screen with `mapping`, and the CPU reference with the same mapping.
    /// `vertical`: the source's grey level is its row instead, and the screen (256×168, 16:10.5) is taller than it.
    func renderBoth(vertical: Bool = false, _ mapping: (Double) -> SpatialFillMapping) throws -> (gpu: [UInt8], cpu: RGBAImage, width: Int, height: Int) {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let lib = try device.makeDefaultLibrary(bundle: .main)
        let queue = try #require(device.makeCommandQueue())
        let sw = 256, sh = 144, dw = vertical ? 256 : 512, dh = vertical ? 168 : 144
        func texture(_ w: Int, _ h: Int) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            return try #require(device.makeTexture(descriptor: d))
        }
        let source = try texture(sw, sh), out = try texture(dw, dh)
        var px = [UInt8](repeating: 255, count: sw * sh * 4)
        func level(_ x: Int, _ y: Int) -> UInt8 { vertical ? UInt8(y * 255 / (sh - 1)) : UInt8(x) }   // grey = source column (row)
        for y in 0..<sh { for x in 0..<sw {
            let g = level(x, y)
            let i = (y * sw + x) * 4
            px[i] = g; px[i + 1] = g; px[i + 2] = g
        } }
        source.replace(region: MTLRegionMake2D(0, 0, sw, sh), mipmapLevel: 0, withBytes: px, bytesPerRow: sw * 4)

        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
        d.fragmentFunction = lib.makeFunction(name: "present_spatial_fill_fragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        let state = try device.makeRenderPipelineState(descriptor: d)

        let r = vertical ? SpatialFillLUT.verticalExpansion(sourceAspect: Double(sw) / Double(sh), screenAspect: Double(dw) / Double(dh))
            : SpatialFillLUT.expansion(sourceAspect: Double(sw) / Double(sh), screenAspect: Double(dw) / Double(dh))
        let m = mapping(r)
        var table = MetalVideoRenderer.SpatialFillWarpBuffer(mapping: m)
        var params: [SIMD4<Float>] = [SIMD4(1, 1, 0, 0), .zero, SIMD4(1, 0.5, 0, 0), .zero, .zero]   // identity uv, no deband/EDR/ambient/sharpen

        let cmd = try #require(queue.makeCommandBuffer())
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = out
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
        enc.setRenderPipelineState(state)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentTexture(source, index: 1)
        enc.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.stride * params.count, index: 0)
        enc.setFragmentBytes(&table.bytes, length: table.bytes.count, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        #expect(cmd.error == nil)

        var bytes = [UInt8](repeating: 0, count: dw * dh * 4)
        out.getBytes(&bytes, bytesPerRow: dw * 4, from: MTLRegionMake2D(0, 0, dw, dh), mipmapLevel: 0)
        var reference = RGBAImage(width: sw, height: sh)
        for y in 0..<sh { for x in 0..<sw { let g = Double(level(x, y)); reference.set(x, y, SIMD4(g, g, g, 255)) } }
        let expected = SpatialFillReference.render(reference, width: dw, height: dh, baseline: .smart, mapping: m)
        return (bytes, expected, dw, dh)
    }

    func compareRow(_ o: (gpu: [UInt8], cpu: RGBAImage, width: Int, height: Int), _ y: Int) {
        for x in 0..<o.width {
            let gpu = Int(o.gpu[(y * o.width + x) * 4 + 1]), cpu = Int(o.cpu.pixels[(y * o.width + x) * 4 + 1])
            // The shader samples with clamp-to-zero, the reference clamps to the edge: pixels that read the
            // outermost source texel (grey 0 or 255) may differ. A steep stretch spreads it over a few pixels.
            if cpu == 0 || cpu == 255 { continue }
            #expect(abs(gpu - cpu) <= 1, "row \(y) column \(x): GPU \(gpu), reference \(cpu)")
        }
    }

    /// `present_spatial_fill_fragment` reads the picture where the CPU reference says.
    @Test func shaderFollowsTheReferenceMapping() throws {
        let o = try renderBoth { SpatialFillMapping(lut: PanoramicWarp(expansion: $0).lut) }
        compareRow(o, o.height / 2)
    }

    /// Vertical fill: the tables map the screen's height, the HUD weights go across its width.
    @Test func shaderFillsTheHeightOfATallerScreen() throws {
        let o = try renderBoth(vertical: true) { r in
            let main = SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams())
            let hud = SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams(), leftRigid: 0.2, rightRigid: 0.2)
            var rows = [Float](repeating: 0, count: SpatialFillMapping.rowCount)
            for i in 0..<20 { rows[i] = 1 }
            return SpatialFillMapping(lut: main, hudLUT: hud, rows: rows, vertical: true)
        }
        for x in [10, 128, 240] {   // down a column: compare with the reference
            for y in 0..<o.height {
                let gpu = Int(o.gpu[(y * o.width + x) * 4 + 1]), cpu = Int(o.cpu.pixels[(y * o.width + x) * 4 + 1])
                if cpu == 0 || cpu == 255 { continue }
                #expect(abs(gpu - cpu) <= 1, "column \(x) row \(y): GPU \(gpu), reference \(cpu)")
            }
        }
        // The whole height is picture: no bars.
        #expect(o.gpu[(1 * o.width + 128) * 4 + 1] < 20 && o.gpu[((o.height - 2) * o.width + 128) * 4 + 1] > 235)
    }

    @Test func transposingTurnsRowsIntoColumns() {
        var l = LumaImage(width: 3, height: 2)
        l.pixels = [1, 2, 3, 4, 5, 6]
        let t = l.transposed()
        #expect(t.width == 2 && t.height == 3 && t.pixels == [1, 4, 2, 5, 3, 6])
        let cells: [SpatialFillCellFeature] = (0..<6).map { SIMD3(Float($0), 0, 0) }
        #expect(SpatialFillAltAnalysis.transposed(cells, cols: 3, rows: 2).map { Int($0.x) } == [0, 3, 1, 4, 2, 5])
    }

    /// The same with a HUD table blended in by row: full weight at the top, none in the middle, half lower down.
    @Test func shaderBlendsTheHUDTableByRow() throws {
        let o = try renderBoth { r in
            let main = SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams())
            let hud = SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams(), leftRigid: 0.2, rightRigid: 0.15)
            var rows = [Float](repeating: 0, count: SpatialFillMapping.rowCount)
            for i in 0..<16 { rows[i] = 1 }
            for i in 40..<64 { rows[i] = 0.5 }
            return SpatialFillMapping(lut: main, hudLUT: hud, rows: rows)
        }
        for y in [5, o.height / 2, 120] { compareRow(o, y) }
        // The HUD rows really differ: rigid from the left edge (grey 0, 1, 2… one source column per 2 screen pixels).
        #expect(o.gpu[(5 * o.width + 40) * 4 + 1] != o.gpu[(72 * o.width + 40) * 4 + 1])
    }
}
