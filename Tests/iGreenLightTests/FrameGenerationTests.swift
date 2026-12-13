import Foundation
import CoreVideo
import CoreGraphics
import ImageIO
import Metal
import MetalKit
#if os(macOS)
import AppKit
#endif
import QuartzCore
import Testing
import WebRTC
@testable import iGreenLight

/// Frame generation: how a picture is cut up for the interpolator, when a frame is generated at all, and the
/// GPU passes around VideoToolbox's interpolation.
@Suite(.serialized) struct FrameGenerationTests {
    // MARK: The plan

    @Test func aPictureThatFitsIsInterpolatedAsItIs() throws {
        for mode in [FrameGeneration.fast, .balanced, .sharp] {
            let plan = try #require(FrameGenPlan(width: 1280, height: 720, mode: mode))
            #expect(plan.tiles == [.init(x: 0, y: 0, width: 1280, height: 720)])
            #expect(plan.tileWidth == 1280 && plan.tileHeight == 720 && plan.unscaled)
        }
        #expect(FrameGenPlan(width: 1920, height: 1080, mode: .off) == nil)
    }

    @Test func fastScalesTheWholePictureDown() throws {
        for (w, h, tw, th) in [(1920, 1080, 1280, 720), (2560, 1440, 1280, 720), (1920, 1200, 1152, 720), (2560, 1600, 1152, 720)] {
            let plan = try #require(FrameGenPlan(width: w, height: h, mode: .fast))
            #expect(plan.tiles == [.init(x: 0, y: 0, width: w, height: h)])
            #expect(plan.tileWidth == tw && plan.tileHeight == th, "\(w)x\(h)")
            #expect(!plan.unscaled)
        }
    }

    @Test func sharpCutsFourOverlappingTilesWithinTheInterpolatorsLimit() throws {
        for (w, h) in [(1920, 1080), (2560, 1440), (1920, 1200), (2560, 1600)] {
            let plan = try #require(FrameGenPlan(width: w, height: h, mode: .sharp))
            #expect(plan.tiles.count == 4)
            #expect(plan.tileWidth <= 1280 && plan.tileHeight <= 720 && plan.tileWidth % 16 == 0 && plan.tileHeight % 16 == 0)
            // Together they cover the picture, each starts on a chroma sample, and neighbours share a band.
            #expect(plan.tiles.map(\.x).min() == 0 && plan.tiles.map { $0.x + $0.width }.max() == w)
            #expect(plan.tiles.map(\.y).min() == 0 && plan.tiles.map { $0.y + $0.height }.max() == h)
            #expect(plan.tiles.allSatisfy { $0.x % 2 == 0 && $0.y % 2 == 0 })
            #expect(plan.overlap.x >= 32 && plan.overlap.y >= 32, "\(w)x\(h): \(plan.overlap)")
        }
        // 1080p is cut without scaling; 1440p doesn't fit and has its tiles scaled a little.
        #expect(try #require(FrameGenPlan(width: 1920, height: 1080, mode: .sharp)).unscaled)
        let big = try #require(FrameGenPlan(width: 2560, height: 1440, mode: .sharp))
        #expect(!big.unscaled && big.tileWidth == 1280 && big.tileHeight == 720)
        #expect(Double(big.tileWidth) / Double(big.tiles[0].width) > 0.95)
    }

    @Test func fastestIsOneSmallerPass() throws {
        let hd = try #require(FrameGenPlan(width: 1920, height: 1080, mode: .fastest))
        #expect(hd.tiles == [FrameGenPlan.Tile(x: 0, y: 0, width: 1920, height: 1080)])
        #expect(hd.tileWidth == 1024 && hd.tileHeight == 576)
        let big = try #require(FrameGenPlan(width: 2560, height: 1440, mode: .fastest))
        #expect(big.tiles.count == 1 && big.tileWidth == 1024)
        // A picture that small already is generated as it is.
        #expect(FrameGenPlan(width: 960, height: 540, mode: .fastest)?.unscaled == true)
    }

    @Test func balancedGeneratesAtThreeQuartersOfThePicturesSize() throws {
        // The same tiles as Sharp, each at 75 % of the picture's own scale, in multiples of 16.
        let big = try #require(FrameGenPlan(width: 2560, height: 1440, mode: .balanced))
        #expect(big.tiles == FrameGenPlan(width: 2560, height: 1440, mode: .sharp)?.tiles)
        #expect(big.tileWidth == 1008 && big.tileHeight == 576)
        let hd = try #require(FrameGenPlan(width: 1920, height: 1080, mode: .balanced))
        #expect(hd.tiles == FrameGenPlan(width: 1920, height: 1080, mode: .sharp)?.tiles)
        #expect(hd.tileWidth == 768 && hd.tileHeight == 432 && !hd.unscaled)
        // A picture that fits in one pass is generated as it is, in every mode.
        #expect(FrameGenPlan(width: 1280, height: 720, mode: .balanced)?.unscaled == true)
    }

    // MARK: When to generate

    /// Every pixel is compared: a repeat stays a repeat when the encoder touched it up, and a new picture is
    /// one even when only a cursor moved in it.
    @Test func aRepeatANewPictureAndACutAreToldApart() throws {
        let a = try Self.frame(1280, 720, squareAt: 300)
        let again = try Self.frame(1280, 720, squareAt: 300)
        let moved = try Self.frame(1280, 720, squareAt: 364)
        let other = try Self.frame(1280, 720, squareAt: 300, inverted: true)
        let same = try #require(LumaChange.between(again, a))
        #expect(same.isRepeat && same.moved == 0 && same.clusters == 0 && same.mean == 0)
        let d = try #require(LumaChange.between(moved, a))
        #expect(!d.isRepeat && !d.isCut, "\(d)")
        #expect(try #require(LumaChange.between(other, a)).isCut)
        // A code or two on one pixel in seven, ten codes on a few of those: the same picture.
        let touched = try #require(LumaChange.between(try Self.polished(a), a))
        #expect(touched.isRepeat && touched.moved > 0.001 && touched.mean > 0.05, "\(touched)")
        // A 12-pixel cursor that moved: a new picture, though next to nothing of it changed.
        let cursor = try #require(LumaChange.between(try Self.altered(a) { y, stride, _, _ in for r in 300..<312 { for x in 0..<12 { y[r * stride + 500 + x] = 250 } } }, a))
        #expect(!cursor.isRepeat && cursor.moved < 0.001 && cursor.clusters >= 4, "\(cursor)")
        // Another size, or not 8-bit: no answer.
        #expect(LumaChange.between(try Self.frame(640, 368, squareAt: 100), a) == nil)
        // The stream frame before is what a frame is compared with.
        var watch = RepeatWatch()
        #expect(watch.change(to: a) == nil)
        #expect(watch.change(to: again)?.isRepeat == true)
        #expect(watch.change(to: moved)?.isRepeat == false)
    }

