import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import Metal
import QuartzCore
import WebRTC

/// Frame generation: sits between the decoder and the renderer and, while the game runs below 60 fps,
/// puts a generated picture between every two real ones.
///
/// What it does with the decoder's frames (`FrameCadence` and `FrameSignature` decide which case it is):
/// - a 60 fps game, a still menu, a game that stutters: every frame is passed on at once, untouched;
/// - a game below 60 fps (30, typically): when a new picture B arrives, the picture halfway between the last one and B is
///   generated and passed on, and B itself follows half a frame interval later. The repeats a 30 fps game
///   has in a 60 fps stream are left out, their slot being the generated frame's.
///
/// When the two are passed on is set by the frames' RTP timestamps (`FrameClock`), not by when B arrived:
/// frames arrive unevenly, and the rhythm on screen should not. An odd step now and then (a frame the stream
/// lost, a picture the game held a frame too long) keeps the rhythm too: the generated picture is the one
/// that belongs half an interval before B, wherever that lies between the two (three quarters of the way
/// from the last picture, with one missing).
///
/// What was tried to get rid of the half interval's wait, by predicting the picture after B instead of
/// interpolating up to it: the interpolator answers a phase beyond 1 with B itself, and VideoToolbox's
/// optical flow, to warp B by, takes 15 to 35 ms a frame on an M1 Max where the interpolation takes 5.
///
/// So a real frame reaches the screen later than without it by half a frame interval (16.7 ms), the time
/// the generated one takes and what the clock holds back for late frames, and that is the price: the game
/// looks like 60 fps and responds a little later than at 30.
///
/// The generated picture comes from VideoToolbox's low-latency frame interpolation (macOS 26, iOS 26), which
/// takes at most 1280×720 at a time; `FrameGenPlan` says how a larger picture is fitted to that. The tiles are
/// cut and put back together on the GPU, in the command buffer the interpolation runs in.
final class FrameGenerator: @unchecked Sendable {
    /// A frame for the renderer: one of the decoder's, or a generated one.
    struct Output {
        let frame: RTCVideoFrame
        let rtp: UInt32
        /// When the decoder delivered the frame this one is (or was made for).
        let arrivedAt: CFTimeInterval
        let generated: Bool
        /// When it is passed on (host time), for a frame that has a place in the rhythm; nil for one that is
        /// simply passed on. The renderer shows it a fixed time after this, see `MetalVideoRenderer.submit`.
        var presentAt: CFTimeInterval?
    }


    private let emit: (Output) -> Void
    /// Frames are looked at and generated here, in the order they arrived.
    private let queue = DispatchQueue(label: "app.igreenlight.framegen", qos: .userInteractive)
    /// Scheduled frames are passed on from here, so that they are on time while the next one is being generated.
    private let timerQueue = DispatchQueue(label: "app.igreenlight.framegen.timer", qos: .userInteractive)
    private let engineBox: AnyObject?
    private let engineNote: String

    // Guarded by `lock`.
    private let lock = NSLock()
    private var currentMode: FrameGeneration = .off
    private var currentStatus = "off"
    private var backlog = 0
    /// Frames with a time to be passed on at, in order.
    private var scheduled: [(id: Int, output: Output)] = []
    private var nextID = 0
    /// Held around taking scheduled frames and passing a frame on, so that the two queues can't swap two frames.
    private let emitLock = NSLock()

    // Only touched on `queue`.
    private var cadence = FrameCadence()
    private var rhythm = RepeatRhythm()
    private var seen = (frames: 0, repeats: 0, sinceLog: 0)
    private var clock = FrameClock()
    /// Seconds allowed for generating a frame: what nine in ten lately took. The slowest one in ten is then
    /// late by itself, instead of every frame waiting for it.
    private var budget = 0.0
    private var recentMs: [Double] = []
    private var averageDelay = 0.0
    private var lastSignature: FrameSignature?
    private var previous: CVPixelBuffer?
    private var previousRTP: UInt32 = 0
    private var generating = false
    private var averageMs = 0.0
    private var generatedCount = 0
    private var tooSlow = false

