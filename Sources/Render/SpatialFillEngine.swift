import Foundation

// Content-aware Spatial Fill: how busy each column of the picture is, and the 1D warp built from it.
//
// The warp is built in screen space. Rigid bands keep the picture's true shape (stretch 1): one in the middle,
// and in the HUD rows one at each screen edge where the HUD is (see `SpatialFillHUD`). Between them the
// picture is stretched at a common level, more over plain columns and less over busy ones. Smoothstep ramps
// join the two, and they are made wide enough that the stretch never changes faster than `maxSlope`. The level
// is solved for (by bisection) so the whole picture fits the screen exactly. When it would have to pass
// `maxStretch`, the middle band is made narrower instead.
//
// This follows the idea of content-aware 1D warps (scale-and-stretch, Wang, Tai, Sorkine & Lee, SIGGRAPH Asia
// 2008; streaming retargeting, Krähenbühl, Lang, Hornung & Gross, SIGGRAPH Asia 2009): keep the important
// parts at their true shape and put the stretch where it shows least, smoothly. It works with fixed shapes
// rather than a general optimisation so that the middle and the smoothness are guaranteed, not traded off.
//
// Foundation only, like SpatialFill.swift: the harness compiles both on their own.

/// A small greyscale picture (0…1), rows top to bottom: what the analysis works on.
struct LumaImage {
    var width: Int, height: Int
    var pixels: [Float]

    init(width: Int, height: Int, pixels: [Float]? = nil) {
        self.width = width; self.height = height
        self.pixels = pixels ?? [Float](repeating: 0, count: width * height)
    }

    @inline(__always) subscript(x: Int, y: Int) -> Float {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    /// Analysis size for a source: 256 wide, height by the aspect.
    static func analysisSize(sourceWidth: Int, sourceHeight: Int) -> (Int, Int) {
        (256, max(16, Int((256.0 * Double(sourceHeight) / Double(max(sourceWidth, 1))).rounded())))
    }
}

extension LumaImage {
    /// Rows become columns: vertical fill analyses the picture turned on its side, so the same column machinery
    /// (importance, warp, HUD at the "side" edges) works along the height.
    func transposed() -> LumaImage {
        var out = LumaImage(width: height, height: width)
        for y in 0..<height { for x in 0..<width { out.pixels[x * height + y] = pixels[y * width + x] } }
        return out
    }

    /// Sobel gradient magnitude per pixel (0 on the border), computed once per frame and shared by the column
    /// importance and the HUD detector.
    func sobelMagnitude() -> [Float] {
        let w = width, h = height
        var out = [Float](repeating: 0, count: w * h)
        guard w >= 3, h >= 3 else { return out }
        pixels.withUnsafeBufferPointer { p in
            out.withUnsafeMutableBufferPointer { o in
                for y in 1..<(h - 1) {
                    let r0 = (y - 1) * w, r1 = y * w, r2 = (y + 1) * w
                    for x in 1..<(w - 1) {
                        let gx = (p[r0 + x + 1] + 2 * p[r1 + x + 1] + p[r2 + x + 1]) - (p[r0 + x - 1] + 2 * p[r1 + x - 1] + p[r2 + x - 1])
                        let gy = (p[r2 + x - 1] + 2 * p[r2 + x] + p[r2 + x + 1]) - (p[r0 + x - 1] + 2 * p[r0 + x] + p[r0 + x + 1])
                        o[r1 + x] = (gx * gx + gy * gy).squareRoot()
                    }
                }
            }
        }
        return out
    }
}

extension RGBAImage {
    /// Box-filtered Rec. 709 luma at `width` × `height`.
    func luma(width w: Int, height h: Int) -> LumaImage {
        var out = LumaImage(width: w, height: h)
        let fx = Double(width) / Double(w), fy = Double(height) / Double(h)
        for y in 0..<h {
            let y0 = Int(Double(y) * fy), y1 = min(max(y0 + 1, Int(Double(y + 1) * fy)), height)
            for x in 0..<w {
                let x0 = Int(Double(x) * fx), x1 = min(max(x0 + 1, Int(Double(x + 1) * fx)), width)
                var sum = 0.0
                for yy in y0..<y1 { for xx in x0..<x1 {
                    let i = (yy * width + xx) * 4
                    sum += 0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])
                } }
                out[x, y] = Float(sum / Double((y1 - y0) * (x1 - x0)) / 255)
            }
        }
        return out
    }
}