    // MARK: Where the tests can run

    /// A virtual machine (GitHub's runners are) has neither the interpolation model nor a display that reports
    /// what it showed, so the tests that need them are skipped there. On a real Mac or iPhone they always run:
    /// a model that stops working there is a failure, not a skip.
    enum Host {
        static let noModel: Comment = "a virtual machine where VideoToolbox's interpolation model doesn't run"
        static let noDisplay: Comment = "a virtual machine: its display doesn't report what it showed"

        static let isVirtualMachine: Bool = {
            var present: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname("kern.hv_vmm_present", &present, &size, nil, 0) == 0 && present != 0
        }()

        static var hasARealDisplay: Bool { !isVirtualMachine }

        /// In a virtual machine: asks the interpolator for one small frame and sees whether it comes.
        static let runsTheModel: Bool = {
            guard isVirtualMachine else { return true }
            #if targetEnvironment(simulator)
            return false
            #else
            guard #available(macOS 26.0, iOS 26.0, *), let device = MTLCreateSystemDefaultDevice(),
                  let engine = FrameInterpolationEngine(device: device),
                  let a = try? frame(640, 368, squareAt: 200), let b = try? frame(640, 368, squareAt: 232) else { return false }
            return (try? generate(engine, a, b, .fastest)) != nil
            #endif
        }()
    }

    // MARK: The GPU passes and the interpolator

