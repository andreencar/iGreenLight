// Section m2: the warp over time, on generated 60 fps clips.

import Foundation

/// A clip: the scene shown at each time, and where the cut is (if any).
struct Clip {
    let name: String
    let seconds: Double
    let cutAt: Double?
    let scene: (Double) -> Scene
    var hudRects: [HUDPanel] = []
}

func standardClips() -> [Clip] {
    var still = Scene(seed: 3, pattern: 0, tint: SIMD3(0.8, 0.85, 1), subjectX: 0.5)
    still.hud = Scene.standardHUD()
    var pan = Scene(seed: 4, pattern: 2, tint: SIMD3(0.9, 0.8, 0.7), subjectX: 0.5)
    pan.pan = 0.15; pan.hud = Scene.standardHUD()
    var walker = Scene(seed: 5, pattern: 1, tint: SIMD3(0.7, 0.9, 0.8), subjectX: 0.15)
    walker.subjectSpeed = 0.14
    var a = Scene(seed: 6, pattern: 0, tint: SIMD3(0.6, 0.7, 1), subjectX: 0.5)
    a.hud = Scene.standardHUD()
    var a2 = Scene(seed: 8, pattern: 2, tint: SIMD3(0.7, 0.75, 0.9), subjectX: 0.5)
    a2.plain = 0.62...1   // plain sky on the right
    var b = Scene(seed: 7, pattern: 2, tint: SIMD3(1, 0.6, 0.45), subjectX: 0.3)
    b.hud = Scene.standardHUD()
    var b2 = Scene(seed: 9, pattern: 0, tint: SIMD3(1, 0.7, 0.5), subjectX: 0.5)
    b2.plain = 0...0.38   // plain sky on the left
    return [
        Clip(name: "static", seconds: 5, cutAt: nil, scene: { _ in still }, hudRects: still.hud),
        Clip(name: "pan", seconds: 5, cutAt: nil, scene: { _ in pan }, hudRects: pan.hud),
        Clip(name: "walker", seconds: 5, cutAt: nil, scene: { _ in walker }),
        Clip(name: "cut", seconds: 4, cutAt: 2, scene: { $0 < 2 ? a : b }, hudRects: a.hud),
        Clip(name: "lopsided-cut", seconds: 4, cutAt: 2, scene: { $0 < 2 ? a2 : b2 }),
    ]
}

/// The clip's analysis frames (256 × 144 luma) at 60 fps, with compression-like noise (±1.5 % per pixel, new
/// every frame) so a still shot is not perfectly still.
func analysisFrames(_ clip: Clip, fps: Double = 60) -> [(Double, LumaImage)] {
    var rng = SeededRandom(99)
    let count = Int(clip.seconds * fps)
    return (0..<count).map { i in
        let t = Double(i) / fps
        var l = Synthetic.frame(clip.scene(t), t: t, width: 512, height: 288).luma(width: 256, height: 144)
        for k in 0..<l.pixels.count { l.pixels[k] = min(max(l.pixels[k] + Float(rng.range(-0.015, 0.015)), 0), 1) }
        return (t, l)
    }
}

/// Largest node change between consecutive tables, in source pixels of a 1920-wide picture.
func maxStep(_ a: SpatialFillLUT, _ b: SpatialFillLUT) -> Double {
    Double(zip(a.nodes, b.nodes).map { abs($0 - $1) }.max() ?? 0) * 1920
}

