import Foundation
import Testing
@testable import iGreenLight

/// HUD detection and protection (`SpatialFillHUD`).
@Suite struct SpatialFillHUDTests {
    /// 256×144: a world of diagonal stripes shifted `shift` px, and (optionally) a HUD panel with text-like marks
    /// at the top left, fixed on screen.
    static func frame(shift: Int, hud: Bool) -> LumaImage {
        var l = LumaImage(width: 256, height: 144)
        for y in 0..<144 { for x in 0..<256 {
            l[x, y] = ((x + shift + y / 3) / 6) % 2 == 0 ? 0.65 : 0.35
            if hud, x >= 6, x < 40, y >= 6, y < 36 {
                l[x, y] = (x % 4 < 2 && y % 6 < 3) ? 0.95 : 0.05
            }
        } }
        return l
    }

    @Test func aStaticPanelOverAMovingWorldIsFound() {
        let d = SpatialFillHUD()
        for i in 0..<120 { d.update(Self.frame(shift: i * 2, hud: true), dt: 1.0 / 60) }
        #expect(d.boxes.count == 1)
        let b = d.boxes[0]
        // Covers the panel (6…40 × 6…36 of 256 × 144), grown by a cell.
        #expect(b.x0 <= 6.0 / 256 && b.x1 >= 40.0 / 256 && b.y0 <= 6.0 / 144 && b.y1 >= 36.0 / 144)
        #expect(b.x1 < 0.3 && b.y1 < 0.4)
        let p = SpatialFillHUD.protection(d.boxes)
        #expect(p.left == b.x1 && p.right == 0)
        #expect(p.rows[2] == 1 && p.rows[63] == 0)
    }

    @Test func nothingIsFoundWithoutAHUDOrWithoutMotion() {
        let moving = SpatialFillHUD(), still = SpatialFillHUD()
        for i in 0..<120 {
            moving.update(Self.frame(shift: i * 2, hud: false), dt: 1.0 / 60)
            still.update(Self.frame(shift: 0, hud: true), dt: 1.0 / 60)
        }
        #expect(moving.boxes.isEmpty)
        #expect(still.boxes.isEmpty, "a still shot gives no evidence either way")
    }

    @Test func aPanelThatGoesAwayIsReleased() {
        let d = SpatialFillHUD()
        for i in 0..<120 { d.update(Self.frame(shift: i * 2, hud: true), dt: 1.0 / 60) }
        #expect(!d.boxes.isEmpty)
        for i in 120..<180 { d.update(Self.frame(shift: i * 2, hud: false), dt: 1.0 / 60) }
        #expect(d.boxes.isEmpty)
    }

    @Test func protectedEdgesKeepTheirShapeAndStayAnchored() {
        let r = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 2560.0 / 1080)
        let lut = SpatialFillWarpBuilder.lut(importance: .flat(bins: 128), expansion: r, params: SpatialFillParams(), leftRigid: 0.18, rightRigid: 0.12)
        // Left: picture x = r · screen u; right: 1 − x = r · (1 − u).
        for u in stride(from: 0.0, through: 0.18 / r, by: 0.01) { #expect(abs(lut.sourceX(u) - r * u) < 0.002, "left \(u)") }
        for u in stride(from: 1 - 0.12 / r, through: 1.0, by: 0.01) { #expect(abs((1 - lut.sourceX(u)) - r * (1 - u)) < 0.002, "right \(u)") }
    }

    @Test func theTrackerAppliesProtectionToTheWholeFrameByDefault() {
        let t = SpatialFillTracker(params: SpatialFillStyle.balanced.params)
        let r = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 2560.0 / 1080)
        for i in 0..<180 { t.update(luma: Self.frame(shift: i * 2, hud: true), at: Double(i) / 60, expansion: r) }
        let m = t.mapping
        #expect(m.hudLUT != nil)
        #expect(m.rows.allSatisfy { $0 > 0.9 }, "every row: no shear between rows")
        // The HUD panel's columns keep their true shape.
        #expect(abs(m.sourceX(0.05, 0.1) - r * 0.05) < 0.003)
    }
}
