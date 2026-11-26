import Foundation
import Testing
@testable import iGreenLight

/// Spatial Fill's generated bars from one run of the network to the next (`GeneratedBarsSmoother`): steadier on
/// a still shot, and nothing of the old bars once the picture beside them has changed. No network here: the
/// "paint" is made up, different on every run as the network's is.
struct SpatialFillGeneratedSmoothingTests {
    static let r = 256
    static let wide = GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false)

    struct Noise {
        var state: UInt64
        mutating func next(_ amplitude: Double) -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 40) / Double(1 << 24) * 2 - 1) * amplitude
        }
    }

    /// Is the centre of pixel `i` along the filled axis of tile `k` in the picture?
    static func known(_ layout: GeneratedBarsLayout, tile k: Int, _ i: Int) -> Bool {
        (0.0...1.0).contains(layout.position(tile: k, t: (Double(i) + 0.5) / Double(r)))
    }

    /// The tiles as the network is given them and as it returns them. `picture` and `paint` give a grey level for
    /// tile coordinates x, y; `noise` is added to the picture (what compression leaves) and `shimmer` to the paint.
    static func run(_ layout: GeneratedBarsLayout, seed: UInt64, noise: Double = 1.5, shimmer: Double = 20,
                    picture: (Int, Int) -> Double, paint: (Int, Int) -> Double = { x, y in 90 + Double((x / 16 + y / 16) % 2) * 40 })
        -> (input: [UInt8], filled: [UInt8]) {
        let r = Self.r
        var input = [UInt8](repeating: 0, count: layout.tiles * r * r * 4), filled = input
        var rng = Noise(state: seed &* 2654435761 &+ 99)
        func byte(_ v: Double) -> UInt8 { UInt8(min(max(v.rounded(), 0), 255)) }
        for k in 0..<layout.tiles {
            for y in 0..<r {
                for x in 0..<r {
                    let o = (k * r * r + y * r + x) * 4
                    if known(layout, tile: k, layout.vertical ? y : x) {
                        let v = picture(x, y)
                        // A little colour, so that the channels differ.
                        let px = [byte(v + rng.next(noise)), byte(v * 0.9 + rng.next(noise)), byte(v * 0.8 + rng.next(noise)), 255]
                        for c in 0..<4 { input[o + c] = px[c]; filled[o + c] = px[c] }
                    } else {
                        let v = paint(x, y) + rng.next(shimmer)
                        for c in 0..<3 { filled[o + c] = byte(v) }
                        filled[o + 3] = 255
                    }
                }
            }
        }
        return (input, filled)
    }

    static func meadow(_ x: Int, _ y: Int) -> Double { 60 + Double(x) * 0.4 + Double((x / 32 + y / 32) % 2) * 30 }
    static func cave(_ x: Int, _ y: Int) -> Double { 200 - Double(y) * 0.5 + Double((x / 24) % 2) * 25 }

    /// Mean absolute difference over the bar pixels of tile 0 (all of them, or those `where` says).
    static func barDifference(_ a: [UInt8], _ b: [UInt8], _ layout: GeneratedBarsLayout, where include: (Int, Int) -> Bool = { _, _ in true }) -> Double {
        var sum = 0, count = 0
        for y in 0..<r { for x in 0..<r where !known(layout, tile: 0, layout.vertical ? y : x) && include(x, y) {
            let o = (y * r + x) * 4
            for c in 0..<3 { sum += abs(Int(a[o + c]) - Int(b[o + c])); count += 1 }
        } }
        return Double(sum) / Double(max(count, 1))
    }

    @Test(arguments: [GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false),
                      GeneratedBarsLayout(expansion: 2, sourceAspect: 16.0 / 9, vertical: false, tiles: 2),
                      GeneratedBarsLayout(expansion: 1.15, sourceAspect: 16.0 / 9, vertical: true),
                      GeneratedBarsLayout(expansion: 1.15, sourceAspect: 16.0 / 9, vertical: true, tiles: 2)])
    func aStillShotIsSteadierAndThePictureIsLeftAlone(layout: GeneratedBarsLayout) {
        let smoother = GeneratedBarsSmoother()
        var before: (plain: [UInt8], smooth: [UInt8])?
        var plainChange = 0.0, smoothChange = 0.0
        for i in 0..<12 {
            let (input, filled) = Self.run(layout, seed: UInt64(i), picture: Self.meadow)
            var smoothed = filled
            smoother.smooth(input: input, filled: &smoothed, layout: layout, resolution: Self.r)
            if i == 0 { #expect(smoothed == filled, "the first result is taken as it is") }
            // Every known pixel is the new frame's, and alpha is untouched.
            var same = true
            for o in stride(from: 0, to: input.count, by: 4) where input[o + 3] == 255 || smoothed[o + 3] != 255 {
                if smoothed[o] != filled[o] || smoothed[o + 1] != filled[o + 1] || smoothed[o + 2] != filled[o + 2] || smoothed[o + 3] != 255 { same = false }
            }
            #expect(same)
            if let b = before, i >= 2 {
                plainChange += Self.barDifference(filled, b.plain, layout)
                smoothChange += Self.barDifference(smoothed, b.smooth, layout)
            }
            before = (filled, smoothed)
        }
        #expect(smoother.lastKeep > 0.8, "kept \(smoother.lastKeep)")
        #expect(plainChange > 50)
        #expect(smoothChange < plainChange * 0.3, "smoothed \(smoothChange) against \(plainChange)")
    }

    @Test func aCutPassesThroughUntouched() {
        let layout = Self.wide, smoother = GeneratedBarsSmoother()
        for i in 0..<6 {
            var (input, filled) = Self.run(layout, seed: UInt64(i), picture: Self.meadow)
            smoother.smooth(input: input, filled: &filled, layout: layout, resolution: Self.r)
            _ = input.count
        }
        #expect(smoother.lastKeep > 0.8)
        let (input, filled) = Self.run(layout, seed: 50, picture: Self.cave, paint: { _, _ in 220 })
        var smoothed = filled
        smoother.smooth(input: input, filled: &smoothed, layout: layout, resolution: Self.r)
        #expect(smoothed == filled)
        #expect(smoother.lastKeep == 0)
        // And the shot after the cut starts being smoothed from its own first frame, not from the old shot.
        let (input2, filled2) = Self.run(layout, seed: 51, picture: Self.cave, paint: { _, _ in 220 })
        var smoothed2 = filled2
        smoother.smooth(input: input2, filled: &smoothed2, layout: layout, resolution: Self.r)
        #expect(smoother.lastKeep > 0.8)
        #expect(Self.barDifference(smoothed2, filled, layout) < Self.barDifference(filled2, filled, layout) * 0.5)
    }

    @Test func aChangeOfLayoutResets() {
        let smoother = GeneratedBarsSmoother()
        let layouts = [Self.wide,
                       GeneratedBarsLayout(expansion: 21.0 / 16, sourceAspect: 16.0 / 9, vertical: false, tiles: 2),   // another number of tiles
                       GeneratedBarsLayout(expansion: 1.34, sourceAspect: 16.0 / 9, vertical: false, tiles: 2),         // another screen
                       GeneratedBarsLayout(expansion: 1.15, sourceAspect: 16.0 / 9, vertical: true, tiles: 2)]
        for layout in layouts {
            for i in 0..<4 {
                // The same flat picture and paint whatever the layout: only the layout says "start again".
                let (input, filled) = Self.run(layout, seed: UInt64(i), picture: { _, _ in 120 }, paint: { _, _ in 120 })
                var smoothed = filled
                smoother.smooth(input: input, filled: &smoothed, layout: layout, resolution: Self.r)
                if i == 0 {
                    #expect(smoothed == filled)
                    #expect(smoother.lastKeep == 0)
                } else {
                    #expect(smoothed != filled)
                }
            }
        }
        // `reset` does the same.
        smoother.reset()
        let (input, filled) = Self.run(layouts[3], seed: 9, picture: { _, _ in 120 }, paint: { _, _ in 120 })
        var smoothed = filled
        smoother.smooth(input: input, filled: &smoothed, layout: layouts[3], resolution: Self.r)
        #expect(smoothed == filled)
    }

    @Test func aChangeBesideOneBarResetsOnlyTheLinesNextToIt() {
        let layout = Self.wide, smoother = GeneratedBarsSmoother(), r = Self.r
        for i in 0..<6 {
            var (input, filled) = Self.run(layout, seed: UInt64(i), picture: Self.meadow)
            smoother.smooth(input: input, filled: &filled, layout: layout, resolution: r)
            _ = input.count
        }
        // Something small and bright appears beside the left bar, in rows 120..<136.
        let (input, filled) = Self.run(layout, seed: 7, picture: { x, y in (40..<56).contains(x) && (120..<136).contains(y) ? 250 : Self.meadow(x, y) })
        var smoothed = filled
        smoother.smooth(input: input, filled: &smoothed, layout: layout, resolution: r)
        // Those lines of the left bar are the network's new picture exactly...
        #expect(Self.barDifference(smoothed, filled, layout) { x, y in x < r / 2 && (120..<136).contains(y) } == 0)
        // ...while the rest of it, away from the change, and the whole right bar are still held.
        #expect(Self.barDifference(smoothed, filled, layout) { x, y in x < r / 2 && (y < 64 || y >= 192) } > 5)
        #expect(Self.barDifference(smoothed, filled, layout) { x, _ in x > r / 2 } > 5)
    }

    /// A slow drift never passes for stillness: the comparison is with what the shown bars were painted from,
    /// so the lag stays within what counts as "moved" however small each step is, and with runs skipped.
    @Test(arguments: [1, 3]) func aSlowDriftIsFollowed(step: Int) {
        let layout = Self.wide, smoother = GeneratedBarsSmoother()
        var worst = 0.0
        for i in stride(from: 0, to: 60, by: step) {
            // The whole shot brightens by 0.4 of a step per frame, and the paint with it.
            let level = 60 + Double(i) * 0.4
            let (input, filled) = Self.run(layout, seed: UInt64(i), shimmer: 0, picture: { _, _ in level }, paint: { _, _ in level })
            var smoothed = filled
            smoother.smooth(input: input, filled: &smoothed, layout: layout, resolution: Self.r)
            worst = max(worst, Self.barDifference(smoothed, filled, layout))
        }
        #expect(worst <= Double(smoother.smoothing.moved), "the bars were \(worst) steps behind")
    }
}
