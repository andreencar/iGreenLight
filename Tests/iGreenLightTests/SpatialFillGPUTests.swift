import Foundation
import Metal
import Testing
@testable import iGreenLight

/// Smart Spatial Fill on the GPU: the analysis pass, and the cost of the passes at 32:9.
@Suite(.serialized) struct SpatialFillGPUTests {
    let device: MTLDevice, lib: MTLLibrary, queue: MTLCommandQueue

    init() throws {
        device = try #require(MTLCreateSystemDefaultDevice())
        lib = try device.makeDefaultLibrary(bundle: .main)
        queue = try #require(device.makeCommandQueue())
    }

    func pipeline(_ fragment: String, _ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
        d.fragmentFunction = lib.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = format
        return try device.makeRenderPipelineState(descriptor: d)
    }

    func texture(_ w: Int, _ h: Int, _ format: MTLPixelFormat, shared: Bool = true) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = shared ? .shared : .private
        return try #require(device.makeTexture(descriptor: d))
    }

    /// A 1920×1080 picture with soft shapes: gradients, discs and bars.
    static func picture() -> RGBAImage {
        var img = RGBAImage(width: 1920, height: 1080)
        for y in 0..<1080 { for x in 0..<1920 {
            let u = Double(x) / 1920, v = Double(y) / 1080
            var c = SIMD4<Double>(60 + 150 * u, 80 + 120 * v, 200 - 150 * u * v, 255)
            let dx = u - 0.5, dy = v - 0.5
            if dx * dx * 3 + dy * dy < 0.04 { c = SIMD4(230, 170, 120, 255) }
            if (x / 120) % 2 == 0 && y > 900 { c = SIMD4(20, 20, 20, 255) }
            img.set(x, y, c)
        } }
        return img
    }

    @Test func theAnalysisPassMatchesTheCPULuma() throws {
        let img = Self.picture()
        let src = try texture(1920, 1080, .rgba8Unorm)
        src.replace(region: MTLRegionMake2D(0, 0, 1920, 1080), mipmapLevel: 0, withBytes: img.pixels, bytesPerRow: 1920 * 4)
        let (aw, ah) = LumaImage.analysisSize(sourceWidth: 1920, sourceHeight: 1080)
        let out = try texture(aw, ah, .r8Unorm)
        let cmd = try #require(queue.makeCommandBuffer())
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = out
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
        enc.setRenderPipelineState(try pipeline("spatial_fill_analysis_fragment", .r8Unorm))
        enc.setFragmentTexture(src, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: aw * ah)
        out.getBytes(&bytes, bytesPerRow: aw, from: MTLRegionMake2D(0, 0, aw, ah), mipmapLevel: 0)
        let cpu = img.luma(width: aw, height: ah)
        var sum: Float = 0, worst: Float = 0
        for i in 0..<(aw * ah) {
            let d = abs(Float(bytes[i]) / 255 - cpu.pixels[i])
            sum += d; worst = max(worst, d)
        }
        // A 4 × 4 grid of bilinear taps against an exact box: equal on smooth areas, close at sharp edges.
        #expect(sum / Float(aw * ah) < 0.005, "mean \(sum / Float(aw * ah))")
        #expect(worst < 0.12, "worst \(worst)")
    }

    /// The passes Smart Spatial Fill adds or changes at 32:9 (5120×1440 from a 2560×1440 upscaled picture,
    /// sharpening and debanding on, HUD table in use) plus the analysis pass from the 1920×1080 frame.
    @Test func thePassesFitInTwoMillisecondsAt32by9() throws {
        let src = try texture(1920, 1080, .rgb10a2Unorm, shared: false)
        let up = try texture(2560, 1440, .rgb10a2Unorm, shared: false)
        let drawable = try texture(5120, 1440, .bgra8Unorm, shared: false)
        let analysis = try texture(256, 144, .r8Unorm, shared: false)
        let present = try pipeline("present_spatial_fill_fragment", .bgra8Unorm)
        let analyse = try pipeline("spatial_fill_analysis_fragment", .r8Unorm)
        let r = 2.0
        let mapping = SpatialFillMapping(
            lut: SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams()),
            hudLUT: SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams(), leftRigid: 0.2, rightRigid: 0.2),
            rows: [Float](repeating: 1, count: 64))
        var table = MetalVideoRenderer.SpatialFillWarpBuffer(mapping: mapping)
        var params: [SIMD4<Float>] = [SIMD4(1, 1, 0, 0), SIMD4(16 / 2560, 16 / 1440, 1.5 / 255, 1 / 255), SIMD4(1, 0.5, 7, 0), .zero, SIMD4(0.06, 0, 0, 0)]
        var times: [Double] = []
        for _ in 0..<12 {
            let cmd = try #require(queue.makeCommandBuffer())
            for (target, state, input) in [(analysis, analyse, src), (drawable, present, up)] {
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = target
                rpd.colorAttachments[0].loadAction = .dontCare
                rpd.colorAttachments[0].storeAction = .store
                let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
                enc.setRenderPipelineState(state)
                enc.setFragmentTexture(input, index: 0)
                enc.setFragmentTexture(input, index: 1)
                if state === present {
                    enc.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.stride * params.count, index: 0)
                    enc.setFragmentBytes(&table.bytes, length: table.bytes.count, index: 1)
                }
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
            cmd.commit(); cmd.waitUntilCompleted()
            #expect(cmd.error == nil)
            times.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
        }
        let median = times.dropFirst(2).sorted()[5]
        print("Spatial Fill GPU passes at 32:9: median \(String(format: "%.3f", median)) ms (\(times.map { String(format: "%.2f", $0) }.joined(separator: " ")))")
        // The budget is for real hardware: the virtual GPU of a CI runner ("Apple Paravirtual device") is several times slower.
        if !device.name.contains("Paravirtual") { #expect(median < 2, "median \(median) ms") }
    }
}
