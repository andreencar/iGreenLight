import CoreML
import Foundation
import Metal
import QuartzCore

/// The GPU and Core ML side of Spatial Fill's generated bars (`SpatialFillGenerated.swift`), one per renderer.
///
/// Per decoded frame the render pass draws the tiles the network takes (`spatial_fill_tiles_fragment`) and copies
/// them to memory. When the GPU is done, the network runs on a queue of its own, its picture goes into a small
/// texture array with mips, and the present pass uses the latest one there is: the picture is never held up, and
/// the bars are a frame or two behind it.
///
/// The three steps overlap: while the network runs on one frame's tiles, the GPU draws the next frame's, and those
/// wait for the network (the newest replaces any still waiting). So the bars are renewed as often as the network
/// alone allows, every frame at 60 fps while a run takes under 16.7 ms, and not once per whole round trip.
final class GeneratedBarsRenderer {
    /// The tiles' size by default: the 256 px model, about 10 ms a run on an M1 Max GPU. The 512 px one takes 18 ms.
    static let resolution = 256
    static let fineResolution = 512

    /// One frame's tiles on their way to the network.
    private struct Job { let buffer: MTLBuffer, layout: GeneratedBarsLayout, resolution: Int }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let tilesPipeline: MTLRenderPipelineState
    private let queue = DispatchQueue(label: "app.igreenlight.generatedbars", qos: .userInitiated)

    // Guarded by `lock`.
    private let lock = NSLock()
    /// Tile buffers not in use, and how many are (being drawn, waiting or with the network): three at most.
    private var pool: [MTLBuffer] = []
    private var outstanding = 0
    private var running = false
    private var waiting: Job?
    private var latest: (texture: MTLTexture, layout: GeneratedBarsLayout)?
    private var statusText = "starting"

    // Render queue (with the renderer's `renderLock` held).
    private var tileTarget: MTLTexture?

    // Only touched on `queue`.
    private var models: [Int: GeneratedBarsModel] = [:]
    private var modelsFailed: Set<Int> = []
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
    func texture(for layout: GeneratedBarsLayout, resolution: Int = GeneratedBarsRenderer.resolution) -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        return latest?.layout == layout && latest?.texture.width == resolution ? latest?.texture : nil
    }

    private func recycle(_ buffer: MTLBuffer) {
        lock.lock(); pool.append(buffer); outstanding -= 1; lock.unlock()
    }

    /// Draws the tiles of `rgb` for `layout` in `cmd` and has the network fill them once the GPU is done.
    /// `hud`: the HUD boxes to leave to the network as well, so the bars continue the scene and not the HUD.
    func encode(_ rgb: MTLTexture, _ cmd: MTLCommandBuffer, layout: GeneratedBarsLayout, hud: GeneratedBarsHUDMask = .none,
                resolution r: Int = GeneratedBarsRenderer.resolution) {
        let n = layout.tiles, length = r * r * n * 4
        lock.lock()
        pool.removeAll { $0.length != length }
        guard outstanding < 3 else { lock.unlock(); return }
        outstanding += 1
        let pooled = pool.popLast()
        lock.unlock()
        guard let buffer = pooled ?? device.makeBuffer(length: length, options: .storageModeShared) else {
            lock.lock(); outstanding -= 1; lock.unlock()
            return
        }
        if tileTarget?.height != r * n || tileTarget?.width != r {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: r, height: r * n, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            tileTarget = device.makeTexture(descriptor: d)
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = tileTarget
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let target = tileTarget, let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { recycle(buffer); return }
        var values = layout.shaderValues(resolution: r)
        enc.setRenderPipelineState(tilesPipeline)
        enc.setFragmentTexture(rgb, index: 0)
        enc.setFragmentBytes(&values, length: MemoryLayout<SIMD4<Float>>.stride * values.count, index: 0)
        var hudValues = hud.shaderValues
        enc.setFragmentBytes(&hudValues, length: MemoryLayout<SIMD4<Float>>.stride * hudValues.count, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        guard let blit = cmd.makeBlitCommandEncoder() else { recycle(buffer); return }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: r, height: r * n, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: r * 4, destinationBytesPerImage: length)
        blit.endEncoding()
        let job = Job(buffer: buffer, layout: layout, resolution: r)
        cmd.addCompletedHandler { [weak self] _ in self?.submit(job) }
    }

    /// The GPU has drawn `job`'s tiles: to the network now, or to wait for it in place of any older ones waiting.
    private func submit(_ job: Job) {
        lock.lock()
        if running {
            if let old = waiting { pool.append(old.buffer); outstanding -= 1 }
            waiting = job
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        queue.async { self.run(job) }
    }

    /// Network queue.
    private func run(_ job: Job) {
        fill(job)
        lock.lock()
        pool.append(job.buffer); outstanding -= 1
        let next = waiting
        waiting = nil
        if next == nil { running = false }
        lock.unlock()
        if let next { queue.async { self.run(next) } }
    }

    /// Network queue.
    private func fill(_ job: Job) {
        let buffer = job.buffer, layout = job.layout, resolution = job.resolution
        func finish(_ text: String? = nil) {
            guard let text else { return }
            lock.lock(); statusText = text; lock.unlock()
        }
        if models[resolution] == nil, !modelsFailed.contains(resolution) {
            do {
                guard let url = GeneratedBarsModel.bundledURL(resolution: resolution) else {
                    modelsFailed.insert(resolution)
                    log("SpatialFill", "generated bars: no MI-GAN \(resolution) model in this build (scripts/spatial-fill/migan/setup.sh)")
                    return finish("no MI-GAN \(resolution) model in this build")
                }
                let start = CACurrentMediaTime()
                // The GPU: 10 ms a run against 16 on the Neural Engine, and "all" picks a slower mix of the two.
                models[resolution] = try GeneratedBarsModel(contentsOf: url, computeUnits: .cpuAndGPU)
                log("SpatialFill", String(format: "generated bars: MI-GAN %d loaded in %.1f s", resolution, CACurrentMediaTime() - start))
            } catch {
                modelsFailed.insert(resolution)
                log("SpatialFill", "generated bars: the model didn't load: \(error.localizedDescription)")
                return finish("model didn't load")
            }
        }
        guard let model = models[resolution] else { return finish() }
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

        // Four textures in turn: the one being written is never one a pass still in flight reads.
        if outputs.first?.width != r {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = .rgba8Unorm
            d.width = r; d.height = r; d.arrayLength = 2
            d.mipmapLevelCount = Int(log2(Double(r))) + 1
            d.usage = [.shaderRead, .renderTarget]   // a render target so that its mips can be generated
            d.storageMode = .shared
            outputs = (0..<4).compactMap { _ in device.makeTexture(descriptor: d) }
        }
        guard outputs.count == 4, let cmd = commandQueue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else { return finish() }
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
            self.lock.unlock()
        }
        cmd.commit()
    }
}