    /// `emit` is called for every frame to show, in order, on one of the generator's queues.
    init(device: MTLDevice, emit: @escaping (Output) -> Void) {
        self.emit = emit
        #if targetEnvironment(simulator)
        engineBox = nil
        engineNote = "not available in the Simulator"
        #else
        if #available(macOS 26.0, iOS 26.0, *) {
            if VTLowLatencyFrameInterpolationConfiguration.isSupported, let engine = FrameInterpolationEngine(device: device) {
                engineBox = engine
                engineNote = ""
            } else {
                engineBox = nil
                engineNote = "not supported on this device"
            }
        } else {
            engineBox = nil
            #if os(macOS)
            engineNote = "needs macOS 26"
            #else
            engineNote = "needs iOS 26"
            #endif
        }
        #endif
    }

    /// Any thread. Off: the renderer takes the decoder's frames itself and `push` is not called.
    var mode: FrameGeneration {
        get { lock.lock(); defer { lock.unlock() }; return currentMode }
        set {
            emitLock.lock()
            lock.lock()
            let changed = newValue != currentMode
            currentMode = newValue
            if changed {
                // A real frame still waiting would come after frames the renderer has taken itself by then.
                scheduled.removeAll()
                currentStatus = newValue == .off ? "off" : "starting"
            }
            lock.unlock()
            emitLock.unlock()
            if changed { queue.async { [weak self] in self?.forget() } }
        }
    }

    /// For the stats overlay: what it is doing and what a generated frame costs.
    var status: String { lock.lock(); defer { lock.unlock() }; return currentStatus }

    /// A frame from the decoder (decoder thread). It comes back through `emit`, at once or a little later.
    func push(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval) {
        lock.lock()
        backlog += 1
        let behind = backlog > 3
        lock.unlock()
        queue.async { [weak self] in self?.handle(frame, rtp: rtp, at: time, behind: behind) }
    }

    private func setStatus(_ text: String) { lock.lock(); currentStatus = text; lock.unlock() }

    private func forget() {
        cadence.reset()
        rhythm = RepeatRhythm()
        clock = FrameClock()
        budget = 0; averageDelay = 0; recentMs = []
        lastSignature = nil
        previous = nil
        generating = false
        averageMs = 0; generatedCount = 0; tooSlow = false
        if #available(macOS 26.0, iOS 26.0, *) { (engineBox as? FrameInterpolationEngine)?.reset() }
    }

    /// Passes `output` on now, after every frame still waiting for its time.
    private func pass(_ output: Output) {
        emitLock.lock()
        lock.lock()
        let waiting = scheduled
        scheduled.removeAll()
        lock.unlock()
        for item in waiting { emit(item.output) }
        emit(output)
        emitLock.unlock()
    }

    /// Passes `output` on at `due` (or now, if that is past), after the frames scheduled before it.
    private func pass(_ output: Output, at due: CFTimeInterval) {
        lock.lock()
        nextID += 1
        let id = nextID
        var output = output
        output.presentAt = due
        scheduled.append((id, output))
        lock.unlock()
        let delay = due - CACurrentMediaTime()
        guard delay > 0.0005 else { release(through: id); return }
        // A timer of its own, strict: asyncAfter may be late by a tenth of the delay.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        timer.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            self?.release(through: id)
            timer.cancel()
        }
        timer.resume()
    }

    private func release(through id: Int) {
        emitLock.lock()
        lock.lock()
        let count = scheduled.firstIndex { $0.id == id }.map { $0 + 1 } ?? 0
        let due = Array(scheduled.prefix(count))
        scheduled.removeFirst(count)
        lock.unlock()
        for item in due { emit(item.output) }
        emitLock.unlock()
    }

    private func handle(_ frame: RTCVideoFrame, rtp: UInt32, at time: CFTimeInterval, behind: Bool) {
        let start = CACurrentMediaTime()
        lock.lock()
        backlog -= 1
        let mode = currentMode
        lock.unlock()
        // Switched off while this frame waited: the renderer has taken newer ones itself by now.
        guard mode != .off else { return }
        let real = Output(frame: frame, rtp: rtp, arrivedAt: time, generated: false)
        func stop(_ why: String) {
            if generating { generating = false; log("FrameGen", "stopped: \(why)") }
            setStatus(why)
        }
        guard !behind else {
            // Frames are arriving faster than they are dealt with: let them through and start over.
            forget()
            stop("fell behind, starting over")
            pass(real)
            return
        }
        guard let buffer = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer, let signature = FrameSignature(buffer) else {
            forget()
            stop("needs an 8-bit stream decoded in hardware")
            pass(real)
            return
        }
        let difference = lastSignature.map { signature.difference(from: $0) }
        lastSignature = signature
        let isRepeat = difference.map { rhythm.isRepeat(rtp: rtp, difference: $0) } ?? false
        // What it makes of the stream, every few seconds: for when it doesn't do what one expects.
        seen.frames += 1; seen.sinceLog += 1
        if isRepeat { seen.repeats += 1 }
        if seen.sinceLog >= 300 {
            log("FrameGen", String(format: "last 300 frames: %d repeats; change on even/odd frames %.2f/%.2f; last step %d ticks; %@",
                               seen.repeats, rhythm.change[0], rhythm.change[1], cadence.ticks, cadence.isSteady ? "generating" : "not generating"))
            seen = (seen.frames, 0, 0)
        }
        if isRepeat {
            // The picture that is on screen, or on its way there: its slot is the generated frame's. Touched
            // up, it is the better copy to generate the next one from.
            if previous != nil { previous = buffer }
            if !cadence.isSteady { pass(real) }
            return
        }
        let steady = cadence.newPicture(rtp: rtp)
        let last = previous, lastRTP = previousRTP
        previous = buffer; previousRTP = rtp
        guard steady else {
            clock = FrameClock()
            if generating { log("FrameGen", "stopped on a step of \(cadence.ticks) ticks (1500 is 60 fps)") }
            stop("waiting for a game below 60 fps")
            pass(real)
            return
        }
        guard engineNote.isEmpty else {
            stop(engineNote)
            pass(real)
            return
        }
        guard !tooSlow else { pass(real); return }
        let half = Double(FrameCadence.slot) / 90_000
        // When the real frame is due: half an interval after the generated one, which is due once it can be
        // ready, counting from when this frame would have arrived had nothing held it up.
        let due = clock.arrived(rtp: rtp, at: time) + clock.margin + budget + half
        guard #available(macOS 26.0, iOS 26.0, *), let engine = engineBox as? FrameInterpolationEngine else { pass(real); return }
        guard let last, CVPixelBufferGetWidth(last) == CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(last) == CVPixelBufferGetHeight(buffer),
              CVPixelBufferGetPixelFormatType(last) == CVPixelBufferGetPixelFormatType(buffer) else {
            pass(real)
            return
        }
        if let difference, difference.isCut {
            // A new scene: nothing lies between the two pictures. The real one keeps its place in the rhythm.
            pass(real, at: due)
            return
        }
        // The picture half an interval before this one: halfway from the last one, or further after a longer
        // step. After a short step the last picture is as near as that already, and nothing goes between.
        let back = half * 90_000, step = Double(cadence.ticks)
        guard step >= back * 1.7 else { pass(real, at: due); return }
        let midRTP = rtp &- UInt32(back)
        switch engine.generate(previous: last, current: buffer, previousRTP: lastRTP, currentRTP: rtp, mode: mode, phase: Float(1 - back / step)) {
        case .unavailable(let why):
            stop(why)
            pass(real)
        case .frame(let picture, let plan):
            let made = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: frame.rotation, timeStampNs: frame.timeStampNs)
            made.timeStamp = Int32(bitPattern: midRTP)
            pass(Output(frame: made, rtp: midRTP, arrivedAt: time, generated: true), at: due - half)
            pass(real, at: due)
            let ms = (CACurrentMediaTime() - start) * 1000
            recentMs.append(ms)
            if recentMs.count > 40 { recentMs.removeFirst() }
            budget = recentMs.sorted()[min(recentMs.count - 1, recentMs.count * 9 / 10)] / 1000 + 0.001
            let delay = max(due, CACurrentMediaTime()) - time
            averageDelay = generatedCount == 0 ? delay : averageDelay * 0.9 + delay * 0.1
            averageMs = generatedCount == 0 ? ms : averageMs * 0.9 + ms * 0.1
            generatedCount += 1
            if !generating { generating = true; log("FrameGen", "generating up to 60 fps, \(plan.summary), first frame \(String(format: "%.1f", ms)) ms") }
            if generatedCount % 120 == 0 { log("FrameGen", "\(plan.summary): \(String(format: "%.1f", averageMs)) ms a generated frame") }
            // A generated frame has to be done before the next real one arrives, or they pile up.
            if generatedCount >= 20, averageMs > 30 {
                tooSlow = true
                stop(String(format: "too slow on this device (%.0f ms a frame, %@): not generating", averageMs, plan.summary))
            } else {
                setStatus(String(format: "up to 60 fps, %@, %.1f ms a frame, real frames %.0f ms later", plan.summary, averageMs, averageDelay * 1000))
            }
        }
    }
}

