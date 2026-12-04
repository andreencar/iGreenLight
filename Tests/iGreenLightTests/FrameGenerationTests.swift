import Foundation
import CoreVideo
import CoreGraphics
import ImageIO
import Metal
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

    @Test func balancedGeneratesA1440pPictureAt1080p() throws {
        let big = try #require(FrameGenPlan(width: 2560, height: 1440, mode: .balanced))
        #expect(big.tiles == FrameGenPlan(width: 2560, height: 1440, mode: .sharp)?.tiles)
        #expect(big.tileWidth == 1024 && big.tileHeight == 576)
        // A 1080p picture already fits those tiles: the same as Sharp.
        #expect(FrameGenPlan(width: 1920, height: 1080, mode: .balanced)?.tileWidth == FrameGenPlan(width: 1920, height: 1080, mode: .sharp)?.tileWidth)
        #expect(FrameGenPlan(width: 1920, height: 1080, mode: .balanced)?.unscaled == true)
    }

    // MARK: When to generate

    @Test func onlyASteady30FpsPictureIsGeneratedFor() {
        var cadence = FrameCadence()
        var rtp: UInt32 = 0xFFFF_F000   // across the 32-bit wrap
        var answers: [Bool] = []
        for _ in 0..<8 { answers.append(cadence.newPicture(rtp: rtp)); rtp &+= 3000 }
        #expect(answers == [false, false, false, false, true, true, true, true])
        #expect(abs(cadence.interval - 1.0 / 30) < 1e-6)
        // A 60 fps step ends it at once, and it takes a run of good steps to start again.
        rtp &-= 1500
        answers = [cadence.newPicture(rtp: rtp)]
        for _ in 0..<4 { rtp &+= 3000; answers.append(cadence.newPicture(rtp: rtp)) }
        #expect(answers == [false, false, false, false, true])
        // So does a stutter: a picture that stayed for three frames instead of two.
        rtp &+= 4500
        let afterStutter = cadence.newPicture(rtp: rtp)
        #expect(!afterStutter)
    }

    @Test func aRepeatedPictureAndACutAreToldApart() throws {
        let a = try Self.frame(1280, 720, squareAt: 300)
        let again = try Self.frame(1280, 720, squareAt: 300)
        let moved = try Self.frame(1280, 720, squareAt: 364)
        let other = try Self.frame(1280, 720, squareAt: 300, inverted: true)
        let sa = try #require(FrameSignature(a))
        #expect(try #require(FrameSignature(again)).difference(from: sa).isRepeat)
        let d = try #require(FrameSignature(moved)).difference(from: sa)
        #expect(!d.isRepeat && !d.isCut)
        #expect(try #require(FrameSignature(other)).difference(from: sa).isCut)
        // A touch-up of a code or two is still the same picture.
        var touched = sa
        for i in stride(from: 0, to: touched.samples.count, by: 3) { touched.samples[i] = UInt8(clamping: Int(touched.samples[i]) + 2) }
        #expect(touched.difference(from: sa).isRepeat)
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
    @Test(arguments: [(1920, 1080, FrameGeneration.fast), (1920, 1080, .sharp), (2560, 1440, .fast), (2560, 1440, .balanced), (2560, 1440, .sharp), (1280, 720, .sharp)])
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
    @Test(arguments: [(1920, 1080, FrameGeneration.fast, 2.5), (1920, 1080, .sharp, 1.0), (2560, 1440, .sharp, 2.0)])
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
        let device = try #require(MTLCreateSystemDefaultDevice())
        let lock = NSLock()
        var seen: [FrameGenerator.Output] = []
        let generator = FrameGenerator(device: device) { out in lock.lock(); seen.append(out); lock.unlock() }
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
            generator.push(frame, rtp: UInt32(90_000 + i * 1500), at: CACurrentMediaTime())
            let next = start.addingTimeInterval(Double(i + 1) / 60)
            Thread.sleep(until: next)
        }
        Thread.sleep(forTimeInterval: 0.1)
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    @Test func a30FpsGameInA60FpsStreamGetsAGeneratedFrameBetweenEveryTwoPictures() throws {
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
    @Test func whatAGeneratedFrameCosts() throws {
        guard #available(macOS 26.0, iOS 26.0, *) else { return }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let engine = try #require(FrameInterpolationEngine(device: device))
        for (w, h, mode) in [(1920, 1080, FrameGeneration.fast), (1920, 1080, .sharp), (2560, 1440, .fast), (2560, 1440, .balanced), (2560, 1440, .sharp)] {
            let frames = try (0..<4).map { try Self.frame(w, h, squareAt: w / 2 - 200 + $0 * 40) }
            var plan = try Self.generate(engine, frames[0], frames[1], mode).1
            var times: [Double] = []
            for i in 0..<30 {
                let t = CFAbsoluteTimeGetCurrent()
                plan = try Self.generate(engine, frames[i % 4], frames[(i + 1) % 4], mode).1
                times.append((CFAbsoluteTimeGetCurrent() - t) * 1000)
            }
            times.sort()
            print(String(format: "frame generation %dx%d %@ (%@): median %.1f ms, p95 %.1f ms", w, h, mode.rawValue, plan.summary, times[15], times[28]))
        }
    }
    #endif
}
