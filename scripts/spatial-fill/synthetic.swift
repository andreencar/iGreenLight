// Generated test material for the Spatial Fill harness: scenes that exercise what real captures would,
// with known ground truth (where the HUD is, where the cut happens, what is static).

import Foundation

/// A deterministic random source (SplitMix64).
struct SeededRandom {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 }
    mutating func next() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
    mutating func range(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }
}

/// A HUD panel in screen space, as fractions of the frame.
struct HUDPanel { var x0, y0, x1, y1: Double; var color: SIMD4<Double>; var stripes: Bool }

struct Scene {
    var seed: UInt64
    /// World pattern: 0 checker + circles, 1 stripes + circles, 2 noise texture + circles.
    var pattern: Int
    /// Hue of the world.
    var tint: SIMD3<Double>
    /// The subject (a large disc), position as a share of the frame width at t = 0, and its speed (widths/s).
    var subjectX: Double
    var subjectSpeed: Double = 0
    /// Camera pan speed in frame widths per second (moves the world, not the HUD).
    var pan: Double = 0
    var hud: [HUDPanel] = []
    /// Black bars at the top and bottom, as a share of the height each (a letterboxed cinematic).
    var letterbox: Double = 0
    /// A static menu: dim world, big panels with text-like stripes, nothing moves.
    var menu = false
    /// Animated HUD element (a blinking marker in a panel), to test that HUD detection tolerates it.
    var blinkingHUD = false
    /// A range of the frame width (0…1) drawn as plain sky: no pattern, no circles (lopsided content).
    var plain: ClosedRange<Double>? = nil

    static func standardHUD() -> [HUDPanel] {
        let dark = SIMD4<Double>(15, 15, 15, 255)
        return [HUDPanel(x0: 0.02, y0: 0.04, x1: 0.16, y1: 0.28, color: dark, stripes: true),     // minimap
                HUDPanel(x0: 0.85, y0: 0.87, x1: 0.98, y1: 0.96, color: dark, stripes: true),     // ammo
                HUDPanel(x0: 0.02, y0: 0.92, x1: 0.27, y1: 0.955, color: SIMD4(200, 40, 40, 255), stripes: false),  // health
                HUDPanel(x0: 0.83, y0: 0.04, x1: 0.98, y1: 0.09, color: dark, stripes: true)]     // score
    }

    /// 20 varied stills: subjects in and off the middle, with and without HUD, different textures.
    static func stills() -> [(String, Scene)] {
        var rng = SeededRandom(2026)
        return (0..<20).map { i in
            let tint = SIMD3(rng.range(0.4, 1), rng.range(0.4, 1), rng.range(0.4, 1))
            var s = Scene(seed: UInt64(i + 1), pattern: i % 3, tint: tint, subjectX: [0.5, 0.35, 0.65, 0.5, 0.2][i % 5])
            if i % 2 == 0 { s.hud = standardHUD() }
            return (String(format: "still%02d", i), s)
        }
    }
}

