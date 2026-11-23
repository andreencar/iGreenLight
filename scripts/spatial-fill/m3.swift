// Section m3: HUD detection and protection.

import Foundation

/// Mean SSIM over 8×8 windows (stride 4) of two luma pictures of the same size (0…1).
func ssim(_ a: LumaImage, _ b: LumaImage) -> Double {
    let c1 = 0.01 * 0.01, c2 = 0.03 * 0.03
    var total = 0.0, count = 0
    for y in stride(from: 0, through: max(a.height - 8, 0), by: 4) {
        for x in stride(from: 0, through: max(a.width - 8, 0), by: 4) {
            var ma = 0.0, mb = 0.0, va = 0.0, vb = 0.0, cov = 0.0
            let ww = min(8, a.width - x), wh = min(8, a.height - y), n = Double(ww * wh)
            for j in 0..<wh { for i in 0..<ww { ma += Double(a[x + i, y + j]); mb += Double(b[x + i, y + j]) } }
            ma /= n; mb /= n
            for j in 0..<wh { for i in 0..<ww {
                let da = Double(a[x + i, y + j]) - ma, db = Double(b[x + i, y + j]) - mb
                va += da * da; vb += db * db; cov += da * db
            } }
            va /= n; vb /= n; cov /= n
            total += ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2)); count += 1
        }
    }
    return count > 0 ? total / Double(count) : 1
}

/// Luma of a region of an RGBA picture, resampled (bilinear) to `w` × `h`.
func lumaCrop(_ img: RGBAImage, x0: Double, y0: Double, x1: Double, y1: Double, w: Int, h: Int) -> LumaImage {
    var out = LumaImage(width: w, height: h)
    for y in 0..<h { for x in 0..<w {
        let c = img.sample(x0 + (x1 - x0) * (Double(x) + 0.5) / Double(w), y0 + (y1 - y0) * (Double(y) + 0.5) / Double(h))
        out[x, y] = Float((0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]) / 255)
    } }
    return out
}

func hudClips() -> [Clip] {
    var pan = Scene(seed: 4, pattern: 2, tint: SIMD3(0.9, 0.8, 0.7), subjectX: 0.5)
    pan.pan = 0.15; pan.hud = Scene.standardHUD()
    var blink = Scene(seed: 11, pattern: 0, tint: SIMD3(0.7, 0.8, 1), subjectX: 0.4)
    blink.pan = -0.1; blink.subjectSpeed = 0.05; blink.hud = Scene.standardHUD(); blink.blinkingHUD = true
    var walker = Scene(seed: 5, pattern: 1, tint: SIMD3(0.7, 0.9, 0.8), subjectX: 0.15)
    walker.subjectSpeed = 0.14; walker.pan = 0.05
    var still = Scene(seed: 3, pattern: 0, tint: SIMD3(0.8, 0.85, 1), subjectX: 0.5)
    still.hud = Scene.standardHUD()
    return [Clip(name: "pan+HUD", seconds: 4, cutAt: nil, scene: { _ in pan }, hudRects: pan.hud),
            Clip(name: "blinking HUD", seconds: 4, cutAt: nil, scene: { _ in blink }, hudRects: blink.hud),
            Clip(name: "no HUD", seconds: 4, cutAt: nil, scene: { _ in walker }),
            Clip(name: "still shot + HUD", seconds: 4, cutAt: nil, scene: { _ in still }, hudRects: still.hud)]
}