#if !targetEnvironment(simulator)
/// The GPU side of `FrameGenerator`: cuts two frames into the plan's tiles, has VideoToolbox interpolate each
/// tile and puts the result together at the frames' own size and format. Used from one queue at a time.
@available(macOS 26.0, iOS 26.0, *)
final class FrameInterpolationEngine: @unchecked Sendable {
    enum Result {
        case frame(CVPixelBuffer, FrameGenPlan)
        case unavailable(String)
    }

    struct Key: Hashable { let plan: FrameGenPlan; let format: OSType }

    private final class Session {
        let key: Key
        var processors: [VTFrameProcessor] = []
        var sourcePool: CVPixelBufferPool?, destinationPool: CVPixelBufferPool?, outputPool: CVPixelBufferPool?
        init(key: Key) { self.key = key }
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?
    private let copyLuma: MTLRenderPipelineState, copyChroma: MTLRenderPipelineState
    private let composeLuma: MTLRenderPipelineState, composeChroma: MTLRenderPipelineState

    private let lock = NSLock()
    private var session: Session?
    private var pendingKey: Key?
    private var failedKeys = Set<Key>()
    private let setupQueue = DispatchQueue(label: "app.igreenlight.framegen.setup", qos: .userInitiated)
    /// The tiles of the frame that was `current` last time, which is `previous` this time.
    private var cached: (buffer: CVPixelBuffer, key: Key, tiles: [CVPixelBuffer])?

