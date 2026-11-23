import Foundation

// Spatial Fill over time: the warp a content-aware table gives for one frame jumps around with the content,
// and a warp that moves is far more visible than one that is a little off. The tracker keeps it still:
//
// - importance is averaged over about half a second, so a passing object doesn't bend the picture;
// - the table shown moves towards the one the averaged importance gives along a straight line between the two
//   (which keeps it monotone), at most `maxSpeed` of the picture's width per second, and not at all while the
//   difference is below `deadband` (compression noise on a still shot must not make it wobble);
// - a scene cut (a large, sudden change of the whole picture) starts the new scene's table from scratch and
//   cross-fades to it in `cutFade` seconds instead of creeping over to it, as Krähenbühl et al. (2009) treat
//   cuts as boundaries of temporal coherence.
//
// Foundation only: the harness compiles it too.

struct SpatialFillTemporalParams: Equatable {
    /// Time constant of the importance average and of the table's approach to its target (s).
    var importanceTau = 0.5
    var followTau = 0.35
    /// Fastest the table may move, share of the picture width per second.
    var maxSpeed = 0.06
    /// Hysteresis: the table starts moving when it is this far from its target (share of the picture width)
    /// and stops again once it is within `settle`, so compression noise on a still shot can't make it wobble.
    var deadband = 0.0015
    var settle = 0.0003
    /// Cross-fade at a cut (s).
    var cutFade = 0.25
    /// A cut: mean absolute luma difference above `cutDifference` and `cutRatio` times its recent average (a fast
    /// camera move is busy all the time, a cut is a spike), and the histogram (16 bins, L1, 0…2) changes by more
    /// than `cutHistogram` (a camera move keeps the colours; a cut changes them).
    var cutDifference: Float = 0.05
    var cutRatio: Float = 4
    var cutHistogram: Float = 0.2
    /// …or, with similar colours, a much larger spike (a new scene in the same palette). The first frame of a
    /// sudden whip-pan can pass this too; it then costs a short cross-fade, nothing worse.
    var cutStrongDifference: Float = 0.08
    var cutStrongRatio: Float = 6
}

final class SpatialFillTracker {
    private(set) var params: SpatialFillParams
    var temporal: SpatialFillTemporalParams

    private var previous: LumaImage?
    private var previousHistogram: [Float]?
    private var importance: SpatialFillImportance?
    private var shown: SpatialFillLUT?
    private var lastTime: Double?
    private var expansion: Double = 1
    private var fade: (from: SpatialFillLUT, start: Double)?
    private var recentDifference: Float?
    private var following = false
    /// The table being shown, and what happened to it in the last update (for the stats overlay and tests).
    private(set) var lut: SpatialFillLUT = .identity
    private(set) var lastWasCut = false
    private(set) var cuts = 0

    init(params: SpatialFillParams = SpatialFillStyle.balanced.params, temporal: SpatialFillTemporalParams = SpatialFillTemporalParams()) {
        self.params = params
        self.temporal = temporal
    }

    /// New style: start over from the next frame (a deliberate change may jump).
    func setParams(_ p: SpatialFillParams) {
        guard p != params else { return }
        params = p
        reset()
    }

    func reset() {
        previous = nil; previousHistogram = nil; importance = nil; shown = nil; lastTime = nil; fade = nil
        recentDifference = nil; following = false
    }

    /// One analysed frame at time `t` (seconds, any clock that moves forward). Returns the table to show.
    @discardableResult
    func update(luma: LumaImage, at t: Double, expansion r: Double) -> SpatialFillLUT {
        let hist = Self.histogram(luma)
        let dt = lastTime.map { min(max(t - $0, 0), 0.25) } ?? 0
        lastTime = t
        if abs(r - expansion) > 1e-3 { expansion = r; reset(); lastTime = t }   // window resized: start over

        var cut = false
        if let prev = previous, let ph = previousHistogram, prev.width == luma.width, prev.height == luma.height {
            var diff: Float = 0
            for i in 0..<luma.pixels.count { diff += abs(luma.pixels[i] - prev.pixels[i]) }
            diff /= Float(luma.pixels.count)
            let hd = zip(hist, ph).reduce(Float(0)) { $0 + abs($1.0 - $1.1) }
            let recent = recentDifference ?? diff
            cut = (diff > temporal.cutDifference && diff > temporal.cutRatio * recent && hd > temporal.cutHistogram)
                || (diff > temporal.cutStrongDifference && diff > temporal.cutStrongRatio * recent)
            // The cut itself doesn't count towards "recent".
            if !cut { recentDifference = recent + (diff - recent) * Float(1 - exp(-max(dt, 1.0 / 120) / 0.5)) }
        }
        let current = SpatialFillImportance.columns(luma, previous: cut ? nil : previous, params: params)
        if cut || importance == nil {
            importance = current
        } else if let imp = importance {
            importance = imp.mixed(with: current, Float(1 - exp(-dt / temporal.importanceTau)))
        }
        previous = luma; previousHistogram = hist
        let target = SpatialFillWarpBuilder.lut(importance: importance!, expansion: r, params: params)
        lastWasCut = cut
        guard let shownNow = shown else {
            shown = target; lut = target
            return target
        }
        if cut {
            cuts += 1
            fade = (lut, t)
            shown = target
        } else {
            shown = Self.follow(shownNow, target, dt: dt, params: temporal, following: &following)
        }
        if let f = fade {
            let x = min(max((t - f.start) / temporal.cutFade, 0), 1)
            let k = Float(x * x * (3 - 2 * x))
            lut = SpatialFillLUT(nodes: zip(f.from.nodes, shown!.nodes).map { $0 + ($1 - $0) * k })
            if x >= 1 { fade = nil }
        } else {
            lut = shown!
        }
        return lut
    }

    /// Moves `from` towards `to` by one step: exponential approach, capped speed, with the dead band's
    /// hysteresis in `following`. The step is the same fraction of the difference for every node, so the
    /// result stays monotone.
    static func follow(_ from: SpatialFillLUT, _ to: SpatialFillLUT, dt: Double, params p: SpatialFillTemporalParams,
                       following: inout Bool) -> SpatialFillLUT {
        var maxDiff: Float = 0
        for (a, b) in zip(from.nodes, to.nodes) { maxDiff = max(maxDiff, abs(b - a)) }
        if Double(maxDiff) > p.deadband { following = true }
        if Double(maxDiff) < p.settle { following = false }
        guard following, dt > 0, maxDiff > 0 else { return from }
        var k = 1 - exp(-dt / p.followTau)
        k = min(k, p.maxSpeed * dt / Double(maxDiff))
        let kf = Float(k)
        return SpatialFillLUT(nodes: zip(from.nodes, to.nodes).map { $0 + ($1 - $0) * kf })
    }

    static func histogram(_ l: LumaImage) -> [Float] {
        var h = [Float](repeating: 0, count: 16)
        for v in l.pixels { h[min(max(Int(v * 16), 0), 15)] += 1 }   // luma outside 0…1 (EDR) goes to the end bins
        let n = Float(l.pixels.count)
        return h.map { $0 / n }
    }
}
