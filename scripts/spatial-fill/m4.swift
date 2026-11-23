// Section m4: a seam-carving index map as a second operator, measured against the table alone.
//
// Seam insertion (Avidan & Shamir 2007) with forward energy (Rubinstein, Shamir & Avidan 2008) widens the
// analysis picture by k columns along k low-energy paths. Stored as an index map (for every column of the
// widened picture and every row, the source column it shows), it composes with the table: the table maps the
// screen onto the widened picture, the map takes it back to the source. Rows differ, which is the point: a
// seam bends around what matters on each row.
//
// Harness only. The app gets it only if it pays off (see the decision rule in runSeams).

import Foundation

/// Per row, the source position (in source pixels, centres at +0.5) of each column of the widened picture.
struct SeamMap {
    var width: Int, widened: Int, rows: [[Double]]

    /// Source x (0…1) for widened x (0…1) on picture row `v` (0…1): linear between column centres.
    func sourceX(_ xi: Double, _ v: Double) -> Double {
        let row = rows[min(max(Int(v * Double(rows.count)), 0), rows.count - 1)]
        let t = min(max(xi * Double(widened) - 0.5, 0), Double(widened - 1))
        let i = min(Int(t), widened - 2), f = t - Double(i)
        return (row[i] * (1 - f) + row[i + 1] * f) / Double(width)
    }

    /// `k` seams of lowest forward energy, found by removing them one at a time from a copy.
    static func insert(_ l: LumaImage, k: Int) -> SeamMap {
        let w = l.width, h = l.height
        var img = l.pixels
        var cols = (0..<h).map { _ in Array(0..<w) }   // original column of each remaining pixel, per row
        var curW = w
        var seamsAt = [[Int]](repeating: [], count: h)  // original columns where a seam was found, per row
        for _ in 0..<k {
            func px(_ y: Int, _ x: Int) -> Float { img[y * w + min(max(x, 0), curW - 1)] }
            var m = [Float](repeating: 0, count: h * curW)
            var back = [Int8](repeating: 0, count: h * curW)
            for y in 0..<h {
                for x in 0..<curW {
                    let cu = abs(px(y, x + 1) - px(y, x - 1))
                    if y == 0 { m[x] = cu; continue }
                    let cl = cu + abs(px(y - 1, x) - px(y, x - 1)), cr = cu + abs(px(y - 1, x) - px(y, x + 1))
                    var best = m[(y - 1) * curW + x] + cu, dir: Int8 = 0
                    if x > 0, m[(y - 1) * curW + x - 1] + cl < best { best = m[(y - 1) * curW + x - 1] + cl; dir = -1 }
                    if x < curW - 1, m[(y - 1) * curW + x + 1] + cr < best { best = m[(y - 1) * curW + x + 1] + cr; dir = 1 }
                    m[y * curW + x] = best; back[y * curW + x] = dir
                }
            }
            var x = 0
            for i in 1..<curW where m[(h - 1) * curW + i] < m[(h - 1) * curW + x] { x = i }
            for y in stride(from: h - 1, through: 0, by: -1) {
                seamsAt[y].append(cols[y][x])
                // Remove pixel x from row y.
                for i in x..<(curW - 1) { img[y * w + i] = img[y * w + i + 1] }
                cols[y].remove(at: x)
                if y > 0 { x += Int(back[y * curW + x]) }
            }
            curW -= 1
        }
        // Widened rows: every source column, and after each seam column a column between it and the next.
        var rows: [[Double]] = []
        for y in 0..<h {
            var counts = [Int](repeating: 0, count: w)
            for c in seamsAt[y] { counts[c] += 1 }
            var row: [Double] = []
            for c in 0..<w {
                row.append(Double(c) + 0.5)
                for j in 0..<counts[c] { row.append(Double(c) + 0.5 + Double(j + 1) / Double(counts[c] + 1)) }
            }
            rows.append(row)
        }
        return SeamMap(width: w, widened: w + k, rows: rows)
    }
}

