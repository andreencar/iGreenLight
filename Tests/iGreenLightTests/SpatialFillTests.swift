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
        #expect(b.bytes.count == 1056)   // float4 + 257 floats, rounded up to 16 bytes
        b.bytes.withUnsafeBytes { raw in
            let f = raw.bindMemory(to: Float.self)
            #expect(f[0] == 257)
            #expect(f[4] == 0 && f[4 + 128] == 0.5 && f[4 + 256] == 1)
        }
    }

    /// `present_spatial_fill_fragment` reads the picture where the CPU reference says.
    /// Source: 64 vertical stripes of distinct grey levels; screen 32:9. Each output column's grey identifies
    /// the source column it came from.
    @Test func shaderFollowsTheReferenceMapping() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let lib = try device.makeDefaultLibrary(bundle: .main)
        let queue = try #require(device.makeCommandQueue())
        let sw = 256, sh = 144, dw = 512, dh = 144
        func texture(_ w: Int, _ h: Int) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            return try #require(device.makeTexture(descriptor: d))
        }
        let source = try texture(sw, sh), out = try texture(dw, dh)
        var px = [UInt8](repeating: 255, count: sw * sh * 4)
        for y in 0..<sh { for x in 0..<sw {
            let g = UInt8(x)   // grey = source column
            let i = (y * sw + x) * 4
            px[i] = g; px[i + 1] = g; px[i + 2] = g
        } }
        source.replace(region: MTLRegionMake2D(0, 0, sw, sh), mipmapLevel: 0, withBytes: px, bytesPerRow: sw * 4)

        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
        d.fragmentFunction = lib.makeFunction(name: "present_spatial_fill_fragment")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        let state = try device.makeRenderPipelineState(descriptor: d)

        let r = SpatialFillLUT.expansion(sourceAspect: Double(sw) / Double(sh), screenAspect: Double(dw) / Double(dh))
        let lut = PanoramicWarp(expansion: r).lut
        var table = MetalVideoRenderer.SpatialFillWarpBuffer(lut: lut)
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
        for y in 0..<sh { for x in 0..<sw { reference.set(x, y, SIMD4(Double(x), Double(x), Double(x), 255)) } }
        let expected = SpatialFillReference.render(reference, width: dw, height: dh, baseline: .panoramic)
        let y = dh / 2
        for x in 0..<dw {
            let gpu = Int(bytes[(y * dw + x) * 4 + 1]), cpu = Int(expected.pixels[(y * dw + x) * 4 + 1])
            // The shader samples with clamp-to-zero, so only the outermost half texel may differ.
            if x == 0 || x == dw - 1 { continue }
            #expect(abs(gpu - cpu) <= 1, "column \(x): GPU \(gpu), reference \(cpu)")
        }
    }
}
