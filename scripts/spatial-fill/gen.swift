// Section gen: the "Generated" mode (MI-GAN paints the bars; Sources/Render/SpatialFillGenerated.swift).
// Pictures for a person to judge and the network's cost per frame on this machine. Section steady, below: how
// much the bars change from frame to frame compared with the picture beside them, and what smoothing does.
//
// Needs the converted models in Models/ (scripts/spatial-fill/migan/setup.sh); skipped without them.

import CoreML
import Foundation

private let genScreens = [Screen(name: "21x9", width: 1280, height: 540), Screen(name: "32x9", width: 1280, height: 360),
                          Screen(name: "16x10", width: 1152, height: 720), Screen(name: "4x3", width: 960, height: 720)]

private func centreCrop16x9(_ img: RGBAImage) -> RGBAImage {
    let h = min(img.height, img.width * 9 / 16), w = h * 16 / 9
    let x0 = (img.width - w) / 2, y0 = (img.height - h) / 2
    var out = RGBAImage(width: w, height: h)
    for y in 0..<h {
        let src = ((y0 + y) * img.width + x0) * 4
        out.pixels.replaceSubrange((y * w * 4)..<((y + 1) * w * 4), with: img.pixels[src..<(src + w * 4)])
    }
    return out
}

/// ±1.5 % noise per channel, new for every `frame`: what compression leaves on a still shot.
/// With `block` > 0 also ±1 % per block of that many pixels, the same for the three channels: what a codec
/// leaves is in blocks, and those survive being reduced to a tile where per-pixel noise averages out.
private func noisy(_ img: RGBAImage, frame: Int, block: Int = 0) -> RGBAImage {
    var out = img
    var rng = SeededRandom(UInt64(frame) &+ 77)
    for i in 0..<(img.width * img.height) {
        for c in 0..<3 { out.pixels[i * 4 + c] = UInt8(min(max(Double(img.pixels[i * 4 + c]) + rng.range(-3.8, 3.8), 0), 255)) }
    }
    guard block > 0 else { return out }
    let bw = (img.width + block - 1) / block, bh = (img.height + block - 1) / block
    let offsets = (0..<(bw * bh)).map { _ in rng.range(-2.5, 2.5) }
    for y in 0..<img.height { for x in 0..<img.width {
        let o = offsets[(y / block) * bw + x / block], i = (y * img.width + x) * 4
        for c in 0..<3 { out.pixels[i + c] = UInt8(min(max(Double(out.pixels[i + c]) + o, 0), 255)) }
    } }
    return out
}

private func fill(_ source: RGBAImage, layout: GeneratedBarsLayout, model: GeneratedBarsModel) throws -> (tiles: [UInt8], filled: [UInt8]) {
    let tiles = SpatialFillGeneratedReference.tiles(from: source, layout: layout, resolution: model.resolution)
    var filled = tiles
    try filled.withUnsafeMutableBufferPointer { try model.fill($0.baseAddress!, count: layout.tiles) }
    return (tiles, filled)
}

/// The tiles side by side, as given to the network (above) and as it returned them (below).
private func tileSheet(_ tiles: [UInt8], _ filled: [UInt8], resolution r: Int) -> RGBAImage {
    let n = tiles.count / (r * r * 4), w = n * r + (n - 1) * 8
    var out = RGBAImage(width: w, height: 2 * r + 8, pixels: [UInt8](repeating: 60, count: w * (2 * r + 8) * 4))
    for (row, data) in [tiles, filled].enumerated() {
        for k in 0..<n { for y in 0..<r { for x in 0..<r {
            let s = (k * r * r + y * r + x) * 4, d = ((row * (r + 8) + y) * out.width + k * (r + 8) + x) * 4
            for c in 0..<3 { out.pixels[d + c] = data[s + c] }
            out.pixels[d + 3] = 255
        } } }
    }
    return out
}

/// What is compared: the network's size and how many tiles (runs) per frame.
private struct Variant { let resolution: Int, tiles: Int; var name: String { "migan\(resolution)-\(tiles)tile" } }