    /// A full-range NV12 frame: a soft, non-repeating background and a bright 96 px square at `squareAt`.
    static func frame(_ w: Int, _ h: Int, squareAt x0: Int, squareY: Int? = nil, inverted: Bool = false) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attributes as CFDictionary, &made)
        let pb = try #require(made)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(pb, 0)).assumingMemoryBound(to: UInt8.self)
        let c = try #require(CVPixelBufferGetBaseAddressOfPlane(pb, 1)).assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let y0 = squareY ?? h / 2 - 48
        for r in 0..<h {
            for x in 0..<w {
                let fx = Double(x), fy = Double(r)
                var v = 70 + 30 * sin(fx * 0.011 + fy * 0.007) + 20 * sin(fx * 0.037 - fy * 0.023) + 12 * sin(fx * 0.0031 * fy * 0.01)
                if x >= x0, x < x0 + 96, r >= y0, r < y0 + 96 { v = 235 }
                y[r * ys + x] = UInt8(clamping: Int(inverted ? 255 - v : v))
            }
        }
        for r in 0..<(h / 2) { for x in 0..<w { c[r * cs + x] = x % 2 == 0 ? 110 : 150 } }
        return pb
    }

    /// Centre of the pixels brighter than 200 in a band of rows, and how many there are.
    static func bright(_ pb: CVPixelBuffer, rows: Range<Int>) -> (x: Double, count: Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), w = CVPixelBufferGetWidth(pb)
        var sum = 0, n = 0
        for r in rows { for x in 0..<w where y[r * stride + x] > 200 { sum += x; n += 1 } }
        return (n > 0 ? Double(sum) / Double(n) : -1, n)
    }

    /// Mean absolute difference of the luma of two buffers of the same size.
    static func lumaDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self), pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        let sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0), sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        let w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a)
        var sum = 0
        for r in 0..<h { for x in 0..<w { sum += abs(Int(pa[r * sa + x]) - Int(pb[r * sb + x])) } }
        return Double(sum) / Double(w * h)
    }

    #if !targetEnvironment(simulator)
    @available(macOS 26.0, iOS 26.0, *)
    static func generate(_ engine: FrameInterpolationEngine, _ a: CVPixelBuffer, _ b: CVPixelBuffer, _ mode: FrameGeneration) throws -> (CVPixelBuffer, FrameGenPlan) {
        // The first calls answer that the model is loading.
        let deadline = Date().addingTimeInterval(60)
        while true {
            switch engine.generate(previous: a, current: b, previousRTP: 90_000, currentRTP: 93_000, mode: mode) {
            case .frame(let picture, let plan): return (picture, plan)
            case .unavailable(let why):
                guard why.hasPrefix("loading"), Date() < deadline else { throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: why]) }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    /// A square that moves 64 px between two frames is halfway in the generated one, in both modes and at
    /// both sizes, and stays in one piece where it crosses the seam between two tiles.
    @Test(.enabled(if: Host.runsTheModel, Host.noModel), arguments: [(1920, 1080, FrameGeneration.fast), (1920, 1080, .sharp), (2560, 1440, .fast), (2560, 1440, .balanced), (2560, 1440, .sharp), (1280, 720, .sharp)])
    func theGeneratedFrameLiesHalfwayBetweenItsNeighbours(_ w: Int, _ h: Int, _ mode: FrameGeneration) throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        // Across the vertical seam (the middle of the picture), and in the rows of the horizontal one.
        let x0 = w / 2 - 80, rows = (h / 2 - 48)..<(h / 2 + 48)
        let a = try Self.frame(w, h, squareAt: x0), b = try Self.frame(w, h, squareAt: x0 + 64)
        let (mid, plan) = try Self.generate(engine, a, b, mode)
        #expect(CVPixelBufferGetWidth(mid) == w && CVPixelBufferGetHeight(mid) == h)
        #expect(CVPixelBufferGetPixelFormatType(mid) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let before = Self.bright(a, rows: rows), after = Self.bright(b, rows: rows), between = Self.bright(mid, rows: rows)
        #expect(abs(between.x - (before.x + after.x) / 2) < 6, "\(plan.summary): square at \(between.x), neighbours \(before.x) and \(after.x)")
        // One square, not two half-faded ones: about as many bright pixels as in a real frame.
        #expect(Double(between.count) > 0.7 * Double(before.count) && Double(between.count) < 1.3 * Double(before.count), "\(plan.summary): \(between.count) bright pixels against \(before.count)")
    }

    /// A picture that doesn't move comes back as it was, tiles, seams and scaling included.
    @Test(.enabled(if: Host.runsTheModel, Host.noModel), arguments: [(1920, 1080, FrameGeneration.fast, 2.5), (1920, 1080, .sharp, 1.0), (2560, 1440, .sharp, 2.0)])
    func aStillPictureComesBackAsItWas(_ w: Int, _ h: Int, _ mode: FrameGeneration, _ tolerance: Double) throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        let a = try Self.frame(w, h, squareAt: w / 2 - 48), b = try Self.frame(w, h, squareAt: w / 2 - 48)
        let (mid, plan) = try Self.generate(engine, a, b, mode)
        let d = Self.lumaDifference(mid, a)
        #expect(d < tolerance, "\(plan.summary): mean difference \(d) codes")
    }

    /// The whole generator on a stream as the decoder delivers it, at its real pace.
    private func run(pictureEvery repeats: Int, frames: Int) throws -> [FrameGenerator.Output] {
        try run(pictureEvery: repeats, frames: frames, lost: [], jitter: 0).map(\.0)
    }

    /// `lost`: pictures (not frames) that never arrive. `jitter`: every other picture arrives this much late.
    /// The memory the process answers for, in MB.
    static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return ok == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// A long run must not grow: frames, tiles and textures are all given back.
    @Test(.enabled(if: Host.runsTheModel, Host.noModel), arguments: [(1920, 1080, FrameGeneration.sharp), (1920, 1080, .fast)])
    func aLongRunDoesNotGrow(_ w: Int, _ h: Int, _ mode: FrameGeneration) throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let lock = NSLock()
        var generated = 0, real = 0
        // Nothing is kept of what comes out, as the renderer keeps nothing once a frame is drawn.
        let generator = FrameGenerator(device: device) { out in lock.lock(); if out.generated { generated += 1 } else { real += 1 }; lock.unlock() }
        generator.mode = mode
        let pictures = try (0..<8).map { try Self.frame(w, h, squareAt: 200 + $0 * 64) }
        var marks: [Double] = []
        let start = Date()
        for i in 0..<3000 {
            autoreleasepool {
                let n = i / 2
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pictures[n % 14 < 8 ? n % 14 : 14 - n % 14]), rotation: ._0, timeStampNs: Int64(i) * 16_666_667)
                frame.timeStamp = Int32(90_000 + i * 1500)
                generator.push(frame, rtp: UInt32(90_000 + i * 1500), at: CACurrentMediaTime())
            }
            if i >= 600, i % 600 == 0 { marks.append(Self.footprint()) }
            Thread.sleep(until: start.addingTimeInterval(Double(i + 1) / 60))
        }
        Thread.sleep(forTimeInterval: 0.2)
        marks.append(Self.footprint())
        lock.lock(); let made = generated, passed = real; lock.unlock()
        print("framegen memory \(w)x\(h) \(mode.rawValue): \(marks.map { String(format: "%.0f", $0) }.joined(separator: " → ")) MB, \(made) generated, \(passed) real; \(generator.status)")
        // Every picture but the ones before the model was loaded has its generated frame.
        #expect(made > 1350, "\(made) generated of 1500 pictures")
        #expect((marks.last ?? 0) - (marks.first ?? 0) < 40, "grew from \(marks.first ?? 0) to \(marks.last ?? 0) MB")
    }

    private func run(pictureEvery repeats: Int, frames: Int, lost: Set<Int>, jitter: Double) throws -> [(FrameGenerator.Output, Double)] {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let lock = NSLock()
        var seen: [(FrameGenerator.Output, Double)] = []
        let generator = FrameGenerator(device: device) { out in let t = CACurrentMediaTime(); lock.lock(); seen.append((out, t)); lock.unlock() }
        generator.mode = .fast
        // A square that moves 16 px with every new picture; each picture is sent `repeats` times.
        let pictures = try (0..<8).map { try Self.frame(1280, 720, squareAt: 200 + $0 * 16) }
        let start = Date()
        for i in 0..<frames {
            let n = i / repeats
            // Back and forth, so that no two neighbouring pictures are the same.
            let picture = pictures[n % 14 < 8 ? n % 14 : 14 - n % 14]
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: picture), rotation: ._0, timeStampNs: Int64(i) * 16_666_667)
            frame.timeStamp = Int32(90_000 + i * 1500)
            if !lost.contains(n) {
                if jitter > 0, n % 2 == 1 { Thread.sleep(forTimeInterval: jitter) }
                generator.push(frame, rtp: UInt32(90_000 + i * 1500), at: CACurrentMediaTime())
            }
            let next = start.addingTimeInterval(Double(i + 1) / 60)
            Thread.sleep(until: next)
        }
        Thread.sleep(forTimeInterval: 0.1)
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    @Test(.enabled(if: Host.runsTheModel, Host.noModel)) func a30FpsGameInA60FpsStreamGetsAGeneratedFrameBetweenEveryTwoPictures() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let seen = try run(pictureEvery: 2, frames: 240)
        // In order, whatever queue each came from.
        let steps = zip(seen, seen.dropFirst()).map { Int32(truncatingIfNeeded: $1.rtp &- $0.rtp) }
        #expect(steps.allSatisfy { $0 > 0 }, "frames out of order")
        // Once it has started (the model loads first), generated and real frames alternate, 1500 ticks apart,
        // and the repeats are gone.
        let first = try #require(seen.firstIndex { $0.generated }, "nothing was generated")
        let tail = Array(seen[first...].dropLast(2))
        #expect(tail.count > 60)
        #expect(tail.enumerated().allSatisfy { $0.element.generated == ($0.offset % 2 == 0) }, "\(tail.map { $0.generated ? "g" : "r" }.joined())")
        #expect(zip(tail, tail.dropFirst()).allSatisfy { $1.rtp &- $0.rtp == 1500 })
        // The picture between two real ones has the square between theirs.
        let rows = (720 / 2 - 48)..<(720 / 2 + 48)
        func x(_ o: FrameGenerator.Output) throws -> Double { Self.bright(try #require((o.frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer), rows: rows).x }
        let i = tail.count / 2 / 2 * 2
        let between = try x(tail[i]), before = try x(tail[i - 1]), after = try x(tail[i + 1])
        #expect(abs(between - (before + after) / 2) < 4 && abs(after - before) > 8, "square at \(between), neighbours \(before) and \(after)")
    }

    @Test(.enabled(if: Host.runsTheModel, Host.noModel)) func aLostFrameAndUnevenArrivalsDontBreakTheRhythm() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        // Every other picture arrives 8 ms late, and picture 80 is lost on the way.
        let seen = try run(pictureEvery: 2, frames: 240, lost: [80], jitter: 0.008)
        let first = try #require(seen.firstIndex { $0.0.generated }, "nothing was generated")
        let tail = Array(seen[(first + 20)...].dropLast(2))
        #expect(tail.count > 60)
        // Generated and real frames go on alternating, through the lost picture as well.
        #expect(tail.enumerated().allSatisfy { $0.element.0.generated == ($0.offset % 2 == 0) }, "\(tail.map { $0.0.generated ? "g" : "r" }.joined())")
        // One step is longer, where the picture is missing; the generated frame after it is the picture
        // half an interval before the real one, not halfway across the gap.
        let steps = zip(tail, tail.dropFirst()).map { Int($1.0.rtp &- $0.0.rtp) }
        #expect(steps.filter { $0 != 1500 } == [4500], "\(steps.filter { $0 != 1500 })")
        // And they are shown evenly, late arrivals or not.
        let gaps = zip(tail, tail.dropFirst()).filter { $1.0.rtp &- $0.0.rtp == 1500 }.map { ($1.1 - $0.1) * 1000 }
        let even = gaps.filter { abs($0 - 16.7) < 3 }.count
        print(String(format: "frame pacing: %d of %d steps within 3 ms of 16.7, worst %.1f ms", even, gaps.count, gaps.map { abs($0 - 16.7) }.max() ?? 0))
        #expect(Double(even) > Double(gaps.count) * 0.9)
    }

    @Test func theClockTimesFramesByTheirTimestampsAndWaitsForLateOnes() {
        var clock = FrameClock()
        // Frames 33.3 ms apart; every third arrives 10 ms late.
        var worst = 0.0
        for i in 0..<300 {
            let ideal = 100 + Double(i) / 30
            let late = i % 3 == 2 ? 0.010 : 0
            let due = clock.arrived(rtp: 0xFFFF_0000 &+ UInt32(i) * 3000, at: ideal + late) + clock.margin
            if i > 30 {
                // Due no earlier than it arrived, and at the same distance from its timestamp every time.
                #expect(due >= ideal + late - 1e-9)
                worst = max(worst, abs(due - ideal - 0.010))
            }
        }
        #expect(worst < 0.002, "timeline moved by \(worst * 1000) ms")
        // With the network calm again, the wait shrinks.
        for i in 300..<1200 { _ = clock.arrived(rtp: 0xFFFF_0000 &+ UInt32(i) * 3000, at: 100 + Double(i) / 30) }
        #expect(clock.margin < 0.001)
        // A frame later than the clock is willing to wait for doesn't move it further than that.
        _ = clock.arrived(rtp: 0xFFFF_0000 &+ 1200 * 3000, at: 100 + 1200.0 / 30 + 0.5)
        #expect(clock.margin <= FrameClock.maxMargin)
    }

    /// Mean luma, and mean light after the HDR highlight boost (`present_output`, luma standing in for RGB).
    static func light(_ pb: CVPixelBuffer, peak: Double) -> (luma: Double, boosted: Double, top: Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0), stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        var table = [Double](repeating: 0, count: 256)
        for v in 0..<256 {
            let lin = pow(Double(v) / 255, 2.2), t = max(0, min(1, (lin - 0.5) / 0.5))
            table[v] = lin * (1 + (peak - 1) * t * t)
        }
        var sum = 0.0, boosted = 0.0, top = 0
        for r in 0..<h { for x in 0..<w { let v = Int(y[r * stride + x]); sum += Double(v); boosted += table[v]; top = max(top, v) } }
        return (sum / Double(w * h), boosted / Double(w * h), top)
    }

    @Test(.enabled(if: Host.runsTheModel, Host.noModel)) func aGeneratedFrameIsAsBrightAsItsNeighbours() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        for (w, h) in [(1920, 1080), (2560, 1440)] {
            let a = try Self.frame(w, h, squareAt: 300), b = try Self.frame(w, h, squareAt: 364)
            let real = Self.light(a, peak: 2.5)
            for mode in [FrameGeneration.fast, .balanced, .sharp] {
                let (mid, _) = try Self.generate(engine, a, b, mode)
                let g = Self.light(mid, peak: 2.5)
                print(String(format: "brightness %dx%d %@: luma real %.2f generated %.2f; HDR light real %.5f generated %.5f (%+.1f %%); top %d vs %d",
                             w, h, mode.rawValue, real.luma, g.luma, real.boosted, g.boosted, 100 * (g.boosted / real.boosted - 1), real.top, g.top))
                // A generated frame that is darker or brighter than its neighbours flickers at 30 Hz.
                #expect(abs(g.luma - real.luma) < 1 && abs(g.boosted / real.boosted - 1) < 0.02)
            }
        }
    }

    @Test func a60FpsGameIsLeftAlone() throws {
        let seen = try run(pictureEvery: 1, frames: 90)
        #expect(seen.count == 90 && seen.allSatisfy { !$0.generated })
        #expect(zip(seen, seen.dropFirst()).allSatisfy { $1.rtp &- $0.rtp == 1500 })
    }

    /// A picture to look at, not a test: with FRAMEGEN_IMAGE (a PNG) in the environment, pans the image by
    /// 48 px between two 2560×1440 frames and writes, side by side at 1:1, the true halfway picture, Fast's,
    /// Balanced's and Sharp's, cut out around the middle of the picture where the four tiles meet. The file goes to the
    /// app's temporary folder (it is sandboxed) and its path is printed.
    /// (`TEST_RUNNER_FRAMEGEN_IMAGE=… xcodebuild test …` passes the variable on.)
    @Test func comparisonPicture() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let env = ProcessInfo.processInfo.environment
        guard let imagePath = env["FRAMEGEN_IMAGE"] else { return }
        let w = 2560, h = 1440, shift = 48
        let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: imagePath) as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        // Drawn wider than the frame, so that a pan has picture to bring in.
        let cw = w + shift
        var rgba = [UInt8](repeating: 0, count: cw * h * 4)
        rgba.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: cw, height: h, bitsPerComponent: 8, bytesPerRow: cw * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: cw, height: h))
        }
        func frame(offset: Int) throws -> CVPixelBuffer {
            let pb = try Self.frame(w, h, squareAt: -1000)
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
            let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for r in 0..<h { for x in 0..<w {
                let i = (r * cw + x + offset) * 4
                let R = Double(rgba[i]), G = Double(rgba[i + 1]), B = Double(rgba[i + 2])
                let Y = 0.2126 * R + 0.7152 * G + 0.0722 * B
                y[r * ys + x] = UInt8(clamping: Int(Y.rounded()))
                if r % 2 == 0, x % 2 == 0 {
                    c[(r / 2) * cs + x] = UInt8(clamping: Int((128 + (B - Y) / 1.8556).rounded()))
                    c[(r / 2) * cs + x + 1] = UInt8(clamping: Int((128 + (R - Y) / 1.5748).rounded()))
                }
            } }
            return pb
        }
        let a = try frame(offset: 0), b = try frame(offset: shift), truth = try frame(offset: shift / 2)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        let fast = try Self.generate(engine, a, b, .fast).0
        engine.reset()
        let balanced = try Self.generate(engine, a, b, .balanced).0
        engine.reset()
        let sharp = try Self.generate(engine, a, b, .sharp).0
        func psnr(_ p: CVPixelBuffer) -> Double {
            CVPixelBufferLockBaseAddress(p, .readOnly); CVPixelBufferLockBaseAddress(truth, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(p, .readOnly); CVPixelBufferUnlockBaseAddress(truth, .readOnly) }
            let pa = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), pt = CVPixelBufferGetBaseAddressOfPlane(truth, 0)!.assumingMemoryBound(to: UInt8.self)
            let sa = CVPixelBufferGetBytesPerRowOfPlane(p, 0), st = CVPixelBufferGetBytesPerRowOfPlane(truth, 0)
            var sum = 0.0
            // Not the outer 64 px: what a pan brings in from outside the picture can't be known.
            for r in 64..<(h - 64) { for x in 64..<(w - 64) { let d = Double(pa[r * sa + x]) - Double(pt[r * st + x]); sum += d * d } }
            return 10 * log10(255 * 255 / (sum / Double((w - 128) * (h - 128))))
        }
        print(String(format: "frame generation picture: luma PSNR against the true halfway frame: fast %.1f dB, balanced %.1f dB, sharp %.1f dB", psnr(fast), psnr(balanced), psnr(sharp)))
        // Four 640×400 cut-outs around the centre, side by side: truth, fast, balanced, sharp.
        let pw = 640, ph = 400, x0 = w / 2 - pw / 2, y0 = h / 2 - ph / 2
        var out = RGBAImage(width: pw * 4 + 24, height: ph)
        for (n, p) in [truth, fast, balanced, sharp].enumerated() {
            CVPixelBufferLockBaseAddress(p, .readOnly)
            let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), c = CVPixelBufferGetBaseAddressOfPlane(p, 1)!.assumingMemoryBound(to: UInt8.self)
            let ys = CVPixelBufferGetBytesPerRowOfPlane(p, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(p, 1)
            for r in 0..<ph { for x in 0..<pw {
                let sx = x0 + x, sy = y0 + r
                let Y = Double(y[sy * ys + sx]), cb = Double(c[(sy / 2) * cs + sx / 2 * 2]) - 128, cr = Double(c[(sy / 2) * cs + sx / 2 * 2 + 1]) - 128
                let i = (r * out.width + n * (pw + 8) + x) * 4
                out.pixels[i] = UInt8(clamping: Int((Y + 1.5748 * cr).rounded()))
                out.pixels[i + 1] = UInt8(clamping: Int((Y - 0.1873 * cb - 0.4681 * cr).rounded()))
                out.pixels[i + 2] = UInt8(clamping: Int((Y + 1.8556 * cb).rounded()))
                out.pixels[i + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(p, .readOnly)
        }
        for i in stride(from: 3, to: out.pixels.count, by: 4) { out.pixels[i] = 255 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("framegen-truth-fast-balanced-sharp.png")
        try out.writePNG(to: url)
        print("frame generation picture written to \(url.path)")
    }

    /// What a generated frame costs, for the record (the budget is one 30 fps frame, 33 ms).
    /// Past 65,536 generated tiles in one process: where the interpolator, asked the way 0.6.2 asked it,
    /// raised an exception that ended the app. Takes a few minutes.
    @Test(.enabled(if: Host.runsTheModel, Host.noModel)) func itGoesOnPastSixtyFiveThousandTiles() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        let frames = try (0..<4).map { try Self.frame(640, 368, squareAt: 100 + $0 * 24) }
        _ = try Self.generate(engine, frames[0], frames[1], .fast)
        var notMade = 0, why = ""
        for i in 0..<80_000 {
            autoreleasepool {
                if case .unavailable(let w) = engine.generate(previous: frames[i % 4], current: frames[(i + 1) % 4], previousRTP: 0, currentRTP: 3000, mode: .fast) { notMade += 1; why = w }
            }
        }
        print(String(format: "past the limit: %d of 80000 not made %@, %.0f MB", notMade, why, Self.footprint()))
        #expect(notMade == 0)
    }

    /// A 30 fps game in a 60 fps stream. Only what the display showed counts: all of it, 30 real and 60 with
    /// the generated; a new picture shown by way of its repeat still counts once; frames never shown don't.
    @Test func theCounterCountsWhatTheDisplayShowed() throws {
        let pictures = try (0..<8).map { try Self.frame(640, 368, squareAt: 100 + $0 * 48) }
        func run(showGenerated: (Int) -> Bool, showReal: (Int) -> Bool, viaRepeat: Bool = false) -> (real: Int, shown: Int) {
            let counter = FrameCounter()
            counter.enabled = true
            for i in 0..<240 {
                let t = Double(i) / 60, rtp = UInt32(i) * 1500
                counter.arrived(rtp: rtp, isRepeat: i % 2 == 1)
                if i % 2 == 0 {
                    if showGenerated(i / 2) { counter.shown(rtp: rtp &- 1500, generated: true, at: t) }
                    if !viaRepeat, showReal(i / 2) { counter.shown(rtp: rtp, generated: false, at: t) }
                } else if viaRepeat, showReal(i / 2) {
                    counter.shown(rtp: rtp, generated: false, at: t)
                    counter.shown(rtp: rtp, generated: false, at: t)   // and once more: still one picture
                }
            }
            return counter.reading(at: 4)
        }
        let all = run(showGenerated: { _ in true }, showReal: { _ in true })
        let noGenerated = run(showGenerated: { _ in false }, showReal: { _ in true })
        let halfGenerated = run(showGenerated: { $0 % 2 == 0 }, showReal: { _ in true })
        let halfReal = run(showGenerated: { _ in false }, showReal: { $0 % 2 == 0 })
        let repeats = run(showGenerated: { _ in false }, showReal: { _ in true }, viaRepeat: true)
        print("frame counter: all \(all), no generated \(noGenerated), half generated \(halfGenerated), half real \(halfReal), via repeats \(repeats)")
        #expect(all.real == 30 && all.shown == 60)
        #expect(noGenerated.real == 30 && noGenerated.shown == 30)
        #expect(halfGenerated.real == 30 && halfGenerated.shown == 45)
        #expect(halfReal.real == 15 && halfReal.shown == 15)
        #expect(repeats.real == 30 && repeats.shown == 30)
    }

    #if os(macOS)
    /// The whole way to the glass: a 30 fps game in a 60 fps 1080p stream, given to the renderer as the decoder
    /// gives it, drawn into a window that covers the screen with the picture settings this Mac has, and counted
    /// by what the display reports having shown. Puts a window on the screen for some seconds a mode.
    @Test(.enabled(if: Host.hasARealDisplay, Host.noDisplay), arguments: [FrameGeneration.off, .fastest, .fast, .balanced, .sharp])
    func whatReachesTheDisplay(_ mode: FrameGeneration) async throws {
        guard #available(macOS 26.0, *) else { return }
        let renderer = try MetalVideoRenderer()
        let settings = AppSettings.shared
        renderer.scaling = settings.scaling; renderer.upscaler = settings.upscaler; renderer.deband = settings.deband
        renderer.sharpness = settings.sharpness; renderer.edr = settings.edrExpansion; renderer.framePacing = settings.framePacing
        renderer.chromaUpsampling = settings.chromaUpsampling
        renderer.frameGeneration = mode
        renderer.frameGenerationKeepsGPUAwake = settings.frameGenerationKeepAwake
        renderer.frameCounter.enabled = true
        let window = await MainActor.run { () -> NSWindow in
            let frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1728, height: 1117)
            let w = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            let v = MTKView(frame: NSRect(origin: .zero, size: frame.size))
            renderer.configure(v)
            w.contentView = v
            w.isReleasedWhenClosed = false
            w.orderFrontRegardless()
            return w
        }
        let pictures = try (0..<8).map { try Self.frame(1920, 1080, squareAt: 200 + $0 * 64) }
        var readings: [(real: Int, shown: Int)] = []
        let start = Date(), seconds = 9
        for i in 0..<(seconds * 60) {
            autoreleasepool {
                let n = i / 2
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pictures[n % 14 < 8 ? n % 14 : 14 - n % 14]), rotation: ._0, timeStampNs: Int64(i) * 16_666_667)
                frame.timeStamp = Int32(90_000 + i * 1500)
                renderer.renderFrame(frame)
            }
            // Once the model is loaded and the counter's two seconds are full: a reading a second.
            if i >= 300, i % 60 == 0 { readings.append(renderer.frameCounter.reading(at: CACurrentMediaTime())) }
            try await Task.sleep(until: .now + .seconds(max(0, start.addingTimeInterval(Double(i + 1) / 60).timeIntervalSinceNow)), clock: .continuous)
        }
        readings.append(renderer.frameCounter.reading(at: CACurrentMediaTime()))
        let size = await MainActor.run { () -> String in
            let s = (window.contentView as? MTKView)?.drawableSize ?? .zero
            window.close()
            return "\(Int(s.width))x\(Int(s.height))"
        }
        print("on the display, \(mode.rawValue), 1080p to \(size): real / real + generated a second: \(readings.map { "\($0.real)/\($0.shown)" }.joined(separator: " ")); \(renderer.frameGenerationStatus); render \(renderer.timingSummary); pacing \(renderer.pacingSummary)")
        let worst = readings.map(\.shown).min() ?? 0, real = readings.map(\.real).min() ?? 0
        #expect(real >= 29, "the game's own pictures: \(real) a second on the display")
        if mode != .off { #expect(worst >= 58, "\(worst) frames a second on the display, of 60") }
    }
    #endif

    #if os(macOS)
    // MARK: Streams that are not nice, all the way to the display

    /// One frame of a made-up stream: when it reaches the renderer (seconds from the start), its place in
    /// the stream (60ths), the game's picture it carries, and whether the encoder touched the repeat up.
    struct Fed { var at: Double; var slot: Int; var picture: Int; var polished = false }

    struct Rough: CustomTestStringConvertible, Sendable {
        var name: String
        /// How many stream frames each of the game's pictures stays (2 = 30 fps), by picture number.
        var hold: @Sendable (Int, inout Lehmer) -> Int = { _, _ in 2 }
        var polished = false
        /// Seconds this frame is late by.
        var late: @Sendable (Int, inout Lehmer) -> Double = { _, _ in 0 }
        var lost: @Sendable (Int, inout Lehmer) -> Bool = { _, _ in false }
        var cursorOnly = false
        var cuts = false
        /// Frames a second expected on the display, at least; and the least share of the game's pictures.
        var expectShown = 58.0
        var expectReal = 0.97
        var testDescription: String { name }
    }

    struct Lehmer: Sendable {
        var state: UInt64 = 0x2545F4914F6CDD1D
        mutating func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
    }

    static let rough: [Rough] = [
        Rough(name: "clean 30"),
        Rough(name: "30, repeats touched up", polished: true),
        Rough(name: "30, arrival ±6 ms", late: { _, r in 0.006 + (r.next() * 2 - 1) * 0.006 }),
        Rough(name: "30, every 10th frame 14 ms late", late: { i, _ in i % 10 == 7 ? 0.014 : 0 }),
        Rough(name: "30, 2 % of the frames lost", lost: { _, r in r.next() < 0.02 }, expectShown: 56),
        Rough(name: "30, a 250 ms stall every 3 s then a burst", late: { i, _ in let p = i % 180; return p >= 90 && p < 105 ? Double(105 - p) / 60 + Double(p - 90) * 0.001 : 0 }, expectShown: 50, expectReal: 0.85),
        Rough(name: "40 fps game", hold: { n, _ in n % 2 == 0 ? 2 : 1 }),
        Rough(name: "20 fps game", hold: { _, _ in 3 }),
        Rough(name: "60 fps game", hold: { _, _ in 1 }),
        Rough(name: "30 ↔ 60 every 2 s", hold: { n, _ in (n / 90) % 2 == 0 ? 2 : 1 }),
        Rough(name: "uneven 30 to 60", hold: { _, r in r.next() < 0.5 ? 2 : 1 }, expectShown: 57),
        Rough(name: "30, only a cursor moves", cursorOnly: true),
        Rough(name: "30, a cut every half second", cuts: true, expectShown: 54),
        Rough(name: "24 fps (3-2)", hold: { n, _ in n % 2 == 0 ? 3 : 2 }),
        Rough(name: "20 fps, touched up, ±6 ms", hold: { _, _ in 3 }, polished: true, late: { _, r in 0.006 + (r.next() * 2 - 1) * 0.006 }),
        Rough(name: "40, arrival ±6 ms", hold: { n, _ in n % 2 == 0 ? 2 : 1 }, late: { _, r in 0.006 + (r.next() * 2 - 1) * 0.006 }),
        Rough(name: "40, 2 % of the frames lost", hold: { n, _ in n % 2 == 0 ? 2 : 1 }, lost: { _, r in r.next() < 0.02 }, expectShown: 56),
        Rough(name: "40, repeats touched up", hold: { n, _ in n % 2 == 0 ? 2 : 1 }, polished: true),
        Rough(name: "60, arrival ±6 ms", hold: { _, _ in 1 }, late: { _, r in 0.006 + (r.next() * 2 - 1) * 0.006 }),
        Rough(name: "30 on a bad link: touched up, ±6 ms, 2 % lost", polished: true, late: { _, r in 0.006 + (r.next() * 2 - 1) * 0.006 }, lost: { _, r in r.next() < 0.02 }, expectShown: 56),
        Rough(name: "40 on a bad link: touched up, ±6 ms, 2 % lost", hold: { n, _ in n % 2 == 0 ? 2 : 1 }, polished: true, late: { _, r in 0.006 + (r.next() * 2 - 1) * 0.006 }, lost: { _, r in r.next() < 0.02 }, expectShown: 56),
    ]

    /// A copy of a picture with something done to its luma.
    static func altered(_ pb: CVPixelBuffer, _ change: (UnsafeMutablePointer<UInt8>, Int, Int, Int) -> Void) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        CVPixelBufferCreate(nil, w, h, CVPixelBufferGetPixelFormatType(pb), attributes as CFDictionary, &made)
        let out = try #require(made)
        CVPixelBufferLockBaseAddress(pb, .readOnly); CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly); CVPixelBufferUnlockBaseAddress(out, []) }
        for plane in 0..<2 {
            let src = try #require(CVPixelBufferGetBaseAddressOfPlane(pb, plane)), dst = try #require(CVPixelBufferGetBaseAddressOfPlane(out, plane))
            let ss = CVPixelBufferGetBytesPerRowOfPlane(pb, plane), ds = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            for r in 0..<CVPixelBufferGetHeightOfPlane(pb, plane) { memcpy(dst + r * ds, src + r * ss, min(ss, ds)) }
        }
        change(try #require(CVPixelBufferGetBaseAddressOfPlane(out, 0)).assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(out, 0), w, h)
        return out
    }

    /// What an encoder's second go at a picture does to it: a code or two here and there, more around an edge or two.
    static func polished(_ pb: CVPixelBuffer) throws -> CVPixelBuffer {
        try altered(pb) { y, stride, w, h in
            var r = Lehmer(state: 99)
            for row in 0..<h {
                var x = Int(r.next() * 9)
                while x < w {
                    let p = y + row * stride + x
                    let by = r.next()
                    p.pointee = UInt8(clamping: Int(p.pointee) + (r.next() < 0.5 ? 1 : -1) * (by < 0.85 ? 1 : by < 0.98 ? 3 : 10))
                    x += 3 + Int(r.next() * 9)
                }
            }
        }
    }

    /// The whole way to the glass, with streams as they come: late, lost, bunched, touched up, at any rate.
    /// A window covers the screen for some ten seconds a stream.
    @Test(.enabled(if: Host.hasARealDisplay, Host.noDisplay), arguments: rough)
    func aRoughStreamReachesTheDisplay(_ stream: Rough) async throws {
        guard #available(macOS 26.0, *) else { return }
        // `TEST_RUNNER_ROUGH="bad link" xcodebuild test …` runs only the streams whose name has that in it.
        if let only = ProcessInfo.processInfo.environment["ROUGH"], !stream.name.contains(only) { return }
        let seconds = 8, warmUp = 150
        // The game's pictures.
        var base = try (0..<8).map { try Self.frame(1920, 1080, squareAt: 200 + $0 * 64) }
        if stream.cursorOnly {
            base = try (0..<8).map { n in try Self.altered(base[0]) { y, stride, _, _ in for r in 300..<312 { for x in 0..<12 { y[r * stride + 400 + n * 40 + x] = 250 } } } }
        }
        let inverted = stream.cuts ? try (0..<8).map { try Self.frame(1920, 1080, squareAt: 200 + $0 * 64, inverted: true) } : []
        let touched = stream.polished ? try base.map { try Self.polished($0) } : []
        func buffer(_ picture: Int, polished: Bool) -> CVPixelBuffer {
            let k = picture % 14 < 8 ? picture % 14 : 14 - picture % 14
            if stream.cuts, (picture / 15) % 2 == 1 { return inverted[k] }
            return polished ? touched[k] : base[k]
        }
        // The stream: a clean 30 fps while the model loads, then the rough one.
        var feed: [Fed] = [], random = Lehmer(), picture = 0, left = 0
        for slot in 0..<(warmUp + seconds * 60) {
            let rough = slot >= warmUp
            var isNew = false
            if left == 0 { picture += 1; left = rough ? stream.hold(picture, &random) : 2; isNew = true }
            left -= 1
            if rough, stream.lost(slot, &random) { continue }
            feed.append(Fed(at: Double(slot) / 60 + (rough ? max(0, stream.late(slot - warmUp, &random)) : 0), slot: slot, picture: picture, polished: rough && stream.polished && !isNew))
        }
        feed.sort { $0.at < $1.at }
        let truth = Dictionary(feed.map { (UInt32(90_000 + $0.slot * 1500), $0.picture) }, uniquingKeysWith: { a, _ in a })
        let pictures = Set(feed.filter { $0.slot >= warmUp + 30 }.map(\.picture)).count

        let renderer = try MetalVideoRenderer()
        let settings = AppSettings.shared
        renderer.scaling = settings.scaling; renderer.upscaler = settings.upscaler; renderer.deband = settings.deband
        renderer.sharpness = settings.sharpness; renderer.edr = settings.edrExpansion; renderer.framePacing = settings.framePacing
        renderer.chromaUpsampling = settings.chromaUpsampling
        renderer.frameGeneration = .fast
        renderer.frameGenerationKeepsGPUAwake = settings.frameGenerationKeepAwake
        renderer.frameCounter.enabled = true
        let lock = NSLock()
        var shown: [(rtp: UInt32, generated: Bool, time: Double)] = []
        renderer.frameCounter.onShown = { rtp, generated, time in lock.lock(); shown.append((rtp, generated, time)); lock.unlock() }
        let window = await MainActor.run { () -> NSWindow in
            let frame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1728, height: 1117)
            let w = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            let v = MTKView(frame: NSRect(origin: .zero, size: frame.size))
            renderer.configure(v)
            w.contentView = v
            w.isReleasedWhenClosed = false
            w.orderFrontRegardless()
            return w
        }
        let start = Date(), startHost = CACurrentMediaTime()
        var counted: [Int] = []
        for (i, f) in feed.enumerated() {
            let wait = start.addingTimeInterval(f.at).timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(until: .now + .seconds(wait), clock: .continuous) }
            autoreleasepool {
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer(f.picture, polished: f.polished)), rotation: ._0, timeStampNs: Int64(f.slot) * 16_666_667)
                frame.timeStamp = Int32(90_000 + f.slot * 1500)
                renderer.renderFrame(frame)
            }
            if f.slot >= warmUp + 150, i % 60 == 0 { counted.append(renderer.frameCounter.reading(at: CACurrentMediaTime()).real) }
        }
        try await Task.sleep(for: .milliseconds(300))
        await MainActor.run { window.close() }
        renderer.frameCounter.onShown = nil

        // From half a second into the rough part, to its end.
        let from = startHost + Double(warmUp + 30) / 60, to = startHost + Double(warmUp + seconds * 60) / 60, span = to - from
        lock.lock(); let all = shown.filter { $0.time >= from && $0.time < to }.sorted { $0.time < $1.time }; lock.unlock()
        let generated = all.filter(\.generated).count
        let realPictures = Set(all.filter { !$0.generated }.compactMap { truth[$0.rtp] }).count
        let gaps = zip(all.dropFirst(), all).map { ($0.time - $1.time) * 1000 }
        let long = gaps.filter { $0 > 25 }.count, short = gaps.filter { $0 < 9 }.count
        let perSecond = Double(realPictures + generated) / span
        if ProcessInfo.processInfo.environment["ROUGH_TRACE"] != nil, let first = all.first {
            // Each frame's place on the display against its place in the stream, in ms; g marks a generated one.
            let base = first.time - Double(first.rtp) / 90_000
            print("rough trace: " + all.dropFirst(120).prefix(90).map { String(format: "%@%.0f", $0.generated ? "g" : "", ($0.time - Double($0.rtp) / 90_000 - base) * 1000) }.joined(separator: " "))
        }
        let label = stream.name.padding(toLength: 46, withPad: " ", startingAt: 0)
        print(String(format: "rough stream | %@ | game %5.1f fps | on the display: %5.1f of its pictures + %5.1f generated = %5.1f a second | gaps over 25 ms: %3d, under 9 ms: %3d, longest %3.0f ms | counter says real %@ | %@",
                     label, Double(pictures) / span, Double(realPictures) / span, Double(generated) / span, perSecond, long, short, gaps.max() ?? 0,
                     counted.map(String.init).joined(separator: " "), renderer.frameGenerationStatus))
        #expect(Double(realPictures) >= Double(pictures) * stream.expectReal, "\(realPictures) of the game's \(pictures) pictures reached the display")
        #expect(perSecond >= min(stream.expectShown, Double(pictures) / span * 2 - 2), "\(perSecond) frames a second on the display")
    }
    #endif

    @Test(.enabled(if: Host.runsTheModel, Host.noModel)) func whatAGeneratedFrameCosts() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        for (w, h, mode) in [(1920, 1080, FrameGeneration.fastest), (2560, 1440, .fastest), (1920, 1080, .fast), (1920, 1080, .balanced), (1920, 1080, .sharp), (2560, 1440, .fast), (2560, 1440, .balanced), (2560, 1440, .sharp)] {
            let frames = try (0..<4).map { try Self.frame(w, h, squareAt: w / 2 - 200 + $0 * 40) }
            var plan = try Self.generate(engine, frames[0], frames[1], mode).1
            var times: [Double] = []
            for i in 0..<30 {
                let t = CFAbsoluteTimeGetCurrent()
                plan = try Self.generate(engine, frames[i % 4], frames[(i + 1) % 4], mode).1
                times.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            times.sort()
            // And as a stream does it: one every thirtieth of a second, the GPU left alone in between.
            var paced: [Double] = []
            for i in 0..<30 {
                Thread.sleep(forTimeInterval: 0.025)
                let t = CFAbsoluteTimeGetCurrent()
                plan = try Self.generate(engine, frames[i % 4], frames[(i + 1) % 4], mode).1
                paced.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            paced.sort()
            print(String(format: "frame generation %dx%d %@ (%@): median %.1f ms, p95 %.1f ms; one every 30th of a second: median %.1f ms, p95 %.1f ms", w, h, mode.rawValue, plan.summary, times[15], times[28], paced[15], paced[28]))
        }
    }
    #endif
}