func runHUD(_ r: Report) throws {
    r.add("## M3: HUD protection\n\nClips at 60 fps (analysis 256×144 with noise); after 3.5 s the frame is rendered at half the screen's size from a 1280×720 source. Each HUD panel is compared (SSIM over 8×8 windows, luma) with the source panel at its true shape, anchored to its screen edge (same distance from the edge, in picture heights, as in the source).\n\n")
    var worst = 1.0, falseBoxes = 0, stillDetected = 0
    for screen in screens {
        let rr = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: Double(screen.width) / Double(screen.height))
        let ow = screen.width / 2, oh = screen.height / 2
        r.add("### \(screen.name)\n\n| clip | boxes found | panel SSIM, protected (min / each) | panel SSIM, unprotected (min) |\n|---|---|---|---|\n")
        for clip in hudClips() {
            let frames = analysisFrames(clip)
            var results: [Bool: (Int, [Double])] = [:]
            var sheet: [RGBAImage] = []
            for protect in [true, false] {
                let tracker = SpatialFillTracker(params: SpatialFillStyle.balanced.params, hud: protect)
                for (t, l) in frames where t <= 3.5 { tracker.update(luma: l, at: t, expansion: rr) }
                let src = Synthetic.frame(clip.scene(3.5), t: 3.5, width: 1280, height: 720)
                let out = SpatialFillReference.render(src, width: ow, height: oh, baseline: .smart, mapping: tracker.mapping)
                if screen.name == "21x9" && clip.name == "pan+HUD" { sheet.append(out) }
                let k = Double(oh) / 720
                var scores: [Double] = []
                for panel in clip.hudRects {
                    let left = (panel.x0 + panel.x1) / 2 < 0.5
                    let pw = (panel.x1 - panel.x0) * 1280 * k, ph = (panel.y1 - panel.y0) * 720 * k
                    let ox0 = left ? panel.x0 * 1280 * k : Double(ow) - (1 - panel.x0) * 1280 * k
                    let oy0 = panel.y0 * 720 * k
                    // Same pixel grid on both sides: the output's own pixels over the panel, and what a true-shape,
                    // edge-anchored panel would put in each of them (the source sampled at the inverse transform).
                    let px0 = Int(ox0.rounded()), py0 = Int(oy0.rounded())
                    let w = max(min(Int(pw), ow - px0), 8), h = max(min(Int(ph), oh - py0), 8)
                    var got = LumaImage(width: w, height: h), want = LumaImage(width: w, height: h)
                    for y in 0..<h { for x in 0..<w {
                        let i = ((py0 + y) * ow + px0 + x) * 4
                        got[x, y] = Float((0.2126 * Double(out.pixels[i]) + 0.7152 * Double(out.pixels[i + 1]) + 0.0722 * Double(out.pixels[i + 2])) / 255)
                        let sx = left ? (Double(px0 + x) + 0.5) / k : 1280 - (Double(ow - px0 - x) - 0.5) / k
                        let c = src.sample(sx, (Double(py0 + y) + 0.5) / k)
                        want[x, y] = Float((0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]) / 255)
                    } }
                    scores.append(ssim(got, want))
                }
                results[protect] = (tracker.hud?.boxes.count ?? 0, scores)
            }
            let (boxes, prot) = results[true]!, unprot = results[false]!.1
            if clip.name == "no HUD" { falseBoxes += boxes }
            else if clip.name == "still shot + HUD" { stillDetected += boxes }
            else { worst = min(worst, prot.min() ?? 1) }
            r.add("| \(clip.name) | \(boxes) | \(prot.isEmpty ? "–" : f3(prot.min()!) + " / " + prot.map(f3).joined(separator: ", ")) | \(unprot.min().map(f3) ?? "–") |\n")
            if !sheet.isEmpty {
                let name = "m3-hud-\(screen.name).png"
                let src = Synthetic.frame(clip.scene(3.5), t: 3.5, width: 1280, height: 720)
                let plain = SpatialFillReference.render(src, width: ow, height: oh, baseline: .smart,
                                                         mapping: SpatialFillMapping(lut: SpatialFillWarpBuilder.lut(for: src.luma(width: 256, height: 144), expansion: rr, params: SpatialFillStyle.balanced.params)))
                try stack([plain] + sheet).writePNG(to: outDir.appendingPathComponent(name))
                r.add("\nWithout and with HUD protection: [\(name)](\(name))\n\n")
            }
        }
        r.add("\n")
    }
    r.check("M3", "HUD SSIM > 0.95 on the HUD clips, at the edge-anchored position, both screens (worst \(f3(worst)))", worst > 0.95)
    r.check("M3", "no HUD found where there is none (\(falseBoxes) boxes)", falseBoxes == 0)
    r.note("M3", "a HUD over a still shot isn't found (\(stillDetected) boxes): with nothing moving there's no telling HUD from scenery; protection starts once the picture moves")
}