/// Tuning of the content-aware warp. `SpatialFillStyle` holds the presets.
struct SpatialFillParams: Equatable {
    /// Number of source columns the content is measured in.
    var bins = 128
    /// Weights of edges/texture and of motion in a column's busyness.
    var gradientWeight: Float = 1
    var motionWeight: Float = 0.6
    /// Share of the screen width, centred, that keeps the picture's true shape (less at 32:9 when the sides
    /// would otherwise pass `maxStretch`).
    var protectedScreen: Double = 0.52
    /// Fastest change of stretch, per 1 % of the screen width; sets the width of the ramps.
    var maxSlope: Double = 0.14
    var minRamp: Double = 0.04
    /// How much the content varies the stretch at the sides: busy columns get less, plain ones more. 0 = none.
    var contentStrength: Double = 0.35
    /// Highest stretch anywhere.
    var maxStretch: Double = 3.2
}

/// Presets offered in Settings.
enum SpatialFillStyle: String, CaseIterable, Identifiable, Codable {
    case gentle, balanced, strong
    var id: String { rawValue }
    var label: String {
        switch self {
        case .gentle: "Gentle (spread the stretch)"
        case .balanced: "Balanced"
        case .strong: "Strong (keep the middle true)"
        }
    }
    var params: SpatialFillParams {
        var p = SpatialFillParams()
        switch self {
        case .gentle: p.protectedScreen = 0.3; p.maxStretch = 2.4; p.maxSlope = 0.08
        case .balanced: break
        case .strong: p.protectedScreen = 0.6; p.maxStretch = 3.6; p.maxSlope = 0.15
        }
        return p
    }
}

/// How busy each column of the picture is (edges, texture, motion), per bin, normalised to a mean of 1.
struct SpatialFillImportance: Equatable {
    var content: [Float]

    func mixed(with o: SpatialFillImportance, _ t: Float) -> SpatialFillImportance {
        SpatialFillImportance(content: zip(content, o.content).map { $0 + ($1 - $0) * t })
    }

    static func flat(bins: Int) -> SpatialFillImportance { SpatialFillImportance(content: [Float](repeating: 1, count: bins)) }

    /// `previous` (the last analysed frame) adds motion; nil leaves it out. `gradient`: the frame's
    /// `sobelMagnitude()` if already computed.
    static func columns(_ luma: LumaImage, previous: LumaImage?, params p: SpatialFillParams, gradient: [Float]? = nil) -> SpatialFillImportance {
        let w = luma.width, h = luma.height
        let sobel = gradient ?? luma.sobelMagnitude()
        var grad = [Float](repeating: 0, count: w), motion = [Float](repeating: 0, count: w)
        sobel.withUnsafeBufferPointer { g in
            for y in 1..<(h - 1) { let row = y * w; for x in 1..<(w - 1) { grad[x] += g[row + x] } }
        }
        grad[0] = grad[1]; grad[w - 1] = grad[w - 2]
        if let prev = previous, prev.width == w, prev.height == h {
            luma.pixels.withUnsafeBufferPointer { a in prev.pixels.withUnsafeBufferPointer { b in
                for y in 0..<h { let row = y * w; for x in 0..<w { motion[x] += abs(a[row + x] - b[row + x]) } }
            } }
        }
        func normalised(_ a: [Float]) -> [Float] {
            let mean = a.reduce(0, +) / Float(a.count)
            return mean > 1e-6 ? a.map { $0 / mean } : a.map { _ in 0 }
        }
        let g = normalised(grad), m = normalised(motion)
        let n = p.bins
        var raw = [Float](repeating: 0, count: n)
        for b in 0..<n {
            let x0 = b * w / n, x1 = max(x0 + 1, (b + 1) * w / n)
            var sum: Float = 0
            for x in x0..<x1 { sum += p.gradientWeight * g[x] + p.motionWeight * m[x] }
            raw[b] = sum / Float(x1 - x0)
        }
        let mean = raw.reduce(0, +) / Float(n)
        return mean > 1e-6 ? SpatialFillImportance(content: raw.map { $0 / mean }) : .flat(bins: n)
    }
}

