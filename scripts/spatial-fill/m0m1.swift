// Sections m0 (baselines) and m1 (content-aware warp on stills).

import Foundation

/// m0: every layout on the test card and the captured frames, at both screens.
func runBaselines(_ r: Report) throws {
    var frames = loadCaptures()
    if includeSynthetic { frames.insert(("testcard", Synthetic.testCard()), at: 0) }
    r.add("## M0: baselines\n\nFrames: \(frames.count) (\(framesDir.map { "captures from \($0.path)" } ?? "no captures folder")\(includeSynthetic ? " + test card" : "")).\n\n")
    for screen in screens {
        let aspect = Double(screen.width) / Double(screen.height)
        r.add("### \(screen.name) (\(screen.width)×\(screen.height)), 16:9 source\n\n")
        r.add("| layout | middle | centre max | centre min | max stretch | max change per 1 % width | picture shown | screen covered |\n|---|---|---|---|---|---|---|---|\n")
        for b in SpatialFillBaseline.allCases where b != .smart {
            let m = SpatialFillReference.metrics(sourceAspect: 16.0 / 9, screenAspect: aspect, baseline: b)
            r.add("| \(b.rawValue) | \(f2(m.middleStretch)) | \(f2(m.centreStretch)) | \(f2(m.centreMinStretch)) | \(f2(m.maxStretch)) | \(f3(m.maxStretchSlope)) | \(pct(m.visibleFraction)) | \(pct(m.screenCoverage)) |\n")
        }
        r.add("\nContact sheets (top to bottom: \(SpatialFillBaseline.allCases.map(\.rawValue).joined(separator: ", "))):\n\n")
        for (name, img) in frames {
            let rendered = SpatialFillBaseline.allCases.map { SpatialFillReference.render(img, width: screen.width, height: screen.height, baseline: $0) }
            if fullSize {
                for (b, out) in zip(SpatialFillBaseline.allCases, rendered) {
                    try out.writePNG(to: outDir.appendingPathComponent("\(name)-\(screen.name)-\(b.rawValue).png"))
                }
            }
            let sheet = "\(name)-\(screen.name)-sheet.png"
            try stack(rendered.map { shrink($0, by: sheetScale(screen)) }).writePNG(to: outDir.appendingPathComponent(sheet))
            r.add("- `\(name)` (\(img.width)×\(img.height)): [\(sheet)](\(sheet))\n")
        }
        r.add("\n")
    }
}

/// m1: the content-aware table on 20 varied stills. Done when the centre stays within ±5 % of true shape,
/// the stretch changes smoothly, and a person has looked at the 20 sheets.
func runStills(_ r: Report) throws {
    let params = SpatialFillStyle.balanced.params
    r.add("## M1: content-aware warp on stills\n\n20 generated stills (subjects in and off the middle, half with HUD), 1280×720, style Balanced.\n\n")
    var worstCentre: [String: Double] = [:], plateau: [String: Double] = [:], band: [String: Double] = [:], worstSlope = 0.0, worstMax = 0.0
    for screen in screens {
        let aspect = Double(screen.width) / Double(screen.height)
        let rr = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: aspect)
        r.add("### \(screen.name)\n\n| still | middle | centre max | centre min | max stretch | max change per 1 % | sheet (fit, stretch, panoramic, smart) |\n|---|---|---|---|---|---|---|\n")
        for (name, scene) in Scene.stills() {
            let img = Synthetic.frame(scene, t: 0, width: 1280, height: 720)
            let (aw, ah) = LumaImage.analysisSize(sourceWidth: img.width, sourceHeight: img.height)
            let lut = SpatialFillWarpBuilder.lut(for: img.luma(width: aw, height: ah), expansion: rr, params: params)
            let m = SpatialFillReference.metrics(lut: lut, expansion: rr)
            worstCentre[screen.name] = max(worstCentre[screen.name] ?? 0, abs(m.centreStretch - 1), abs(m.centreMinStretch - 1))
            plateau[screen.name] = max(plateau[screen.name] ?? 0, m.middleStretch)
            // Width of the true-shape band in the middle (stretch within 5 % of 1), share of the screen.
            let nodes = lut.nodes.count - 1
            let trueShare = Double((0..<nodes).filter { i in
                let dx = Double(lut.nodes[i + 1] - lut.nodes[i])
                return dx > 0 && abs(rr / Double(nodes) / dx - 1) <= 0.05
            }.count) / Double(nodes)
            band[screen.name] = min(band[screen.name] ?? 1, trueShare)
            worstSlope = max(worstSlope, m.maxStretchSlope)
            worstMax = max(worstMax, m.maxStretch)
            let sheet = "m1-\(name)-\(screen.name).png"
            // Rendered straight at sheet size: the table is the same at any size.
            let k = sheetScale(screen) * 2, sw = screen.width / k, sh = screen.height / k
            let shots = [SpatialFillBaseline.fit, .stretch, .panoramic].map { SpatialFillReference.render(img, width: sw, height: sh, baseline: $0) }
                + [SpatialFillReference.render(img, width: sw, height: sh, baseline: .smart, lut: lut)]
            try stack(shots).writePNG(to: outDir.appendingPathComponent(sheet))
            r.add("| \(name) | \(f2(m.middleStretch)) | \(f2(m.centreStretch)) | \(f2(m.centreMinStretch)) | \(f2(m.maxStretch)) | \(f3(m.maxStretchSlope)) | [\(sheet)](\(sheet)) |\n")
        }
        r.add("\n")
    }
    let w21 = worstCentre["21x9"] ?? 1, w32 = worstCentre["32x9"] ?? 1
    r.add("Worst over all stills: centre off true shape by \(pct(w21)) at 21:9 and \(pct(w32)) at 32:9 (middle up to \(f2(plateau["32x9"] ?? 0))); max stretch \(f2(worstMax)), max change \(f3(worstSlope)) per 1 % of width.\n\n")
    r.add("At 32:9 the middle half of the screen can't keep the true shape: at stretch 1 it would need the whole picture, leaving none for the other half of the screen. The warp keeps a narrower true-shape band instead, so the sides stay under ×\(f2(params.maxStretch)) and the ramps under \(f2(params.maxSlope)) per 1 % of width.\n\n")
    r.check("M1", "21:9: centre within ±5 % of true shape (worst \(pct(w21)))", w21 <= 0.05)
    r.note("M1", "32:9: the middle half of the screen can't keep the true shape without cropping (geometry); the true-shape band is at least \(pct(band["32x9"] ?? 0)) of the screen wide (middle ×\(f2(plateau["32x9"] ?? 0))), at 21:9 at least \(pct(band["21x9"] ?? 0))")
    r.check("M1", "smooth: stretch changes ≤ 0.15 per 1 % of width (worst \(f3(worstSlope))) and stays ≤ \(f2(params.maxStretch))", worstSlope <= 0.15 && worstMax <= params.maxStretch + 0.05)
    r.check("M1", "visual pass on 20 frames (sheets m1-*.png)", nil)
}