func runTemporal(_ r: Report) throws {
    let screen = screens[0]
    let rr = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: Double(screen.width) / Double(screen.height))
    r.add("## M2: temporal stability\n\nGenerated 60 fps clips at \(screen.name), analysis 256×144 with ±1.5 % noise per frame. Movement is the largest change of any table node between consecutive frames, in source pixels of a 1920-wide picture.\n\n")
    r.add("| style | clip | tracked: max px/frame | tracked: mean px/frame (after 1 s) | per-frame warp, no tracking: max px/frame | cuts detected | change across the cut | largest step at the cut |\n|---|---|---|---|---|---|---|---|\n")
    var staticMax = 0.0, staticMean = 0.0, falseCuts = 0, cutsOK = true
    var biggestCut = (total: 0.0, worst: 0.0, name: "")
    let clips = standardClips()
    let frameSets = clips.map { analysisFrames($0) }
    for style in [SpatialFillStyle.balanced, .gentle] {
        let params = style.params
        for (clip, frames) in zip(clips, frameSets) {
            let tracker = SpatialFillTracker(params: params)
            var last: SpatialFillLUT?, lastRaw: SpatialFillLUT?, prevLuma: LumaImage?
            var worst = 0.0, sum = 0.0, n = 0, rawWorst = 0.0
            var cutTimes: [Double] = []
            var beforeCut: SpatialFillLUT?, cutStepWorst = 0.0
            for (t, l) in frames {
                let lut = tracker.update(luma: l, at: t, expansion: rr)
                if tracker.lastWasCut { cutTimes.append(t) }
                let raw = SpatialFillWarpBuilder.lut(for: l, previous: prevLuma, expansion: rr, params: params)
                prevLuma = l
                if let last {
                    let step = maxStep(last, lut)
                    if t >= 1 { worst = max(worst, step); sum += step; n += 1 }
                    if let c = clip.cutAt, t >= c, t < c + 0.6 { cutStepWorst = max(cutStepWorst, step) }
                }
                if let lastRaw, t >= 1 { rawWorst = max(rawWorst, maxStep(lastRaw, raw)) }
                if let c = clip.cutAt, t < c { beforeCut = lut }
                last = lut; lastRaw = raw
            }
            var cutCols = "–", stepCol = "–"
            if let c = clip.cutAt {
                cutsOK = cutsOK && cutTimes.count == 1 && abs(cutTimes[0] - c) < 0.02
                let total = beforeCut.flatMap { b in last.map { maxStep(b, $0) } } ?? 0
                cutCols = "\(f2(total)) px"; stepCol = "\(f2(cutStepWorst)) px (\(pct(total > 0 ? cutStepWorst / total : 0)))"
                if total > biggestCut.total { biggestCut = (total, cutStepWorst, "\(style.rawValue) \(clip.name)") }
            } else {
                falseCuts += cutTimes.count
            }
            if clip.name == "static" { staticMax = max(staticMax, worst); staticMean = max(staticMean, n > 0 ? sum / Double(n) : 0) }
            r.add("| \(style.rawValue) | \(clip.name) | \(f2(worst)) | \(f3(n > 0 ? sum / Double(n) : 0)) | \(f2(rawWorst)) | \(cutTimes.map { String(format: "%.2f s", $0) }.joined(separator: ", ")) | \(cutCols) | \(stepCol) |\n")
        }
    }
    r.add("\n")
    try cutFilmstrip(r, expansion: rr, screen: screen)
    r.check("M2", "static shot: jitter ≈ 0 (largest step \(f2(staticMax)) px ≤ 0.5 px of a 1920 picture, mean \(f3(staticMean)) px)", staticMax <= 0.5)
    r.check("M2", "every cut detected once, at the cut; no false cuts in the other clips (\(falseCuts))", cutsOK && falseCuts == 0)
    r.check("M2", "no snap at the cut (\(biggestCut.name), table moves \(f2(biggestCut.total)) px): no frame takes more than 25 % of it (\(pct(biggestCut.total > 0 ? biggestCut.worst / biggestCut.total : 0)))",
            biggestCut.total >= 10 && biggestCut.worst <= 0.25 * biggestCut.total)
}

/// Frames around the cut, rendered with the tracked table, for a look at the cross-fade.
func cutFilmstrip(_ r: Report, expansion rr: Double, screen: Screen) throws {
    guard let clip = standardClips().first(where: { $0.name == "lopsided-cut" }), let c = clip.cutAt else { return }
    let tracker = SpatialFillTracker(params: SpatialFillStyle.gentle.params)
    var shots: [RGBAImage] = []
    let times = Set([-0.05, 0.0, 0.05, 0.1, 0.15, 0.25, 0.5].map { Int(((c + $0) * 60).rounded()) })
    for (i, (t, l)) in analysisFrames(clip).enumerated() {
        let lut = tracker.update(luma: l, at: t, expansion: rr)
        if times.contains(i) {
            let src = Synthetic.frame(clip.scene(t), t: t, width: 640, height: 360)
            shots.append(SpatialFillReference.render(src, width: screen.width / 4, height: screen.height / 4, baseline: .smart, lut: lut))
        }
    }
    let name = "m2-cut-filmstrip.png"
    try stack(shots, gap: 4).writePNG(to: outDir.appendingPathComponent(name))
    r.add("Filmstrip around the lopsided cut, style Gentle (−50 ms to +500 ms): [\(name)](\(name))\n\n")
}