func runGenerated(_ r: Report) throws {
    let models: [(Int, URL)] = [256, 512].compactMap { res in
        // The app ships the 256 px model; the 512 px one is only compared here.
        let url = URL(fileURLWithPath: res == 256 ? "Models/MIGAN256.mlmodelc" : "build/migan/MIGAN512.mlmodelc")
        return FileManager.default.fileExists(atPath: url.path) ? (res, url) : nil
    }
    guard !models.isEmpty else {
        print("  no models in Models/ (scripts/spatial-fill/migan/setup.sh): skipped")
        return
    }
    r.add("## Generated bars (MI-GAN)\n\nThe picture at its true shape, the bars painted by the network from the current frame alone.\n\n")

    let variants = models.flatMap { m in [Variant(resolution: m.0, tiles: 1), Variant(resolution: m.0, tiles: 2)] }
    let urls = Dictionary(uniqueKeysWithValues: models.map { ($0.0, $0.1) })

    // MARK: Cost
    r.add("### Cost per run\n\nOne run of the network on one tile, this machine, median and 90th percentile of 30 runs after 5 to warm up. One tile for both bars is one run per frame, a tile per bar two. The app adds the copies in and out of the GPU. A 60 fps stream leaves 16.7 ms a frame.\n\n| model | compute units | median ms | p90 ms |\n|---|---|---|---|\n")
    let units: [(String, MLComputeUnits)] = [("CPU + GPU", .cpuAndGPU), ("CPU + Neural Engine", .cpuAndNeuralEngine)]
    for (res, url) in models {
        for (name, u) in units {
            let model = try GeneratedBarsModel(contentsOf: url, computeUnits: u)
            var tile = [UInt8](repeating: 128, count: model.tileBytes)
            var times: [Double] = []
            for i in 0..<35 {
                for j in stride(from: 3, to: tile.count, by: 4) { tile[j] = (j / 4) % res < res / 3 ? 0 : 255 }
                let start = Date()
                try tile.withUnsafeMutableBufferPointer { try model.fill($0.baseAddress!) }
                if i >= 5 { times.append(Date().timeIntervalSince(start) * 1000) }
            }
            let s = times.sorted()
            r.add("| MI-GAN \(res) | \(name) | \(f2(s[s.count / 2])) | \(f2(s[Int(Double(s.count - 1) * 0.9)])) |\n")
            r.note("gen", "MI-GAN \(res), \(name): \(f2(s[s.count / 2])) ms per run")
        }
    }
    r.add("\n")

    // MARK: Pictures
    var material: [(String, RGBAImage)] = loadCaptures()
    let examples = URL(fileURLWithPath: "build/migan/MI-GAN/examples/places2_512_object/images")
    for name in ["1", "5", "9", "12", "16", "19"] {
        if let img = RGBAImage(png: examples.appendingPathComponent("\(name).png")) { material.append(("photo\(name)", centreCrop16x9(img))) }
    }
    for (name, scene) in Scene.stills().prefix(2) { material.append((name, Synthetic.frame(scene, t: 0, width: 960, height: 540))) }
    r.add("### Pictures\n\n\(material.count) frames (captures from the app if there are any, photographs from the MI-GAN repository cropped to 16:9, generated scenes with a HUD). Per screen one sheet per model and tile count; `*-tiles.png` shows what the network was given and what it returned.\n\n")
    let dir = outDir.appendingPathComponent("generated", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for variant in variants {
        let res = variant.resolution
        let model = try GeneratedBarsModel(contentsOf: urls[res]!, computeUnits: .cpuAndGPU)
        for screen in genScreens {
            var rows: [RGBAImage] = [], tileRows: [RGBAImage] = []
            for (_, img) in material {
                guard let layout = SpatialFillGeneratedReference.layout(sourceWidth: img.width, sourceHeight: img.height, width: screen.width, height: screen.height, tiles: variant.tiles) else { continue }
                let (tiles, filled) = try fill(img, layout: layout, model: model)
                rows.append(SpatialFillGeneratedReference.render(img, width: screen.width, height: screen.height, filled: filled, layout: layout, resolution: res))
                tileRows.append(tileSheet(tiles, filled, resolution: res))
            }
            guard !rows.isEmpty else { continue }
            try stack(rows).writePNG(to: dir.appendingPathComponent("\(screen.name)-\(variant.name)-sheet.png"))
            try stack(Array(tileRows.prefix(4))).writePNG(to: dir.appendingPathComponent("\(screen.name)-\(variant.name)-tiles.png"))
            r.add("- `generated/\(screen.name)-\(variant.name)-sheet.png`\n")
        }
    }
    r.add("\n")

}

/// A stretch of a clip for the frame-to-frame tables: 30 runs of the network from `start`, every `step`th frame
/// of a 60 fps stream (2: the network only keeps up with every other frame), with noise in blocks of `block`
/// source pixels on top of the per-pixel noise (0: none).
private struct Stretch { let name: String, clip: Int, start: Double, step: Int, block: Int, slow: Double? }

/// One run: the tiles the network was given, what it returned, and the picture's edge strip as shown.
private struct Run { let tiles: [UInt8], filled: [UInt8], edge: [UInt8] }

private struct Steadiness {
    var edge = 0.0, raw = 0.0, shown = 0.0, smoothedRaw = 0.0, smoothedShown = 0.0, kept = 0.0
    /// How far the smoothed bar as shown is from the unsmoothed one: mean over the runs, the worst run, and the
    /// run at `at` (the first after a cut).
    var lag = 0.0, worstLag = 0.0, lagAt = 0.0, keptAt = 0.0
    /// How much nearer the smoothed bar is to the previous run's unsmoothed bar than to this run's: above 0 it
    /// is showing the past (a trail), at or below 0 it is only the flicker that is gone.
    var behind = 0.0
}

private func meanAbs(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var s = 0; for i in 0..<a.count { s += abs(Int(a[i]) - Int(b[i])) }; return Double(s) / Double(max(a.count, 1))
}

/// The left (or top) bar as shown on `screen`, and the network's own pixels of it.
private func bars(_ filled: [UInt8], layout: GeneratedBarsLayout, screen: Screen, picture: Int, resolution res: Int) -> (shown: [UInt8], raw: [UInt8]) {
    let pyr = SpatialFillGeneratedReference.pyramids(filled: filled, resolution: res)
    let barPx = (screen.width - picture) / 2
    var shown: [UInt8] = [], raw: [UInt8] = []
    shown.reserveCapacity(barPx * screen.height * 3)
    for y in 0..<screen.height { for x in 0..<barPx {
        let u = (Double(x) + 0.5 - Double(barPx)) / Double(picture), v = (Double(y) + 0.5) / Double(screen.height)
        let c = SpatialFillGeneratedReference.barColour(u, v, source: nil, pyramids: pyr, layout: layout, look: GeneratedBarsLook(), resolution: res)
        for k in 0..<3 { shown.append(UInt8(min(max(c[k].rounded(), 0), 255))) }
    } }
    let hole = Int(layout.bar / layout.span * Double(res))
    for y in 0..<res { for x in 0..<hole { for c in 0..<3 { raw.append(filled[(y * res + x) * 4 + c]) } } }
    return (shown, raw)
}

private func steadiness(_ runs: [Run], _ smoothing: GeneratedBarsSmoothing, layout: GeneratedBarsLayout, screen: Screen, resolution res: Int, at: Int) -> Steadiness {
    let smoother = GeneratedBarsSmoother(smoothing)
    var out = Steadiness()
    var previous: (edge: [UInt8], plain: (shown: [UInt8], raw: [UInt8]), smooth: (shown: [UInt8], raw: [UInt8]))?
    for (i, run) in runs.enumerated() {
        var smoothed = run.filled
        smoother.smooth(input: run.tiles, filled: &smoothed, layout: layout, resolution: res)
        let plain = bars(run.filled, layout: layout, screen: screen, picture: 960, resolution: res)
        let smooth = bars(smoothed, layout: layout, screen: screen, picture: 960, resolution: res)
        let lag = meanAbs(smooth.shown, plain.shown)
        out.lag += lag; out.worstLag = max(out.worstLag, lag)
        if i == at { out.lagAt = lag; out.keptAt = Double(smoother.lastKeep) }
        if let p = previous {
            out.edge += meanAbs(run.edge, p.edge)
            out.raw += meanAbs(plain.raw, p.plain.raw); out.shown += meanAbs(plain.shown, p.plain.shown)
            out.smoothedRaw += meanAbs(smooth.raw, p.smooth.raw); out.smoothedShown += meanAbs(smooth.shown, p.smooth.shown)
            out.kept += Double(smoother.lastKeep)
            out.behind += lag - meanAbs(smooth.shown, p.plain.shown)
        }
        previous = (run.edge, plain, smooth)
    }
    let n = Double(max(runs.count - 1, 1))
    out.edge /= n; out.raw /= n; out.shown /= n; out.smoothedRaw /= n; out.smoothedShown /= n; out.kept /= n; out.behind /= n
    out.lag /= Double(max(runs.count, 1))
    return out
}

/// Section steady: how much the generated bars change from frame to frame, with and without the smoothing, and
/// what the smoothing holds back.
func runSteadiness(_ r: Report) throws {
    let url = URL(fileURLWithPath: "Models/MIGAN256.mlmodelc")
    guard FileManager.default.fileExists(atPath: url.path) else {
        print("  no model in Models/ (scripts/spatial-fill/migan/setup.sh): skipped")
        return
    }
    let variants = [Variant(resolution: 256, tiles: 1), Variant(resolution: 256, tiles: 2)], urls = [256: url]
    r.add("## Generated bars, frame to frame\n\n")
    let screen = genScreens[0], clips = standardClips(), count = 30, cutRun = 15
    let stretches = [
        Stretch(name: "static", clip: 0, start: 0, step: 1, block: 0, slow: nil),
        Stretch(name: "static, blocky noise", clip: 0, start: 0, step: 1, block: 8, slow: nil),
        Stretch(name: "static, blocky noise, 30 Hz", clip: 0, start: 0, step: 2, block: 8, slow: nil),
        Stretch(name: "walker", clip: 2, start: 0, step: 1, block: 0, slow: nil),
        Stretch(name: "walker, blocky noise", clip: 2, start: 0, step: 1, block: 8, slow: nil),
        Stretch(name: "slow pan", clip: 1, start: 0, step: 1, block: 8, slow: 0.01),
        Stretch(name: "pan", clip: 1, start: 0, step: 1, block: 0, slow: nil),
        Stretch(name: "cut", clip: 3, start: 2 - Double(cutRun) / 60, step: 1, block: 8, slow: nil),
        Stretch(name: "cut, 30 Hz", clip: 3, start: 2 - Double(cutRun) / 30, step: 2, block: 8, slow: nil),
        Stretch(name: "lopsided cut", clip: 4, start: 2 - Double(cutRun) / 60, step: 1, block: 8, slow: nil),
    ]
    var material: [(variant: Variant, stretch: Stretch, layout: GeneratedBarsLayout, runs: [Run])] = []
    for variant in variants {
        let res = variant.resolution
        let model = try GeneratedBarsModel(contentsOf: urls[res]!, computeUnits: .cpuAndGPU)
        for stretch in stretches {
            var runs: [Run] = [], layout: GeneratedBarsLayout?
            for i in 0..<count {
                let t = stretch.start + Double(i * stretch.step) / 60
                var scene = clips[stretch.clip].scene(t)
                if let slow = stretch.slow { scene.pan = slow }
                let img = noisy(Synthetic.frame(scene, t: t, width: 960, height: 540), frame: i * stretch.step, block: stretch.block)
                guard let l = SpatialFillGeneratedReference.layout(sourceWidth: img.width, sourceHeight: img.height, width: screen.width, height: screen.height, tiles: variant.tiles) else { continue }
                layout = l
                let (tiles, filled) = try fill(img, layout: l, model: model)
                let barPx = (screen.width - 960) / 2
                var edge: [UInt8] = []
                for y in 0..<img.height { for x in 0..<barPx { for c in 0..<3 { edge.append(img.pixels[(y * img.width + x) * 4 + c]) } } }
                runs.append(Run(tiles: tiles, filled: filled, edge: edge))
            }
            if let layout { material.append((variant, stretch, layout, runs)) }
        }
    }

    let chosen = GeneratedBarsSmoothing()
    r.add("### Change from frame to frame\n\n\(count) runs of the network on a 60 fps clip at 21:9, ±1.5 % noise per pixel and frame; \"blocky noise\" adds ±1 % per 8 × 8 block (what a codec leaves, and what survives the tile's reduction); \"30 Hz\" is every other frame (the network not keeping up). Mean absolute change between consecutive runs, in 8-bit steps: the picture's own edge strip (as wide as the bar), the network's output in the bar and the bar as shown (blurred and dimmed), each as the network returns it and smoothed (`GeneratedBarsSmoother`: keep \(f2(Double(chosen.keep))), still \(f2(Double(chosen.still))), moved \(f2(Double(chosen.moved))), whole tile \(f2(Double(chosen.cutStill)))…\(f2(Double(chosen.cutMoved)))). \"kept\" is the mean share of the previous bar that was kept.\n\n| tiles | clip | picture edge | output | output, smoothed | shown | shown, smoothed | shown / picture | smoothed / picture | kept |\n|---|---|---|---|---|---|---|---|---|---|\n")
    var results: [Steadiness] = []
    for m in material {
        let s = steadiness(m.runs, chosen, layout: m.layout, screen: screen, resolution: m.variant.resolution, at: cutRun)
        results.append(s)
        r.add("| \(m.variant.tiles) | \(m.stretch.name) | \(f2(s.edge)) | \(f2(s.raw)) | \(f2(s.smoothedRaw)) | \(f2(s.shown)) | \(f2(s.smoothedShown)) | \(f2(s.shown / max(s.edge, 1e-9))) | \(f2(s.smoothedShown / max(s.edge, 1e-9))) | \(f2(s.kept)) |\n")
    }
    r.add("\n### Trails\n\nHow far the smoothed bar as shown is from the unsmoothed one of the same run (mean absolute difference, 8-bit steps): what smoothing holds back. Run \(cutRun) is the first after the cut in the cut clips; there it has to be 0. On a still shot the lag is the flicker that was taken out, so \"behind\" tells the two apart: the lag less the smoothed bar's distance to the previous run's unsmoothed bar, above 0 when the bar shows the past rather than this run. For scale, \"shown\" is how much the unsmoothed bar changes from run to run.\n\n| tiles | clip | shown | mean lag | worst lag | behind | lag at run \(cutRun) | kept at run \(cutRun) |\n|---|---|---|---|---|---|---|---|\n")
    for (m, s) in zip(material, results) {
        r.add("| \(m.variant.tiles) | \(m.stretch.name) | \(f2(s.shown)) | \(f2(s.lag)) | \(f2(s.worstLag)) | \(f2(s.behind)) | \(f2(s.lagAt)) | \(f2(s.keptAt)) |\n")
        if m.stretch.name.contains("cut") {
            r.check("gen", "\(m.variant.tiles) tile(s), \(m.stretch.name): nothing of the old shot in the first run after the cut", s.lagAt == 0)
        }
    }

    // What the constants were chosen from.
    var candidates: [(String, GeneratedBarsSmoothing)] = [("chosen", chosen)]
    for keep in [Float(0.7), 0.9] { var c = chosen; c.keep = keep; candidates.append(("keep \(keep)", c)) }
    for (still, moved) in [(Float(0.5), Float(1.5)), (2, 6), (4, 12)] {
        var c = chosen; c.still = still; c.moved = moved; candidates.append(("still \(still), moved \(moved)", c))
    }
    let shownFor = ["static, blocky noise", "walker, blocky noise"], lagFor = ["walker, blocky noise", "slow pan", "pan"]
    r.add("\n### Constants\n\nOne tile. Smoothed bar's change over the picture's (lower is steadier), and the worst lag (lower is fewer trails).\n\n| constants | " + shownFor.map { "\($0): smoothed / picture" }.joined(separator: " | ") + " | " + lagFor.map { "\($0): worst lag" }.joined(separator: " | ") + " |\n|" + String(repeating: "---|", count: 1 + shownFor.count + lagFor.count) + "\n")
    for (name, c) in candidates {
        var row = "| \(name) |"
        var byName: [String: Steadiness] = [:]
        for m in material where m.variant.tiles == 1 && (shownFor + lagFor).contains(m.stretch.name) {
            byName[m.stretch.name] = steadiness(m.runs, c, layout: m.layout, screen: screen, resolution: m.variant.resolution, at: cutRun)
        }
        for n in shownFor { row += " \(byName[n].map { f2($0.smoothedShown / max($0.edge, 1e-9)) } ?? "–") |" }
        for n in lagFor { row += " \(byName[n].map { f2($0.worstLag) } ?? "–") |" }
        r.add(row + "\n")
    }

    // The smoothing's own cost.
    if let m = material.first {
        let smoother = GeneratedBarsSmoother(chosen)
        var times: [Double] = []
        for _ in 0..<10 {
            for run in m.runs {
                var filled = run.filled
                let start = DispatchTime.now().uptimeNanoseconds
                smoother.smooth(input: run.tiles, filled: &filled, layout: m.layout, resolution: m.variant.resolution)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
        }
        let s = times.sorted()
        r.add("\nThe smoothing itself, one tile of 256²: median \(f3(s[s.count / 2])) ms, 90th percentile \(f3(s[Int(Double(s.count - 1) * 0.9)])) ms per run (\(s.count) runs, this process).\n")
        r.note("gen", "smoothing: \(f3(s[s.count / 2])) ms per run")
    }
    r.add("\n")
}
