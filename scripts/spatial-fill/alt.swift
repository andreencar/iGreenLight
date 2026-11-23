// Section alt: the default analysis against the alternative one (`SpatialFillAltAnalysis`) on the same clips
// and the same checks as M2 and M3. Only the analysis differs; warp, tracking and HUD protection are shared.

import Foundation

enum AnalysisKind: String, CaseIterable { case standard = "default", alternative }

/// The clip's analysis frames for `kind`, from a 768 × 432 source (a 3:1 reduction), with the same noise as
/// `analysisFrames`, and for the alternative analysis the per-cell features.
func analysisFrames(_ clip: Clip, kind: AnalysisKind, fps: Double = 60) -> [(Double, LumaImage, [SpatialFillCellFeature]?)] {
    var rng = SeededRandom(99)
    var prev: [Float] = []
    return (0..<Int(clip.seconds * fps)).map { i in
        let t = Double(i) / fps
        let src = Synthetic.frame(clip.scene(t), t: t, width: 768, height: 432)
        var l = kind == .standard ? src.luma(width: 256, height: 144)
            : SpatialFillAltAnalysis.downscale(src, width: 256, height: 144, compress: false)
        for k in 0..<l.pixels.count { l.pixels[k] = min(max(l.pixels[k] + Float(rng.range(-0.015, 0.015)), 0), 1) }
        let cells = kind == .alternative ? SpatialFillAltAnalysis.cellFeatures(l, previousMeans: &prev) : nil
        return (t, l, cells)
    }
}

/// SSIM of each HUD panel of `clip` at its true shape, edge-anchored, after tracking to 3.5 s.
func hudPanelScores(_ clip: Clip, mapping: SpatialFillMapping, screen: Screen) -> [Double] {
    let ow = screen.width / 2, oh = screen.height / 2
    let src = Synthetic.frame(clip.scene(3.5), t: 3.5, width: 1280, height: 720)
    let out = SpatialFillReference.render(src, width: ow, height: oh, baseline: .smart, mapping: mapping)
    let k = Double(oh) / 720
    return clip.hudRects.map { panel in
        let left = (panel.x0 + panel.x1) / 2 < 0.5
        let pw = (panel.x1 - panel.x0) * 1280 * k, ph = (panel.y1 - panel.y0) * 720 * k
        let px0 = Int((left ? panel.x0 * 1280 * k : Double(ow) - (1 - panel.x0) * 1280 * k).rounded()), py0 = Int((panel.y0 * 720 * k).rounded())
        let w = max(min(Int(pw), ow - px0), 8), h = max(min(Int(ph), oh - py0), 8)
        var got = LumaImage(width: w, height: h), want = LumaImage(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let i = ((py0 + y) * ow + px0 + x) * 4
            got[x, y] = Float((0.2126 * Double(out.pixels[i]) + 0.7152 * Double(out.pixels[i + 1]) + 0.0722 * Double(out.pixels[i + 2])) / 255)
            let sx = left ? (Double(px0 + x) + 0.5) / k : 1280 - (Double(ow - px0 - x) - 0.5) / k
            let c = src.sample(sx, (Double(py0 + y) + 0.5) / k)
            want[x, y] = Float((0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]) / 255)
        } }
        return ssim(got, want)
    }
}