enum SpatialFillWarpBuilder {
    /// Samples of the screen width the profile is built on.
    static let samples = 256

    /// The table for expansion `r`. `leftRigid` / `rightRigid`: picture widths (0…1) from the left / right edge
    /// that keep their true shape, anchored to the screen edge (HUD protection; 0 = none).
    static func lut(importance imp: SpatialFillImportance, expansion r: Double, params p: SpatialFillParams,
                    leftRigid: Double = 0, rightRigid: Double = 0) -> SpatialFillLUT {
        guard r > 1.001 else { return .identity }
        let s = profile(importance: imp, expansion: r, params: p, leftRigid: leftRigid, rightRigid: rightRigid)
        return lut(stretch: s, expansion: r)
    }

    /// One-shot content-aware table for a still frame (no history).
    static func lut(for luma: LumaImage, previous: LumaImage? = nil, expansion r: Double, params p: SpatialFillParams) -> SpatialFillLUT {
        lut(importance: SpatialFillImportance.columns(luma, previous: previous, params: p), expansion: r, params: p)
    }

    /// Stretch at each screen sample (see the file comment). First without the content: the middle band and the
    /// ramps that geometry and the slope limit allow. Then the content varies the sides within those ramps; if
    /// that can't fit, it gets half the say, then none.
    static func profile(importance imp: SpatialFillImportance, expansion r: Double, params p: SpatialFillParams,
                        leftRigid: Double = 0, rightRigid: Double = 0) -> [Double] {
        let m = samples
        let flat = [Double](repeating: 1, count: m)
        let leftW = min(max(leftRigid, 0), 0.45) / r, rightW = min(max(rightRigid, 0), 0.45) / r
        var solver = LevelSolver(m: m, expansion: r, params: p, leftW: leftW, rightW: rightW)
        // Geometry doesn't depend on the picture: solved once per layout and style, then reused frame after frame.
        let key = GeometryKey(expansion: r, params: p, leftW: leftW, rightW: rightW)
        let cached = geometryCache.lookup(key)
        let geo: Geometry? = cached ?? {
            // The widest middle band (up to the setting) whose sides can take the rest.
            var middle = p.protectedScreen
            if let ok = solver.solve(middle: middle, mod: flat) { return Geometry(s: ok.s, middle: middle, ramp: ok.ramp) }
            // Narrowing: with the widest ramp the cap allows (the level ends up at or near the cap here).
            let wide = solver.rampWidth(p.maxStretch)
            var lo = 0.0, hi = middle
            middle = 0
            guard solver.solve(middle: 0, mod: flat, ramp: wide) != nil else { return nil }
            for _ in 0..<9 {   // to 0.1 % of the screen
                let mid = (lo + hi) / 2
                if solver.solve(middle: mid, mod: flat, ramp: wide) != nil { lo = mid; middle = mid } else { hi = mid }
            }
            guard let ok = solver.solve(middle: middle, mod: flat) ?? solver.solve(middle: middle, mod: flat, ramp: wide) else { return nil }
            return Geometry(s: ok.s, middle: middle, ramp: ok.ramp)
        }()
        if cached == nil { geometryCache.store(key, geo) }
        guard let geometric = geo else { return [Double](repeating: r, count: m) }   // beyond the stretch cap everywhere
        let middle = geometric.middle
        // Content: the ramps keep the width geometry gave them.
        let n = imp.content.count
        guard p.contentStrength > 0, n > 0 else { return geometric.s }
        for strength in [p.contentStrength, p.contentStrength / 2] {
            var mod = [Double](repeating: 1, count: m)
            for k in 0..<m {
                let c = Double(imp.content[min(Int((Double(k) + 0.5) / Double(m) * Double(n)), n - 1)])
                mod[k] = min(max(pow(1 / max(c, 0.1), strength), 0.85), 1.18)
            }
            mod = gaussian(mod, sigma: 0.06 * Double(m))
            if let ok = solver.solve(middle: middle, mod: mod, ramp: geometric.ramp) { return ok.s }
        }
        return geometric.s
    }

