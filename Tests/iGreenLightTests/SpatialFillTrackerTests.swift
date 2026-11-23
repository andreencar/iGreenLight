import Foundation
import Testing
@testable import iGreenLight

/// The warp over time (`SpatialFillTracker`).
@Suite struct SpatialFillTrackerTests {
    static let r = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 2560.0 / 1080)

    /// 256×144: grey with a fine checker in `busy` (share of the width), plus ±`noise` per pixel.
    static func frame(busy: ClosedRange<Double>, level: Float = 0.5, noise: Float = 0, seed: Int = 0) -> LumaImage {
        var l = LumaImage(width: 256, height: 144)
        var state = UInt64(seed + 1) &* 0x9E3779B97F4A7C15
        for y in 0..<144 { for x in 0..<256 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let n = (Float(state >> 40) / Float(1 << 24) - 0.5) * 2 * noise
            let u = Double(x) / 256
            l[x, y] = (busy.contains(u) ? ((x / 2 + y / 2) % 2 == 0 ? level + 0.4 : level - 0.4) : level) + n
        } }
        return l
    }

    static func maxStep(_ a: SpatialFillLUT, _ b: SpatialFillLUT) -> Float { zip(a.nodes, b.nodes).map { abs($0 - $1) }.max() ?? 0 }

    @Test func aStillShotWithNoiseDoesNotMove() {
        let t = SpatialFillTracker(params: SpatialFillStyle.gentle.params)
        var last: SpatialFillLUT?
        for i in 0..<120 {
            let lut = t.update(luma: Self.frame(busy: 0...0.3, noise: 0.015, seed: i), at: Double(i) / 60, expansion: Self.r)
            if let last, i > 30 { #expect(Self.maxStep(last, lut) < 0.5 / 1920, "frame \(i)") }
            last = lut
        }
        #expect(t.cuts == 0)
    }

    @Test func aCutIsDetectedAndCrossFaded() {
        let t = SpatialFillTracker(params: SpatialFillStyle.gentle.params)
        for i in 0..<60 { t.update(luma: Self.frame(busy: 0...0.3), at: Double(i) / 60, expansion: Self.r) }
        let before = t.lut
        var steps: [Float] = [], last = before
        for i in 60..<120 {
            let lut = t.update(luma: Self.frame(busy: 0.7...1, level: 0.3), at: Double(i) / 60, expansion: Self.r)
            if i == 60 { #expect(t.lastWasCut) }
            steps.append(Self.maxStep(last, lut)); last = lut
        }
        #expect(t.cuts == 1)
        let total = Self.maxStep(before, last)
        #expect(total > 20 / 1920, "the new scene needs a different table: \(total * 1920) px")
        #expect((steps.max() ?? 0) <= 0.2 * total, "spread over the fade, no snap")
        // The fade is over within 0.3 s: the table no longer moves after it.
        #expect(steps.suffix(30).allSatisfy { $0 < 0.5 / 1920 })
    }

    @Test func slowChangesAreFollowedAtACappedSpeed() {
        var p = SpatialFillTemporalParams()
        p.maxSpeed = 0.06
        let t = SpatialFillTracker(params: SpatialFillStyle.gentle.params, temporal: p)
        for i in 0..<30 { t.update(luma: Self.frame(busy: 0...0.3), at: Double(i) / 60, expansion: Self.r) }
        var last = t.lut
        // The busy part moves across, a little each frame: no cut, and the table never outruns the cap.
        for i in 30..<240 {
            let a = Double(i - 30) / 210 * 0.7
            let lut = t.update(luma: Self.frame(busy: a...(a + 0.3)), at: Double(i) / 60, expansion: Self.r)
            #expect(Self.maxStep(last, lut) <= Float(0.06 / 60) + 1e-6)
            last = lut
        }
        #expect(t.cuts == 0)
    }

    @Test func followingKeepsTheTableMonotone() {
        var following = false
        let a = PanoramicWarp(expansion: Self.r).lut, b = SpatialFillLUT.identity
        let out = SpatialFillTracker.follow(a, b, dt: 1.0 / 60, params: SpatialFillTemporalParams(), following: &following)
        #expect(following)
        for i in 1..<out.nodes.count { #expect(out.nodes[i] > out.nodes[i - 1]) }
    }

    @Test func aResizeStartsOver() {
        let t = SpatialFillTracker()
        t.update(luma: Self.frame(busy: 0...0.3), at: 0, expansion: Self.r)
        let lut = t.update(luma: Self.frame(busy: 0...0.3), at: 1.0 / 60, expansion: 2)
        #expect(lut == SpatialFillWarpBuilder.lut(importance: SpatialFillImportance.columns(Self.frame(busy: 0...0.3), previous: nil, params: t.params), expansion: 2, params: t.params))
    }
}
