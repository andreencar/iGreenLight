import Foundation
import Metal
import QuartzCore
import Testing
@testable import iGreenLight

/// Spatial Fill's generated bars: the tile geometry, the GPU passes against the CPU reference, and the whole
/// path with the network (skipped when the app was built without the model).
@Suite(.serialized) struct SpatialFillGeneratedTests {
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

    func source(_ img: RGBAImage) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: img.width, height: img.height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        let t = try #require(device.makeTexture(descriptor: d))
        t.replace(region: MTLRegionMake2D(0, 0, img.width, img.height), mipmapLevel: 0, withBytes: img.pixels, bytesPerRow: img.width * 4)
        return t
    }

    @Test func oneTileCoversBothBarsAndTwoTilesOneEach() {
        let one = GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false)
        #expect(abs(one.bar - 0.15625) < 1e-9)
        #expect(abs(one.position(tile: 0, t: 0) + one.bar) < 1e-9)
        #expect(abs(one.position(tile: 0, t: 1) - (1 + one.bar)) < 1e-9)
        #expect(one.tile(at: -0.1) == 0 && one.tile(at: 1.1) == 0)

        let two = GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false, tiles: 2)
        // Square on screen: the tile is as wide as the picture is high.
        #expect(abs(two.span * two.alongHeights - 1) < 1e-9)
        #expect(abs(two.position(tile: 0, t: 0) + two.bar) < 1e-9)
        #expect(abs(two.position(tile: 1, t: 1) - (1 + two.bar)) < 1e-9)
        #expect(two.tile(at: -0.1) == 0 && two.tile(at: 1.1) == 1)

        // A 16:10 screen: thin bars above and below, and no more than seven parts picture to one part bar.
        let tall = GeneratedBarsLayout(expansion: 1.111, sourceAspect: 16.0 / 9, vertical: true, tiles: 2)
        #expect(abs(tall.context - 7 * tall.bar) < 1e-9)
    }

    @Test func theTilePassMatchesTheCPUTiles() throws {
        let img = SpatialFillGPUTests.picture()
        let src = try source(img)
        let r = GeneratedBarsRenderer.resolution
        for layout in [GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false),
                       GeneratedBarsLayout(expansion: 2, sourceAspect: 16.0 / 9, vertical: false, tiles: 2),
                       GeneratedBarsLayout(expansion: 1.15, sourceAspect: 16.0 / 9, vertical: true, tiles: 2)] {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: r, height: r * layout.tiles, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            let out = try #require(device.makeTexture(descriptor: d))
            let cmd = try #require(queue.makeCommandBuffer())
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = out
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
            var values = layout.shaderValues(resolution: r)
            enc.setRenderPipelineState(try pipeline("spatial_fill_tiles_fragment", .rgba8Unorm))
            enc.setFragmentTexture(src, index: 0)
            enc.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 0)
            var hud = GeneratedBarsHUDMask.none.shaderValues
            enc.setFragmentBytes(&hud, length: MemoryLayout<SIMD4<Float>>.stride * hud.count, index: 1)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.commit(); cmd.waitUntilCompleted()
            var gpu = [UInt8](repeating: 0, count: r * r * layout.tiles * 4)
            out.getBytes(&gpu, bytesPerRow: r * 4, from: MTLRegionMake2D(0, 0, r, r * layout.tiles), mipmapLevel: 0)
            let cpu = SpatialFillGeneratedReference.tiles(from: img, layout: layout, resolution: r)
            var worst = 0, masks = 0, holes = 0
            for i in stride(from: 0, to: gpu.count, by: 4) {
                if gpu[i + 3] != cpu[i + 3] { masks += 1; continue }
                if cpu[i + 3] == 0 { holes += 1 }
                for c in 0..<3 { worst = max(worst, abs(Int(gpu[i + c]) - Int(cpu[i + c]))) }
            }
            #expect(worst <= 2, "worst difference \(worst) of 255, \(layout)")
            // A pixel whose centre is exactly on the picture's edge may fall either way.
            #expect(masks <= r * layout.tiles, "\(masks) mask pixels differ, \(layout)")
            #expect(holes > 0)
        }
    }

    /// The whole path as the renderer uses it, on one picture: tiles, the network, the texture the present pass
    /// reads, and the bars as `present_generated_fragment` draws them against the CPU reference.
    @Test func theNetworkFillsTheBarsAndThePresentPassShowsThem() throws {
        guard GeneratedBarsModel.bundledURL(resolution: GeneratedBarsRenderer.resolution) != nil else {
            print("generated bars: no model in this build, test skipped")
            return
        }
        let img = SpatialFillGPUTests.picture()
        let src = try source(img)
        let bars = GeneratedBarsRenderer(device: device, commandQueue: queue, tilesPipeline: try pipeline("spatial_fill_tiles_fragment", .rgba8Unorm))
        let present = try pipeline("present_generated_fragment", .bgra8Unorm)
        let w = 1280, h = 540
        let layout = try #require(SpatialFillGeneratedReference.layout(sourceWidth: img.width, sourceHeight: img.height, width: w, height: h))

        /// One frame through the tile pass; returns once the network's result for it is the latest.
        func frame(_ layout: GeneratedBarsLayout, timeout: Double) throws -> MTLTexture {
            let before = bars.texture(for: layout)
            let cmd = try #require(queue.makeCommandBuffer())
            bars.encode(src, cmd, layout: layout)
            cmd.commit()
            let deadline = CACurrentMediaTime() + timeout
            while CACurrentMediaTime() < deadline {
                if let t = bars.texture(for: layout), t !== before { return t }
                usleep(200)
            }
            Issue.record("no bars after \(timeout) s: \(bars.status)")
            throw CancellationError()
        }
        var tiles = try frame(layout, timeout: 120)   // loads the model
        for _ in 0..<10 { tiles = try frame(layout, timeout: 5) }
        var times: [Double] = []
        for _ in 0..<60 {
            let start = CACurrentMediaTime()
            tiles = try frame(layout, timeout: 5)
            times.append((CACurrentMediaTime() - start) * 1000)
        }
        let sorted = times.sorted()
        print(String(format: "generated bars, one tile: frame to bars %.1f ms median, %.1f ms p90 (%@)", sorted[30], sorted[54], bars.status))
        // Printed, not judged: a test host behind other windows is throttled by the system (the same test has
        // measured 29 ms and 225 ms), so this says little about a stream in front. The network alone is timed by
        // the harness (`--only gen`), and the stream's stats overlay shows the time per frame as it runs.

        // The present pass.
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        let drawable = try #require(device.makeTexture(descriptor: d))
        let cw = Double(img.width) * Double(h) / Double(img.height)
        var params: [SIMD4<Float>] = [SIMD4(Float(Double(w) / cw), 1, Float(-(Double(w) - cw) / 2 / cw), 0), SIMD4(0, 0, 0, 0), SIMD4(1, 0.5, 0, 0), .zero, .zero]
        var values = layout.shaderValues(resolution: tiles.width)
        let cmd = try #require(queue.makeCommandBuffer())
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: rpd))
        enc.setRenderPipelineState(present)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentTexture(src, index: 1)
        enc.setFragmentTexture(tiles, index: 2)
        enc.setFragmentBytes(&params, length: MemoryLayout<SIMD4<Float>>.stride * params.count, index: 0)
        enc.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        var shown = [UInt8](repeating: 0, count: w * h * 4)
        drawable.getBytes(&shown, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        let r = tiles.width
        var filled = [UInt8](repeating: 0, count: r * r * 4)
        tiles.getBytes(&filled, bytesPerRow: r * 4, bytesPerImage: r * r * 4, from: MTLRegionMake2D(0, 0, r, r), mipmapLevel: 0, slice: 0)
        let reference = SpatialFillGeneratedReference.render(img, width: w, height: h, filled: filled, layout: layout, resolution: r)
        try reference.writePNG(to: FileManager.default.temporaryDirectory.appendingPathComponent("generated-bars-reference.png"))
        var gpuImage = RGBAImage(width: w, height: h)
        for i in 0..<(w * h) { gpuImage.pixels[i * 4] = shown[i * 4 + 2]; gpuImage.pixels[i * 4 + 1] = shown[i * 4 + 1]; gpuImage.pixels[i * 4 + 2] = shown[i * 4]; gpuImage.pixels[i * 4 + 3] = 255 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("generated-bars-gpu.png")
        try gpuImage.writePNG(to: url)
        print("generated bars: wrote \(url.path)")
        let bar = Int((Double(w) - cw) / 2)
        var sum = 0, count = 0, lit = 0
        for y in 0..<h { for x in 0..<(bar - 1) { for c in 0..<3 {
            let g = Int(gpuImage.pixels[(y * w + x) * 4 + c])
            sum += abs(g - Int(reference.pixels[(y * w + x) * 4 + c])); count += 1
            if g > 8 { lit += 1 }
        } } }
        // The bar is painted (not black), and as the CPU reference has it (its mips are a plain box, the GPU's its own).
        #expect(Double(lit) / Double(count) > 0.9)
        #expect(Double(sum) / Double(count) < 3, "mean difference \(Double(sum) / Double(count)) of 255")
    }
}