enum Synthetic {
    /// The scene at time `t` seconds, `w` × `h`.
    static func frame(_ s: Scene, t: Double, width w: Int, height h: Int) -> RGBAImage {
        var img = RGBAImage(width: w, height: h)
        var rng = SeededRandom(s.seed)
        let noisePhase = rng.range(0, 100)
        let worldShift = s.pan * t * Double(w)
        let cell = Double(h) / 9            // circle spacing: 9 rows
        let radius = cell * 0.31
        let subjectX = (s.subjectX + s.subjectSpeed * t) * Double(w), subjectY = Double(h) * 0.5, subjectR = Double(h) * 0.17
        let barH = s.letterbox * Double(h)
        let dim = s.menu ? 0.35 : 1.0
        for y in 0..<h {
            let fy = Double(y) + 0.5
            if fy < barH || fy > Double(h) - barH { for x in 0..<w { img.set(x, y, SIMD4(0, 0, 0, 255)) }; continue }
            let sky = 1 - fy / Double(h)
            for x in 0..<w {
                let fx = Double(x) + 0.5
                if let pl = s.plain, pl.contains(fx / Double(w)) {
                    let c = SIMD3(0.25 + 0.5 * sky, 0.3 + 0.45 * sky, 0.45 + 0.5 * sky) * s.tint * 230
                    img.set(x, y, SIMD4(c.x * dim, c.y * dim, c.z * dim, 255))
                    continue
                }
                let wx = fx + worldShift
                var base: Double
                switch s.pattern {
                case 0: base = (Int(floor(wx / (cell * 0.5))) + Int(floor(fy / (cell * 0.5)))) % 2 == 0 ? 1 : 0.84
                case 1: base = 0.85 + 0.15 * sin(wx / cell * 2.1)
                default:
                    base = 0.8 + 0.1 * sin(wx * 0.071 + noisePhase) * cos(fy * 0.093 + noisePhase * 0.5)
                        + 0.08 * sin((wx + fy) * 0.23)
                }
                var c = SIMD3(0.25 + 0.5 * sky, 0.3 + 0.45 * sky, 0.45 + 0.5 * sky) * s.tint * base * 255
                // Circle grid, world-anchored.
                let gx = (wx / cell).rounded(.down), gy = (fy / cell).rounded(.down)
                let cx = (gx + 0.5) * cell, cy = (gy + 0.5) * cell
                let d = ((wx - cx) * (wx - cx) + (fy - cy) * (fy - cy)).squareRoot()
                if abs(d - radius) < max(1.2, cell * 0.025) { c = SIMD3(245, 245, 245) }
                // Subject: a disc with a cross.
                let ds = ((fx - subjectX) * (fx - subjectX) + (fy - subjectY) * (fy - subjectY)).squareRoot()
                if ds < subjectR {
                    c = SIMD3(230, 170, 120)
                    if abs(fx - subjectX) < subjectR * 0.03 || abs(fy - subjectY) < subjectR * 0.03 { c = SIMD3(30, 30, 30) }
                }
                img.set(x, y, SIMD4(c.x * dim, c.y * dim, c.z * dim, 255))
            }
        }
        func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ c: SIMD4<Double>) {
            let a = Int(x0 * Double(w)), b = Int(x1 * Double(w)), p = Int(y0 * Double(h)), q = Int(y1 * Double(h))
            for y in max(p, 0)..<min(q, h) { for x in max(a, 0)..<min(b, w) { img.set(x, y, c) } }
        }
        for (k, panel) in s.hud.enumerated() {
            rect(panel.x0, panel.y0, panel.x1, panel.y1, panel.color)
            if panel.stripes {
                // Text-like: short bright bars on a grid.
                let rows = max(1, Int((panel.y1 - panel.y0) * 40)), cols = max(2, Int((panel.x1 - panel.x0) * 60))
                for r in 0..<rows { for c in 0..<cols where (r * 7 + c * 3 + k) % 4 != 0 {
                    let x0 = panel.x0 + (panel.x1 - panel.x0) * (Double(c) + 0.2) / Double(cols)
                    let x1 = panel.x0 + (panel.x1 - panel.x0) * (Double(c) + 0.75) / Double(cols)
                    let y0 = panel.y0 + (panel.y1 - panel.y0) * (Double(r) + 0.25) / Double(rows)
                    let y1 = panel.y0 + (panel.y1 - panel.y0) * (Double(r) + 0.7) / Double(rows)
                    rect(x0, y0, x1, y1, SIMD4(235, 235, 120, 255))
                } }
            }
            if s.blinkingHUD && k == 0 && Int(t * 2) % 2 == 0 {
                let mx = (panel.x0 + panel.x1) / 2, my = (panel.y0 + panel.y1) / 2
                rect(mx - 0.006, my - 0.01, mx + 0.006, my + 0.01, SIMD4(255, 60, 60, 255))
            }
        }
        if s.menu {
            let panel = SIMD4<Double>(25, 30, 40, 255)
            rect(0.08, 0.12, 0.42, 0.88, panel)
            rect(0.55, 0.2, 0.92, 0.8, panel)
            for r in 0..<8 { rect(0.11, 0.16 + Double(r) * 0.09, 0.38 - Double(r % 3) * 0.05, 0.2 + Double(r) * 0.09, SIMD4(220, 220, 220, 255)) }
            for r in 0..<5 { rect(0.58, 0.25 + Double(r) * 0.1, 0.89 - Double(r % 2) * 0.1, 0.28 + Double(r) * 0.1, SIMD4(180, 200, 255, 255)) }
        }
        return img
    }

    /// The milestone-0 test card: circles, a centred subject, and the standard HUD.
    static func testCard() -> RGBAImage {
        var s = Scene(seed: 1, pattern: 0, tint: SIMD3(0.75, 0.85, 1), subjectX: 0.5)
        s.hud = Scene.standardHUD()
        return frame(s, t: 0, width: 1920, height: 1080)
    }
}