    init?(device: MTLDevice) {
        guard let queue = device.makeCommandQueue(), let lib = try? device.makeDefaultLibrary(bundle: .main) else { return nil }
        func pipeline(_ fragment: String, _ format: MTLPixelFormat) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "fullscreen_vertex")
            d.fragmentFunction = lib.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = format
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let cl = pipeline("framegen_copy_fragment", .r8Unorm), let cc = pipeline("framegen_copy_fragment", .rg8Unorm),
              let ml = pipeline("framegen_compose_fragment", .r8Unorm), let mc = pipeline("framegen_compose_fragment", .rg8Unorm) else { return nil }
        self.device = device
        commandQueue = queue
        copyLuma = cl; copyChroma = cc; composeLuma = ml; composeChroma = mc
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// The picture halfway between `previous` and `current` (same size and format, 8-bit biplanar), at their
    /// size. Blocks until the GPU is done. `.unavailable` while the model loads, and when it can't be done.
    func generate(previous: CVPixelBuffer, current: CVPixelBuffer, previousRTP: UInt32, currentRTP: UInt32, mode: FrameGeneration, phase: Float = 0.5) -> Result {
        let w = CVPixelBufferGetWidth(current), h = CVPixelBufferGetHeight(current)
        guard let plan = FrameGenPlan(width: w, height: h, mode: mode) else { return .unavailable("not for a \(w)x\(h) picture") }
        let key = Key(plan: plan, format: CVPixelBufferGetPixelFormatType(current))

        lock.lock()
        let s = session
        let ready = s?.key == key
        let failed = failedKeys.contains(key)
        if !ready && pendingKey != key && !failed {
            pendingKey = key
            setupQueue.async { [weak self] in self?.startSession(key) }
        }
        lock.unlock()
        guard ready, let s else { return .unavailable(failed ? "the interpolator refused \(plan.summary)" : "loading the model for \(plan.summary)…") }

        guard let cmd = commandQueue.makeCommandBuffer() else { return .unavailable("no command buffer") }
        var keep: [CVMetalTexture] = []
        // Kept only once this pass has run: tiles cut in a command buffer that is given up were never drawn.
        let known = cached
        cached = nil
        let before: [CVPixelBuffer]
        if let known, known.buffer === previous, known.key == key { before = known.tiles }
        else {
            guard let t = cut(previous, plan, s, cmd, &keep) else { return .unavailable("no buffers for the tiles") }
            before = t
        }
        guard let after = cut(current, plan, s, cmd, &keep) else { return .unavailable("no buffers for the tiles") }

        // Times that move with the stream; the generated frame's lies between them.
        let step = Int64(max(2, Int32(truncatingIfNeeded: currentRTP &- previousRTP)))
        let t1 = Int64(currentRTP) + (1 << 33), t0 = t1 - step
        var made: [CVPixelBuffer] = []
        for i in plan.tiles.indices {
            guard let out = Self.buffer(from: s.destinationPool),
                  let a = VTFrameProcessorFrame(buffer: before[i], presentationTimeStamp: CMTime(value: t0, timescale: 90_000)),
                  let b = VTFrameProcessorFrame(buffer: after[i], presentationTimeStamp: CMTime(value: t1, timescale: 90_000)),
                  let d = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: CMTime(value: t0 + CMTimeValue(Double(step) * Double(phase)), timescale: 90_000)),
                  let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: b, previousFrame: a, interpolationPhase: [phase], destinationFrames: [d])
            else { return .unavailable("no buffers for the tiles") }
            s.processors[i].process(with: cmd, parameters: params)
            made.append(out)
        }
        guard let output = Self.buffer(from: s.outputPool), compose(made, into: output, plan, cmd, &keep) else { return .unavailable("no buffer for the picture") }
        cmd.commit()
        cmd.waitUntilCompleted()
        guard cmd.status == .completed else { return .unavailable("the GPU pass failed: \(cmd.error?.localizedDescription ?? "?")") }
        cached = (current, key, after)
        // What says how to read the picture (matrix, range of colours, where the chroma samples sit).
        for k in [kCVImageBufferYCbCrMatrixKey, kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
                  kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey] {
            if let v = CVBufferCopyAttachment(current, k, nil) { CVBufferSetAttachment(output, k, v, .shouldPropagate) }
        }
        return .frame(output, plan)
    }

    /// Lets go of the sessions (each holds a model) and the cached tiles.
    func reset() {
        lock.lock()
        let s = session
        session = nil
        failedKeys.removeAll()
        lock.unlock()
        cached = nil
        s?.processors.forEach { $0.endSession() }
    }

    // MARK: Sessions

    private func startSession(_ key: Key) {
        let t0 = Date()
        let s = Session(key: key)
        var ok = false
        if let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: key.plan.tileWidth, frameHeight: key.plan.tileHeight, numberOfInterpolatedFrames: 1) {
            s.sourcePool = Self.pool(cfg.sourcePixelBufferAttributes)
            s.destinationPool = Self.pool(cfg.destinationPixelBufferAttributes)
            s.outputPool = Self.pool([kCVPixelBufferPixelFormatTypeKey as String: key.format, kCVPixelBufferWidthKey as String: key.plan.sourceWidth,
                                      kCVPixelBufferHeightKey as String: key.plan.sourceHeight, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
            do {
                // One session per tile: each is given the same part of the picture every time.
                for _ in key.plan.tiles {
                    let p = VTFrameProcessor()
                    try p.startSession(configuration: cfg)
                    s.processors.append(p)
                }
                // A size the interpolator doesn't take starts a session all the same and only fails when used,
                // and in a command buffer without a word: so each is tried once here, where it can say so.
                if let a = Self.buffer(from: s.sourcePool), let b = Self.buffer(from: s.sourcePool), let d = Self.buffer(from: s.destinationPool),
                   let fa = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: 0, timescale: 90_000)),
                   let fb = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: 3000, timescale: 90_000)),
                   let fd = VTFrameProcessorFrame(buffer: d, presentationTimeStamp: CMTime(value: 1500, timescale: 90_000)),
                   let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: fb, previousFrame: fa, interpolationPhase: [0.5], destinationFrames: [fd]) {
                    var refused: Error?
                    for p in s.processors {
                        let done = DispatchSemaphore(value: 0)
                        p.process(parameters: params) { _, error in refused = refused ?? error; done.signal() }
                        done.wait()
                    }
                    if let refused { throw refused }
                    ok = s.outputPool != nil
                }
            } catch {
                log("FrameGen", "session failed for \(key.plan.summary): \(error.localizedDescription)")
            }
        }
        if ok { log("FrameGen", "ready for \(key.plan.sourceWidth)x\(key.plan.sourceHeight), \(key.plan.summary), in \(String(format: "%.0f", Date().timeIntervalSince(t0) * 1000)) ms") }
        lock.lock()
        if pendingKey == key { pendingKey = nil }
        if ok {
            let old = session
            session = s
            lock.unlock()
            old?.processors.forEach { $0.endSession() }
        } else {
            failedKeys.insert(key)
            lock.unlock()
            s.processors.forEach { $0.endSession() }
        }
    }

    private static func pool(_ attributes: [String: Any]) -> CVPixelBufferPool? {
        var attributes = attributes
        attributes[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attributes as CFDictionary, &pool)
        return pool
    }

    private static func buffer(from pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    // MARK: Tiles

    private func texture(_ buffer: CVPixelBuffer, plane: Int, target: Bool, _ keep: inout [CVMetalTexture]) -> MTLTexture? {
        guard let cache = textureCache else { return nil }
        var made: CVMetalTexture?
        let usage: MTLTextureUsage = target ? [.renderTarget, .shaderRead] : .shaderRead
        let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, attributes, plane == 0 ? .r8Unorm : .rg8Unorm,
                                                  CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &made)
        guard let made else { return nil }
        keep.append(made)
        return CVMetalTextureGetTexture(made)
    }

    private func pass(_ cmd: MTLCommandBuffer, to target: MTLTexture, _ body: (MTLRenderCommandEncoder) -> Void) -> Bool {
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .dontCare
        rpd.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
        body(enc)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        return true
    }

    /// Copies each tile's part of `buffer` into a buffer of the tile's size. The bytes are copied as they are:
    /// the interpolator is handed full-range video as if it were video-range and returns it the same way
    /// (measured: a full-range ramp comes back 0…255, within a code).
    private func cut(_ buffer: CVPixelBuffer, _ plan: FrameGenPlan, _ s: Session, _ cmd: MTLCommandBuffer, _ keep: inout [CVMetalTexture]) -> [CVPixelBuffer]? {
        guard let luma = texture(buffer, plane: 0, target: false, &keep), let chroma = texture(buffer, plane: 1, target: false, &keep) else { return nil }
        let w = Float(plan.sourceWidth), h = Float(plan.sourceHeight)
        var tiles: [CVPixelBuffer] = []
        for tile in plan.tiles {
            guard let out = Self.buffer(from: s.sourcePool) else { return nil }
            var rect = SIMD4<Float>(Float(tile.x) / w, Float(tile.y) / h, Float(tile.width) / w, Float(tile.height) / h)
            for (plane, source, pipeline) in [(0, luma, copyLuma), (1, chroma, copyChroma)] {
                guard let target = texture(out, plane: plane, target: true, &keep),
                      pass(cmd, to: target, { enc in
                          enc.setRenderPipelineState(pipeline)
                          enc.setFragmentTexture(source, index: 0)
                          enc.setFragmentBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
                      }) else { return nil }
            }
            tiles.append(out)
        }
        return tiles
    }

    /// Mirrors `FrameGenComposeParams` in Shaders.metal.
    private struct ComposeParams {
        var rect: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        var feather: SIMD4<Float>
        var count: SIMD4<Float>
    }

    private func compose(_ tiles: [CVPixelBuffer], into output: CVPixelBuffer, _ plan: FrameGenPlan, _ cmd: MTLCommandBuffer, _ keep: inout [CVMetalTexture]) -> Bool {
        let w = Float(plan.sourceWidth), h = Float(plan.sourceHeight)
        let rects = plan.tiles.map { SIMD4<Float>(Float($0.x) / w, Float($0.y) / h, Float($0.width) / w, Float($0.height) / h) }
        func rect(_ i: Int) -> SIMD4<Float> { rects[min(i, rects.count - 1)] }
        // Across an overlap: the outer quarter of each tile is left out and the two cross-fade over the middle half.
        let o = plan.overlap
        let fx = Float(o.x) / w, fy = Float(o.y) / h
        var params = ComposeParams(rect: (rect(0), rect(1), rect(2), rect(3)),
                                   feather: SIMD4(fx / 4, fy / 4, fx > 0 ? 2 / fx : 1e6, fy > 0 ? 2 / fy : 1e6),
                                   count: SIMD4(Float(rects.count), 0, 0, 0))
        for (plane, pipeline) in [(0, composeLuma), (1, composeChroma)] {
            let sources = tiles.compactMap { texture($0, plane: plane, target: false, &keep) }
            guard sources.count == tiles.count, !sources.isEmpty, let target = texture(output, plane: plane, target: true, &keep),
                  pass(cmd, to: target, { enc in
                      enc.setRenderPipelineState(pipeline)
                      for i in 0..<4 { enc.setFragmentTexture(sources[min(i, sources.count - 1)], index: i) }
                      enc.setFragmentBytes(&params, length: MemoryLayout<ComposeParams>.stride, index: 0)
                  }) else { return false }
        }
        return true
    }
}
#endif
