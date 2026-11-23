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

    /// `previous` (the last analysed frame) adds motion; nil leaves it out.
    static func columns(_ luma: LumaImage, previous: LumaImage?, params p: SpatialFillParams) -> SpatialFillImportance {
        let w = luma.width, h = luma.height
        var grad = [Float](repeating: 0, count: w), motion = [Float](repeating: 0, count: w)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                // Sobel magnitude.
                let gx = (luma[x + 1, y - 1] + 2 * luma[x + 1, y] + luma[x + 1, y + 1]) - (luma[x - 1, y - 1] + 2 * luma[x - 1, y] + luma[x - 1, y + 1])
                let gy = (luma[x - 1, y + 1] + 2 * luma[x, y + 1] + luma[x + 1, y + 1]) - (luma[x - 1, y - 1] + 2 * luma[x, y - 1] + luma[x + 1, y - 1])
                grad[x] += (gx * gx + gy * gy).squareRoot()
            }
        }
        grad[0] = grad[1]; grad[w - 1] = grad[w - 2]
        if let prev = previous, prev.width == w, prev.height == h {
            for y in 0..<h { for x in 0..<w { motion[x] += abs(luma[x, y] - prev[x, y]) } }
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
    static let samples = 1024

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

    /// Stretch at each screen sample (see the file comment).
    static func profile(importance imp: SpatialFillImportance, expansion r: Double, params p: SpatialFillParams,
                        leftRigid: Double = 0, rightRigid: Double = 0) -> [Double] {
        // Keeping the middle true comes first: when the content's say makes that impossible, it gets less say
        // (half, then none) before the middle band is narrowed.
        for strength in [p.contentStrength, p.contentStrength / 2, 0] {
            var q = p
            q.contentStrength = strength
            if let s = profile(importance: imp, expansion: r, params: q, leftRigid: leftRigid, rightRigid: rightRigid, narrowing: strength == 0) {
                return s
            }
        }
        return [Double](repeating: r, count: samples)
    }

    private static func profile(importance imp: SpatialFillImportance, expansion r: Double, params p: SpatialFillParams,
                                leftRigid: Double, rightRigid: Double, narrowing: Bool) -> [Double]? {
        let m = samples
        let du = 1 / Double(m)
        // Content modulation per screen sample, looked up at the column a uniform stretch would show there and
        // smoothed over 6 % of the screen and kept within −15 %…+18 % so it can't make the stretch wiggle.
        let n = imp.content.count
        var mod = [Double](repeating: 1, count: m)
        if p.contentStrength > 0, n > 0 {
            for k in 0..<m {
                let c = Double(imp.content[min(Int((Double(k) + 0.5) / Double(m) * Double(n)), n - 1)])
                mod[k] = pow(1 / max(c, 0.1), p.contentStrength)
            }
            mod = gaussian(mod.map { min(max($0, 0.85), 1.18) }, sigma: 0.06 * Double(m))
        }
        // Rigid edge bands (HUD), in screen width: picture width / r at stretch 1.
        let leftW = min(max(leftRigid, 0), 0.45) / r, rightW = min(max(rightRigid, 0), 0.45) / r

        func shape(middle: Double, level: Double) -> (s: [Double], used: Double) {
            // Rigidness: 1 in the bands, 0 in the free zones, smoothstep ramps outside each band. A smoothstep's
            // steepest slope is 1.5 × its average, hence the width.
            let ramp = max(p.minRamp, 1.5 * (min(level, p.maxStretch) - 1) / (p.maxSlope * 100))
            func rigidness(_ d: Double) -> Double {   // d: distance outside the band (≤ 0 inside)
                if d <= 0 { return 1 }
                if d >= ramp { return 0 }
                let t = 1 - d / ramp
                return t * t * (3 - 2 * t)
            }
            var rigid = [Double](repeating: 0, count: m), modSum = 0.0, freeSum = 0.0
            for k in 0..<m {
                let u = (Double(k) + 0.5) * du
                var w = rigidness(abs(u - 0.5) - middle / 2)
                if leftW > 0 { w = max(w, rigidness(u - leftW)) }
                if rightW > 0 { w = max(w, rigidness((1 - u) - rightW)) }
                rigid[k] = w
                modSum += mod[k] * (1 - w); freeSum += 1 - w
            }
            let modMean = freeSum > 1e-9 ? modSum / freeSum : 1
            var s = [Double](repeating: 1, count: m)
            for k in 0..<m {
                let free = min(max(level * mod[k] / modMean, 1), p.maxStretch)
                s[k] = rigid[k] + (1 - rigid[k]) * free
            }
            // Lipschitz lower envelope (forward and backward pass): no two neighbouring samples differ by more
            // than the slope limit allows. It only lowers peaks, so the true-shape bands stay at 1.
            let step = p.maxSlope * 100 / Double(m)
            for k in 1..<m { s[k] = min(s[k], s[k - 1] + step) }
            for k in stride(from: m - 2, through: 0, by: -1) { s[k] = min(s[k], s[k + 1] + step) }
            let used = s.reduce(0) { $0 + du * r / $1 }
            return (s, used)
        }
        // The picture width used falls as the level rises; find the level that uses exactly all of it.
        func solve(middle: Double) -> [Double]? {
            // The level may pass the cap: columns above it are held at the cap, the rest keep rising.
            var lo = 1.0, hi = p.maxStretch * 1.5
            if shape(middle: middle, level: hi).used > 1 + 1e-4 { return nil }
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                if shape(middle: middle, level: mid).used > 1 { lo = mid } else { hi = mid }
            }
            return shape(middle: middle, level: hi).s
        }
        if let s = solve(middle: p.protectedScreen) { return s }
        guard narrowing else { return nil }
        // The sides can't take it all: narrow the middle band until they can.
        var lo = 0.0, hi = p.protectedScreen
        var best = solve(middle: 0)
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if let s = solve(middle: mid) { lo = mid; best = s } else { hi = mid }
        }
        // Not even with no band (the expansion exceeds what the stretch cap allows): uniform stretch.
        return best ?? [Double](repeating: r, count: m)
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