/// Picture x for screen x `u` on row `v`: table onto the widened picture, then the seam map.
func composed(_ lut: SpatialFillLUT, _ seams: SeamMap?, _ u: Double, _ v: Double) -> Double {
    let xi = lut.sourceX(u)
    return seams.map { $0.sourceX(xi, v) } ?? xi
}

/// Edge-weighted distortion: mean |log stretch| at the screen positions over the picture's edges, weighted by
/// edge strength (0 = edges keep their shape). Plus the share of edge weight stretched more than 1.5×.
func edgeDistortion(_ l: LumaImage, expansion r: Double, map: (Double, Double) -> Double) -> (mean: Double, over: Double) {
    let su = 768, h = l.height
    var total = 0.0, weight = 0.0, over = 0.0
    for y in 1..<(h - 1) {
        let v = (Double(y) + 0.5) / Double(h)
        var last = map(0, v)
        for i in 1...su {
            let u = Double(i) / Double(su)
            let x = map(u, v)
            let dx = x - last
            last = x
            let sx = min(max(Int((x - dx / 2) * Double(l.width)), 1), l.width - 2)
            let gx = l[sx + 1, y] - l[sx - 1, y], gy = l[sx, y + 1] - l[sx, y - 1]
            let g = Double((gx * gx + gy * gy).squareRoot())
            guard dx > 1e-9, g > 0.02 else { continue }
            let stretch = r / Double(su) / dx
            total += g * abs(log(stretch)); weight += g
            if stretch > 1.5 { over += g }
        }
    }
    return weight > 0 ? (total / weight, over / weight) : (0, 0)
}

