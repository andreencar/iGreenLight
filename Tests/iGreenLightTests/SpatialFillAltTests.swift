import Foundation
import Metal
import Testing
@testable import iGreenLight

/// The alternative analysis: its GPU passes against the CPU versions in `SpatialFillAltAnalysis`.
@Suite(.serialized) struct SpatialFillAltTests {
    let device: MTLDevice, lib: MTLLibrary, queue: MTLCommandQueue

    init() throws {
        device = try #require(MTLCreateSystemDefaultDevice())
        lib = try device.makeDefaultLibrary(bundle: .main)
        queue = try #require(device.makeCommandQueue())
    }

    func texture(_ w: Int, _ h: Int, _ f: MTLPixelFormat, usage: MTLTextureUsage = [.renderTarget, .shaderRead]) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
        d.usage = usage
        d.storageMode = .shared
        return try #require(device.makeTexture(descriptor: d))
    }

    /// 768×432 grey picture: gradients, stripes and a disc.
    static func grey(_ x: Int, _ y: Int, shift: Int = 0) -> UInt8 {
        var v = 40 + (x + shift) * 150 / 768 + y * 50 / 432
        if ((x + shift) / 24 + y / 30) % 2 == 0 { v += 30 }
        let dx = x - 384, dy = y - 216
        if dx * dx + dy * dy < 90 * 90 { v = 230 }
        return UInt8(min(v, 255))
    }

    func downscaleOnGPU(rgb: Bool, shift: Int = 0) throws -> LumaImage {
        let w = 768, h = 432, aw = 256, ah = 144
        let src = try texture(w, h, rgb ? .rgba8Unorm : .r8Unorm, usage: .shaderRead)
        var bytes = [UInt8]()
        for y in 0..<h { for x in 0..<w { let g = Self.grey(x, y, shift: shift); bytes += rgb ? [g, g, g, 255] : [g] } }
        src.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * (rgb ? 4 : 1))
        let out = try texture(aw, ah, .r16Float)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
        d.fragmentFunction = lib.makeFunction(name: "spatial_fill_alt_downscale_fragment")
        d.colorAttachments[0].pixelFormat = .r16Float
        let state = try device.makeRenderPipelineState(descriptor: d)
        var params: [SIMD4<Float>] = [rgb ? SIMD4(1, 0, 1, 0) : SIMD4(0, 0, 1, 0), SIMD4(1 / Float(aw), 1 / Float(ah), 0, 0)]
        let cmd = try #require(queue.makeCommandBuffer())
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = out
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
        enc.setRenderPipelineState(state)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.stride * 2, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        var half = [Float16](repeating: 0, count: aw * ah)
        out.getBytes(&half, bytesPerRow: aw * 2, from: MTLRegionMake2D(0, 0, aw, ah), mipmapLevel: 0)
        return LumaImage(width: aw, height: ah, pixels: half.map { Float($0) })
    }

    static func picture(shift: Int = 0) -> RGBAImage {
        var img = RGBAImage(width: 768, height: 432)
        for y in 0..<432 { for x in 0..<768 { let g = Double(grey(x, y, shift: shift)); img.set(x, y, SIMD4(g, g, g, 255)) } }
        return img
    }

    @Test(arguments: [false, true]) func theDownscaleMatchesTheCPUVersion(rgb: Bool) throws {
        let gpu = try downscaleOnGPU(rgb: rgb)
        let cpu = SpatialFillAltAnalysis.downscale(Self.picture(), width: 256, height: 144, compress: rgb)
        var worst: Float = 0
        for i in 0..<gpu.pixels.count { worst = max(worst, abs(gpu.pixels[i] - cpu.pixels[i])) }
        // Bilinear weights on the GPU are 8-bit fixed point and the target is half float.
        #expect(worst < 0.01, "worst \(worst)")
    }

    @Test func theCellFeaturesMatchTheCPUVersionOverTwoFrames() throws {
        let frames = [try downscaleOnGPU(rgb: false), try downscaleOnGPU(rgb: false, shift: 9)]
        let (cols, rows) = SpatialFillAltAnalysis.grid(width: 256, height: 144)
        let kernel = try device.makeComputePipelineState(function: try #require(lib.makeFunction(name: "spatial_fill_cell_features")))
        let cells = try #require(device.makeBuffer(length: cols * rows * 16, options: .storageModeShared))
        let prev = try #require(device.makeBuffer(length: cols * rows * 4, options: .storageModeShared))
        prev.contents().initializeMemory(as: Float.self, repeating: -1, count: cols * rows)
        var cpuPrev: [Float] = []
        for (n, frame) in frames.enumerated() {
            let tex = try texture(256, 144, .r32Float, usage: .shaderRead)
            tex.replace(region: MTLRegionMake2D(0, 0, 256, 144), mipmapLevel: 0, withBytes: frame.pixels, bytesPerRow: 256 * 4)
            let cmd = try #require(queue.makeCommandBuffer())
            let enc = try #require(cmd.makeComputeCommandEncoder())
            enc.setComputePipelineState(kernel)
            enc.setTexture(tex, index: 0)
            enc.setBuffer(cells, offset: 0, index: 0)
            enc.setBuffer(prev, offset: 0, index: 1)
            enc.dispatchThreadgroups(MTLSize(width: cols, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            enc.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            let cpu = SpatialFillAltAnalysis.cellFeatures(frame, previousMeans: &cpuPrev)
            let gpu = cells.contents().bindMemory(to: SIMD4<Float>.self, capacity: cols * rows)
            for c in 0..<(cols * rows) {
                #expect(abs(gpu[c].x - cpu[c].x) < 1e-4 && abs(gpu[c].y - cpu[c].y) < 1e-4 && abs(gpu[c].z - cpu[c].z) < 1e-4,
                        "frame \(n) cell \(c): GPU \(gpu[c]) CPU \(cpu[c])")
            }
            if n == 1 { #expect(cpu.contains { $0.y > 0.01 }, "the shift changes some cells' means") }
        }
    }

    @Test func theHUDIsFoundFromCellFeatures() {
        // A moving world (diagonal stripes) with a fixed panel of marks at the top left, on the analysis grid.
        let d = SpatialFillHUD()
        var prev: [Float] = []
        for i in 0..<150 {
            var l = LumaImage(width: 256, height: 144)
            for y in 0..<144 { for x in 0..<256 {
                l[x, y] = ((x + i * 2 + y / 3) / 6) % 2 == 0 ? 0.65 : 0.35
                if x >= 8, x < 48, y >= 8, y < 40 { l[x, y] = (x % 4 < 2 && y % 6 < 3) ? 0.95 : 0.05 }
            } }
            let cells = SpatialFillAltAnalysis.cellFeatures(l, previousMeans: &prev)
            d.update(cells: cells, cols: 32, rows: 18, dt: 1.0 / 60)
        }
        #expect(d.boxes.count == 1)
        if let b = d.boxes.first { #expect(b.x0 <= 8.0 / 256 && b.x1 >= 48.0 / 256 && b.y1 < 0.4) }
    }
}
