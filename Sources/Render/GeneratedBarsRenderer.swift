import CoreML
import Foundation
import Metal
import QuartzCore

/// The GPU and Core ML side of Spatial Fill's generated bars (`SpatialFillGenerated.swift`), one per renderer.
///
/// Per decoded frame the render pass draws the tiles the network takes (`spatial_fill_tiles_fragment`) and copies
/// them to memory. When the GPU is done, the network runs on a queue of its own, its picture goes into a small
/// texture array with mips, and the present pass uses the latest one there is: the picture is never held up, and
/// the bars are a frame or two behind it. A frame that arrives while the network is still busy is skipped.
final class GeneratedBarsRenderer {
    /// The tiles' size: the 256 px model, about 10 ms a run on an M1 Max GPU. The 512 px one takes 18 ms.
    static let resolution = 256

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let tilesPipeline: MTLRenderPipelineState
    private let queue = DispatchQueue(label: "app.igreenlight.generatedbars", qos: .userInitiated)

    // Guarded by `lock`.
    private let lock = NSLock()
    private var busy = false
    private var latest: (texture: MTLTexture, layout: GeneratedBarsLayout)?
    private var statusText = "starting"

    // Render queue (with the renderer's `renderLock` held).
    private var tileTarget: MTLTexture?
    private var tileBuffer: MTLBuffer?

    // Only touched on `queue`.
    private var model: GeneratedBarsModel?
    private var modelFailed = false
    private var outputs: [MTLTexture] = []
    private var nextOutput = 0
    private var runMs = 0.0
    private var lastDone: CFTimeInterval = 0
    private var rate = 0.0
    /// Keeps the bars steady on a still shot (`SpatialFillGeneratedSmoothing.swift`).
    private let smoother = GeneratedBarsSmoother()
    private var kept = 0.0

    init(device: MTLDevice, commandQueue: MTLCommandQueue, tilesPipeline: MTLRenderPipelineState) {
        self.device = device
        self.commandQueue = commandQueue
        self.tilesPipeline = tilesPipeline
    }

    /// For the stats overlay: the network's time per frame and how often the bars are renewed.
    var status: String { lock.lock(); defer { lock.unlock() }; return statusText }

    /// The newest filled tiles for this layout, nil until the first are ready.
    func texture(for layout: GeneratedBarsLayout) -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        return latest?.layout == layout ? latest?.texture : nil
    }

    /// Draws the tiles of `rgb` for `layout` in `cmd` and has the network fill them once the GPU is done.
    /// `hud`: the HUD boxes to leave to the network as well, so the bars continue the scene and not the HUD.
    func encode(_ rgb: MTLTexture, _ cmd: MTLCommandBuffer, layout: GeneratedBarsLayout, hud: GeneratedBarsHUDMask = .none) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()
        func giveUp() { lock.lock(); busy = false; lock.unlock() }
        let r = Self.resolution, n = layout.tiles
        if tileTarget?.height != r * n {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: r, height: r * n, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            tileTarget = device.makeTexture(descriptor: d)
            tileBuffer = device.makeBuffer(length: r * r * n * 4, options: .storageModeShared)
        }
        guard let target = tileTarget, let buffer = tileBuffer else { giveUp(); return }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { giveUp(); return }
        var values = layout.shaderValues(resolution: r)
        enc.setRenderPipelineState(tilesPipeline)
        enc.setFragmentTexture(rgb, index: 0)
        enc.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 0)
        var hudValues = hud.shaderValues
        enc.setFragmentBytes(&hudValues, length: MemoryLayout<SIMD4<Float>>.stride * hudValues.count, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        guard let blit = cmd.makeBlitCommandEncoder() else { giveUp(); return }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: r, height: r * n, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: r * 4, destinationBytesPerImage: r * r * n * 4)
        blit.endEncoding()
        cmd.addCompletedHandler { [weak self] _ in
            // `buffer` is this frame's until `busy` is cleared: no copy needed.
            self?.queue.async { self?.fill(buffer, layout: layout) }
        }
    }

    /// Network queue.
    private func fill(_ buffer: MTLBuffer, layout: GeneratedBarsLayout) {
        func finish(_ text: String? = nil) {
            lock.lock()
            if let text { statusText = text }
            busy = false
            lock.unlock()
        }
        if model == nil, !modelFailed {
            do {
                guard let url = GeneratedBarsModel.bundledURL(resolution: Self.resolution) else {
                    modelFailed = true
                    log("SpatialFill", "generated bars: no MI-GAN model in this build (scripts/spatial-fill/migan/setup.sh)")
                    return finish("no model in this build")
                }
                let start = CACurrentMediaTime()
                // The GPU: 10 ms a run against 16 on the Neural Engine, and "all" picks a slower mix of the two.
                model = try GeneratedBarsModel(contentsOf: url, computeUnits: .cpuAndGPU)
                log("SpatialFill", String(format: "generated bars: MI-GAN %d loaded in %.1f s", Self.resolution, CACurrentMediaTime() - start))
            } catch {
                modelFailed = true
                log("SpatialFill", "generated bars: the model didn't load: \(error.localizedDescription)")
                return finish("model didn't load")
            }
        }
        guard let model else { return finish() }
        let r = model.resolution, n = layout.tiles
        let bytes = buffer.contents().bindMemory(to: UInt8.self, capacity: r * r * n * 4)
        // Before the network overwrites its input: how much the picture beside the bars has changed.
        smoother.prepare(input: bytes, layout: layout, resolution: r)
        let start = CACurrentMediaTime()
        do { try model.fill(bytes, count: n) } catch {
            smoother.reset()
            log("SpatialFill", "generated bars: \(error.localizedDescription)")
            return finish("the network failed")
        }
        let ms = (CACurrentMediaTime() - start) * 1000
        runMs = runMs == 0 ? ms : runMs * 0.95 + ms * 0.05
        // What was shown before stays where the picture beside it hasn't changed; elsewhere `bytes` are untouched.
        smoother.apply(to: bytes)
        kept = kept * 0.95 + Double(smoother.lastKeep) * 0.05

        // Three textures in turn: the one being written is never one a pass still in flight reads.
        if outputs.isEmpty {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = .rgba8Unorm
            d.width = r; d.height = r; d.arrayLength = 2
            d.mipmapLevelCount = Int(log2(Double(r))) + 1
            d.usage = [.shaderRead, .renderTarget]   // a render target so that its mips can be generated
            d.storageMode = .shared
            outputs = (0..<3).compactMap { _ in device.makeTexture(descriptor: d) }
        }
        guard outputs.count == 3, let cmd = commandQueue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return finish() }
        let out = outputs[nextOutput]
        nextOutput = (nextOutput + 1) % outputs.count
        for k in 0..<n {
            out.replace(region: MTLRegionMake2D(0, 0, r, r), mipmapLevel: 0, slice: k, withBytes: bytes + k * r * r * 4,
                        bytesPerRow: r * 4, bytesPerImage: r * r * 4)
        }
        blit.generateMipmaps(for: out)
        blit.endEncoding()
        let now = CACurrentMediaTime()
        if lastDone > 0 { let hz = 1 / max(now - lastDone, 1e-4); rate = rate == 0 ? hz : rate * 0.95 + hz * 0.05 }
        lastDone = now
        let text = String(format: "MI-GAN %d, %d %@, %.1f ms, bars at %.0f Hz, %.0f %% held", r, n, n == 1 ? "run" : "runs", runMs, rate, kept * 100)
        cmd.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.latest = (out, layout)
            self.statusText = text
            self.busy = false
            self.lock.unlock()
        }
        cmd.commit()
    }
}