func runSeams(_ r: Report) throws {
    let screen = screens[0]
    let rr = SpatialFillLUT.expansion(sourceAspect: 16.0 / 9, screenAspect: Double(screen.width) / Double(screen.height))
    let params = SpatialFillStyle.balanced.params
    let k = Int((0.3 * (rr - 1) * 256).rounded())
    let rWide = rr * 256 / Double(256 + k)   // the table then only has to widen the seamed picture the rest of the way
    r.add("## M4: seam map as a second operator\n\nAt \(screen.name), style Balanced. \(k) seams (30 % of the widening) inserted with forward energy on the 256×144 analysis picture; the table widens the seamed picture the rest of the way (×\(f2(rWide)) instead of ×\(f2(rr))).\n\n")

    // Stills: distortion.
    var dA = 0.0, dB = 0.0, oA = 0.0, oB = 0.0
    let stills = Scene.stills()
    for (_, scene) in stills {
        let l = Synthetic.frame(scene, t: 0, width: 512, height: 288).luma(width: 256, height: 144)
        let lutA = SpatialFillWarpBuilder.lut(for: l, expansion: rr, params: params)
        let seams = SeamMap.insert(l, k: k)
        let lutB = SpatialFillWarpBuilder.lut(for: l, expansion: rWide, params: params)
        let a = edgeDistortion(l, expansion: rr) { u, _ in lutA.sourceX(u) }
        let b = edgeDistortion(l, expansion: rr) { composed(lutB, seams, $0, $1) }
        dA += a.mean; dB += b.mean; oA += a.over; oB += b.over
    }
    let n = Double(stills.count)
    dA /= n; dB /= n; oA /= n; oB /= n

    // A sheet: one still, table alone and with seams.
    if let (_, scene) = stills.first {
        let src = Synthetic.frame(scene, t: 0, width: 1280, height: 720)
        let l = src.luma(width: 256, height: 144)
        let lutA = SpatialFillWarpBuilder.lut(for: l, expansion: rr, params: params)
        let seams = SeamMap.insert(l, k: k)
        let lutB = SpatialFillWarpBuilder.lut(for: l, expansion: rWide, params: params)
        let ow = screen.width / 2, oh = screen.height / 2
        func render(_ map: (Double, Double) -> Double) -> RGBAImage {
            var out = RGBAImage(width: ow, height: oh)
            for y in 0..<oh { for x in 0..<ow {
                let v = (Double(y) + 0.5) / Double(oh)
                var c = src.sample(map((Double(x) + 0.5) / Double(ow), v) * 1280, v * 720); c[3] = 255
                out.set(x, y, c)
            } }
            return out
        }
        let name = "m4-seams.png"
        try stack([render { u, _ in lutA.sourceX(u) }, render { composed(lutB, seams, $0, $1) }]).writePNG(to: outDir.appendingPathComponent(name))
        r.add("Table alone (top) and with seams (bottom): [\(name)](\(name))\n\n")
    }

    // Clips: how much the mapping moves from frame to frame (seams recomputed every frame; the table tracked).
    r.add("| clip | table alone: mean / p95 px per frame | with seams: mean / p95 px per frame |\n|---|---|---|\n")
    var worstB = 0.0
    for clip in standardClips() where ["pan", "walker"].contains(clip.name) {
        let frames = analysisFrames(clip).prefix(90)   // 1.5 s
        let ta = SpatialFillTracker(params: params, hud: false), tb = SpatialFillTracker(params: params, hud: false)
        var lastA: [Double]?, lastB: [Double]?
        var movesA: [Double] = [], movesB: [Double] = []
        for (t, l) in frames {
            let la = ta.update(luma: l, at: t, expansion: rr)
            let lb = tb.update(luma: l, at: t, expansion: rWide)
            let seams = SeamMap.insert(l, k: k)
            var xa: [Double] = [], xb: [Double] = []
            for y in stride(from: 4, to: 144, by: 8) { for i in stride(from: 0, through: 256, by: 4) {
                let u = Double(i) / 256, v = (Double(y) + 0.5) / 144
                xa.append(la.sourceX(u)); xb.append(composed(lb, seams, u, v))
            } }
            if let p = lastA, t > 0.5 { movesA.append(contentsOf: zip(p, xa).map { abs($0 - $1) * 1920 }) }
            if let p = lastB, t > 0.5 { movesB.append(contentsOf: zip(p, xb).map { abs($0 - $1) * 1920 }) }
            lastA = xa; lastB = xb
        }
        func stats(_ a: [Double]) -> (Double, Double) {
            let s = a.sorted(); return (a.reduce(0, +) / Double(max(a.count, 1)), s.isEmpty ? 0 : s[Int(Double(s.count - 1) * 0.95)])
        }
        let (ma, pa) = stats(movesA), (mb, pb) = stats(movesB)
        worstB = max(worstB, mb)
        r.add("| \(clip.name) | \(f2(ma)) / \(f2(pa)) | \(f2(mb)) / \(f2(pb)) |\n")
    }
    let gain = dA > 0 ? (dA - dB) / dA : 0
    r.add("\nEdge distortion on the 20 stills (mean |log stretch| over edges, lower is better): table alone \(f3(dA)), with seams \(f3(dB)) (\(pct(gain)) better); edges stretched over 1.5×: \(pct(oA)) → \(pct(oB)).\n\n")
    let adopt = gain >= 0.10 && worstB <= 0.5
    r.add("Decision rule (set before measuring): adopt the seams if they cut edge distortion by at least 10 % **and** the mapping moves no more than 0.5 px per frame on average in the clips. ")
    r.add(adopt ? "**Adopted.**\n\n" : "**Dropped**: \(gain >= 0.10 ? "the distortion gain is real, but seams recomputed per frame move the picture by \(f2(worstB)) px per frame on average (row by row, which shows as shimmer); keeping them still across frames would need the temporal seam coherence of Rubinstein et al. (graph cuts over the video volume), far beyond a per-frame budget." : "they don't reduce the distortion enough to pay for the extra pass.")\n\n")
    r.check("M4", "measured benefit, or a decision to drop it (\(adopt ? "adopted" : "dropped"): distortion −\(pct(gain)), motion \(f2(worstB)) px/frame)", true)
}
