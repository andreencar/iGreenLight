import Foundation
import Testing
@testable import iGreenLight

/// The content-aware warp (`SpatialFillEngine.swift`).
@Suite struct SpatialFillEngineTests {
    static let r21 = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 2560.0 / 1080)
    static let r32 = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 32.0 / 9)

    /// A 256×144 luma picture: `busy` columns (0…1 of the width) carry a fine checker, the rest is flat grey.
    static func picture(busy: ClosedRange<Double>? = nil) -> LumaImage {
        var l = LumaImage(width: 256, height: 144)
        for y in 0..<144 { for x in 0..<256 {
            let u = Double(x) / 256
            l[x, y] = busy.map { $0.contains(u) } == true ? ((x / 2 + y / 2) % 2 == 0 ? 0.9 : 0.1) : 0.5
        } }
        return l
    }

    func check(_ lut: SpatialFillLUT, expansion r: Double, params p: SpatialFillParams) {
        #expect(lut.nodes.first == 0 && abs(lut.nodes.last! - 1) < 1e-6, "the whole picture is shown")
        for i in 1..<lut.nodes.count { #expect(lut.nodes[i] > lut.nodes[i - 1], "monotone at \(i)") }
        let m = SpatialFillReference.metrics(lut: lut, expansion: r)
        #expect(m.maxStretchSlope <= p.maxSlope + 0.005, "ramps within the slope limit: \(m.maxStretchSlope)")
        #expect(m.maxStretch <= p.maxStretch + 0.01)
        #expect(abs(m.middleStretch - 1) < 0.01, "true shape in the middle: \(m.middleStretch)")
    }

    @Test func at21by9TheMiddleHalfKeepsItsShape() {
        let p = SpatialFillStyle.balanced.params
        let lut = SpatialFillWarpBuilder.lut(for: Self.picture(), expansion: Self.r21, params: p)
        check(lut, expansion: Self.r21, params: p)
        let m = SpatialFillReference.metrics(lut: lut, expansion: Self.r21)
        #expect(m.centreStretch <= 1.05 && m.centreMinStretch >= 0.95, "\(m.centreMinStretch)…\(m.centreStretch)")
    }

    @Test func at32by9TheTrueShapeBandNarrowsButHolds() {
        let p = SpatialFillStyle.balanced.params
        let lut = SpatialFillWarpBuilder.lut(for: Self.picture(), expansion: Self.r32, params: p)
        check(lut, expansion: Self.r32, params: p)
    }

    @Test func busyColumnsAtTheSideAreStretchedLessThanPlainOnes() {
        var p = SpatialFillStyle.balanced.params
        p.protectedScreen = 0.2   // leave room at the sides for the content to matter
        let r = Self.r21
        let lut = SpatialFillWarpBuilder.lut(for: Self.picture(busy: 0...0.2), expansion: r, params: p)
        check(lut, expansion: r, params: p)
        // Left side (busy) against the mirrored right side (plain).
        for u in [0.03, 0.06, 0.09] {
            #expect(lut.stretch(at: u, expansion: r) < lut.stretch(at: 1 - u, expansion: r), "at \(u)")
        }
    }

    @Test func importanceIsNormalisedAndFollowsEdges() {
        let imp = SpatialFillImportance.columns(Self.picture(busy: 0.4...0.6), previous: nil, params: SpatialFillParams())
        #expect(imp.content.count == 128)
        #expect(abs(imp.content.reduce(0, +) / 128 - 1) < 1e-3)
        #expect(imp.content[64] > 2 && imp.content[10] < 0.2)
        // A flat picture has no edges: every column counts the same.
        #expect(SpatialFillImportance.columns(Self.picture(), previous: nil, params: SpatialFillParams()) == .flat(bins: 128))
    }

    @Test func motionAddsImportance() {
        var moved = Self.picture()
        for y in 0..<144 { for x in 200..<230 { moved[x, y] = 0.9 } }
        let imp = SpatialFillImportance.columns(moved, previous: Self.picture(), params: SpatialFillParams())
        let still = SpatialFillImportance.columns(moved, previous: moved, params: SpatialFillParams())
        #expect(imp.content[107] > still.content[107])
    }

    @Test func noExpansionIsTheIdentity() {
        #expect(SpatialFillWarpBuilder.lut(for: Self.picture(), expansion: 1, params: SpatialFillParams()) == .identity)
    }

    @Test(arguments: SpatialFillStyle.allCases)
    func everyStyleGivesAValidTable(style: SpatialFillStyle) {
        for r in [Self.r21, Self.r32] {
            let lut = SpatialFillWarpBuilder.lut(for: Self.picture(busy: 0.1...0.3), expansion: r, params: style.params)
            #expect(lut.nodes.first == 0 && abs(lut.nodes.last! - 1) < 1e-6)
            for i in 1..<lut.nodes.count { #expect(lut.nodes[i] >= lut.nodes[i - 1]) }
        }
    }
}