    private struct GeometryKey: Equatable {
        var expansion: Double, params: SpatialFillParams, leftW: Double, rightW: Double
    }
    private struct Geometry { var s: [Double], middle: Double, ramp: Double }

    /// The last few geometries (layouts × styles × HUD extents), shared by every caller; any thread.
    private final class GeometryCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(GeometryKey, Geometry?)] = []
        func lookup(_ k: GeometryKey) -> Geometry?? {
            lock.lock(); defer { lock.unlock() }
            return entries.first { $0.0 == k }.map { $0.1 }
        }
        func store(_ k: GeometryKey, _ g: Geometry?) {
            lock.lock(); defer { lock.unlock() }
            entries.removeAll { $0.0 == k }
            entries.insert((k, g), at: 0)
            if entries.count > 8 { entries.removeLast() }
        }
    }
    private static let geometryCache = GeometryCache()

    /// Finds the side level at which the picture fits exactly. Buffers are kept between calls.
    private struct LevelSolver {
        let m: Int, r: Double, p: SpatialFillParams, leftW: Double, rightW: Double
        var rigid: [Double], s: [Double]

        init(m: Int, expansion: Double, params: SpatialFillParams, leftW: Double, rightW: Double) {
            self.m = m; r = expansion; p = params; self.leftW = leftW; self.rightW = rightW
            rigid = [Double](repeating: 0, count: m); s = [Double](repeating: 1, count: m)
        }

        /// Ramp width for a side level: a smoothstep's steepest slope is 1.5 × its average.
        func rampWidth(_ level: Double) -> Double { max(p.minRamp, 1.5 * (min(level, p.maxStretch) - 1) / (p.maxSlope * 100)) }

        /// With `ramp` nil the ramp width follows the level (a few rounds of fixed point); otherwise it is fixed.
        /// nil if even the highest level leaves picture over (the bands and ramps take too much of the screen).
        mutating func solve(middle: Double, mod: [Double], ramp fixedRamp: Double? = nil) -> (s: [Double], level: Double, ramp: Double)? {
            var ramp = fixedRamp ?? rampWidth(r)
            var result: (s: [Double], level: Double, ramp: Double)?
            for _ in 0..<(fixedRamp == nil ? 3 : 1) {
                guard let level = bisect(middle: middle, ramp: ramp, mod: mod) else { return nil }
                result = (s, level, ramp)
                if fixedRamp != nil { break }
                let next = rampWidth(level)
                if abs(next - ramp) < 1e-3 { break }
                ramp = next
            }
            if let res = result, fixedRamp == nil, abs(rampWidth(res.level) - res.ramp) > 1e-3 {
                // Settle on the ramp of the final level (the slope limit holds either way: see the envelope).
                guard let level = bisect(middle: middle, ramp: rampWidth(res.level), mod: mod) else { return res }
                return (s, level, rampWidth(res.level))
            }
            return result
        }

        private mutating func bisect(middle: Double, ramp: Double, mod: [Double]) -> Double? {
            let m = self.m, du = 1 / Double(m), r = self.r
            let cap = p.maxStretch, step = p.maxSlope * 100 / Double(m)
            let leftW = self.leftW, rightW = self.rightW
            var modSum = 0.0, freeSum = 0.0
            rigid.withUnsafeMutableBufferPointer { rg in
                mod.withUnsafeBufferPointer { md in
                    for k in 0..<m {
                        let u = (Double(k) + 0.5) * du
                        // Rigidness: 1 in a band, smoothstep down to 0 over `ramp` outside it.
                        @inline(__always) func rigidness(_ d: Double) -> Double {
                            if d <= 0 { return 1 }
                            if d >= ramp { return 0 }
                            let t = 1 - d / ramp
                            return t * t * (3 - 2 * t)
                        }
                        var v = middle > 0.01 ? rigidness(abs(u - 0.5) - middle / 2) : 0   // a band of no width is no band
                        if leftW > 0 { v = max(v, rigidness(u - leftW)) }
                        if rightW > 0 { v = max(v, rigidness((1 - u) - rightW)) }
                        rg[k] = v
                        modSum += md[k] * (1 - v); freeSum += 1 - v
                    }
                }
            }
            let modMean = freeSum > 1e-9 ? modSum / freeSum : 1
            let rigidCopy = rigid
            // Picture width used at a level (falls as the level rises), leaving the profile in `out`.
            func used(_ level: Double, _ out: UnsafeMutableBufferPointer<Double>) -> Double {
                rigidCopy.withUnsafeBufferPointer { rg in
                    mod.withUnsafeBufferPointer { md in
                        let scale = level / modMean
                        for k in 0..<m {
                            let free = min(max(scale * md[k], 1), cap)
                            out[k] = rg[k] + (1 - rg[k]) * free
                        }
                    }
                }
                // Lipschitz lower envelope (forward and backward pass): no two neighbouring samples differ by more
                // than the slope limit allows. It only lowers peaks, so the true-shape bands stay at 1.
                for k in 1..<m { out[k] = min(out[k], out[k - 1] + step) }
                for k in stride(from: m - 2, through: 0, by: -1) { out[k] = min(out[k], out[k + 1] + step) }
                var total = 0.0
                for k in 0..<m { total += 1 / out[k] }
                return total * du * r
            }
            // The level may pass the cap: columns above it are held at the cap, the rest keep rising.
            return s.withUnsafeMutableBufferPointer { out -> Double? in
                var lo = 1.0, hi = cap * 1.5
                if used(hi, out) > 1 + 1e-4 { return nil }
                for _ in 0..<20 {
                    let mid = (lo + hi) / 2
                    if used(mid, out) > 1 { lo = mid } else { hi = mid }
                }
                _ = used(hi, out)   // leave the profile at the answer
                return hi
            }
        }
    }

    /// Table from a stretch profile: picture position = ∫ r / s du, scaled to end at exactly 1.
    static func lut(stretch s: [Double], expansion r: Double) -> SpatialFillLUT {
        let m = s.count
        var x = [Double](repeating: 0, count: m + 1)
        for k in 0..<m { x[k + 1] = x[k] + r / s[k] / Double(m) }
        let scale = 1 / x[m]
        let count = SpatialFillLUT.nodeCount
        var nodes = [Float](repeating: 0, count: count)
        for j in 0..<count {
            let t = Double(j) / Double(count - 1) * Double(m)
            let k = min(Int(t), m - 1)
            nodes[j] = Float((x[k] + (x[k + 1] - x[k]) * (t - Double(k))) * scale)
        }
        nodes[0] = 0; nodes[count - 1] = 1
        return SpatialFillLUT(nodes: nodes)
    }

    static func gaussian(_ a: [Double], sigma: Double) -> [Double] {
        let rad = Int(ceil(sigma * 3)), n = a.count
        let kernel = (-rad...rad).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        return (0..<n).map { i in
            var sum = 0.0, ws = 0.0
            for (o, w) in zip(-rad...rad, kernel) { sum += a[min(max(i + o, 0), n - 1)] * w; ws += w }
            return sum / ws
        }
    }
}