func runAlt(_ r: Report) throws {
    r.add("## Alternative analysis against the default\n\nSame clips, noise and checks as M2/M3; sources 768×432 (a 3:1 reduction to the 256×144 analysis picture). The alternative analysis reads luma as a video's luma plane would give it (no compression). Its HUD thresholds were set from feature statistics on these same clips, so this compares the two on familiar ground, not on new footage.\n\n")
    var rows: [(String, [String])] = []
    var ok: [AnalysisKind: Bool] = [:]
    var results: [AnalysisKind: [String: Double]] = [:]
    let clips = standardClips(), hud = hudClips()
    for kind in AnalysisKind.allCases {
        var res: [String: Double] = [:]
        // M2: jitter on the still shot, cuts.
        let rr21 = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: 2560.0 / 1080)
        var falseCuts = 0, cutsRight = true, worstStill = 0.0, cpu: [Double] = []
        for clip in clips {
            let tracker = SpatialFillTracker(params: SpatialFillStyle.balanced.params, hud: true)
            var last: SpatialFillLUT?, cutTimes: [Double] = []
            for (t, l, cells) in analysisFrames(clip, kind: kind) {
                let c0 = clock()
                let lut = tracker.update(luma: l, at: t, expansion: rr21, cells: cells)
                cpu.append(Double(clock() - c0) / Double(CLOCKS_PER_SEC) * 1000)
                if tracker.lastWasCut { cutTimes.append(t) }
                if clip.name == "static", let last, t >= 1 { worstStill = max(worstStill, maxStep(last, lut)) }
                last = lut
            }
            if let c = clip.cutAt { cutsRight = cutsRight && cutTimes.count == 1 && abs(cutTimes[0] - c) < 0.02 } else { falseCuts += cutTimes.count }
        }
        res["still"] = worstStill; res["falseCuts"] = Double(falseCuts); res["cutsRight"] = cutsRight ? 1 : 0
        res["cpu"] = cpu.reduce(0, +) / Double(cpu.count)
        // M3: HUD, both screens.
        var worstSSIM = 1.0, falseBoxes = 0, stillBoxes = 0
        for screen in screens {
            let rr = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: Double(screen.width) / Double(screen.height))
            for clip in hud {
                let tracker = SpatialFillTracker(params: SpatialFillStyle.balanced.params)
                for (t, l, cells) in analysisFrames(clip, kind: kind) where t <= 3.5 { tracker.update(luma: l, at: t, expansion: rr, cells: cells) }
                let boxes = tracker.hud?.boxes.count ?? 0
                switch clip.name {
                case "no HUD": falseBoxes += boxes
                case "still shot + HUD": stillBoxes += boxes
                default: worstSSIM = min(worstSSIM, hudPanelScores(clip, mapping: tracker.mapping, screen: screen).min() ?? 1)
                }
            }
        }
        res["ssim"] = worstSSIM; res["falseBoxes"] = Double(falseBoxes); res["stillBoxes"] = Double(stillBoxes)
        results[kind] = res
        ok[kind] = worstStill <= 0.5 && falseCuts == 0 && cutsRight && worstSSIM > 0.95 && falseBoxes == 0
    }
    func col(_ key: String, _ fmt: (Double) -> String) -> [String] { AnalysisKind.allCases.map { fmt(results[$0]![key]!) } }
    rows = [("still shot: largest table step (px/frame, ≤ 0.5)", col("still", f2)),
            ("cuts found at the cut (all clips)", col("cutsRight") { $0 > 0 ? "yes" : "**no**" }),
            ("false cuts", col("falseCuts") { String(Int($0)) }),
            ("HUD panel SSIM, worst over both screens (> 0.95)", col("ssim", f3)),
            ("HUD boxes where there is none", col("falseBoxes") { String(Int($0)) }),
            ("HUD boxes over a still shot (none expected)", col("stillBoxes") { String(Int($0)) }),
            ("tracker CPU ms per frame (mean)", col("cpu", f2))]
    r.add("| check | default | alternative |\n|---|---|---|\n")
    for (name, v) in rows { r.add("| \(name) | \(v[0]) | \(v[1]) |\n") }
    r.add("\nThe alternative's per-cell features are computed on the GPU in the app; here their CPU version runs outside the timed part.\n\n")
    r.check("alt", "default analysis passes the M2/M3 checks on these clips", ok[.standard] ?? false)
    r.check("alt", "alternative analysis passes the M2/M3 checks on these clips", ok[.alternative] ?? false)
}
