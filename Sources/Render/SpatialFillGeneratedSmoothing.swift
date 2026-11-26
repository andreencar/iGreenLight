import Accelerate
import Foundation

// Spatial Fill, generated bars: keeping the bars steady from one run of the network to the next.
//
// The network has no memory. On a still shot the little that changes in what it is given (compression noise)
// changes what it paints, and the bars shimmer beside a picture that doesn't. So each new result is blended with
// what was shown before, by a weight that depends only on how much the picture next to the bar has changed:
//
// - The tile the network is given is reduced to a 32 × 32 grid of cell means (noise averages out of a cell,
//   movement doesn't), and compared with a reference grid that is smoothed along with the bars. The reference
//   is what the shown bars were painted from, so a slow drift adds up in the comparison until it counts.
// - Per line across the bar, the change is the largest of the picture's cells within a quarter of the tile of
//   the seam, on that line and its two neighbours. Up to `still` the bar keeps `keep` of what was shown; from
//   `moved` on it keeps nothing, and that line of the bar is the network's new picture, byte for byte.
// - The mean change of the whole tile scales every line's weight, to nothing from `cutMoved` on: a cut or a pan
//   resets the whole bar at once, whatever a single line happens to look like.
//
// Nothing counts frames: a run that was skipped because the network was busy only makes the next comparison
// larger. A new layout (another screen shape, another number of tiles) starts from nothing.
//
// Foundation and Accelerate only: `scripts/spatial-fill/` compiles this file on its own. vDSP throughout, as in
// `GeneratedBarsModel`, so an unoptimised build costs the same.

/// The constants of the smoothing. Changes are in 8-bit steps of a cell's mean colour.
struct GeneratedBarsSmoothing: Equatable {
    /// Share of the previously shown bar kept where the picture beside it is still.
    var keep: Float = 0.85
    /// Change next to the bar up to which it counts as still, and from which nothing is kept.
    var still: Float = 1.0
    var moved: Float = 3.0
    /// The same for the mean change of the whole tile (a cut, a pan).
    var cutStill: Float = 2.0
    var cutMoved: Float = 6.0
}

/// Blends each result of the network with what was shown before. One per stream of frames; not thread-safe.
/// Per run: `prepare` with the tiles as the network will be given them, then `apply` to what it returned.
final class GeneratedBarsSmoother {
    var smoothing: GeneratedBarsSmoothing

    /// Of the last run, for the stats overlay and the harness: the mean share kept over the bars' lines (0 after
    /// a cut, `smoothing.keep` on a still shot) and the largest whole-tile change.
    private(set) var lastKeep: Float = 0
    private(set) var lastChange: Float = 0

    private static let grid = 32
    /// How far into the picture from the seam a line looks, in cells.
    private static let reach = 8

    private typealias Floats = UnsafeMutablePointer<Float>

    /// One bar's rectangle in a tile. Only these pixels are ever read back or written.
    private struct Bar {
        var x: Int, y: Int, width: Int, height: Int
        var shown: Floats       // three planes of width × height: what was shown last
        var keep: Floats        // width × height: this run's share of `shown` per pixel
        var anyKeep = false
        var area: Int { width * height }
    }

    private struct Tile {
        var cells: Floats       // three planes of grid × grid means: the reference the shown bar belongs to
        var valid: Floats       // 1 where a cell has enough picture in it to compare
        var bars: [Bar]         // the one at the tile's start (if it has one), then the one at its end
        var wholeKeep: Float = 0
        var hasCells = false, hasShown = false
    }

    private var layout: GeneratedBarsLayout?
    private var r = 0
    private var tiles: [Tile] = []
    private var prepared = false
    // Everything below is one allocation (`memory`), cut up in `allocate`.
    private var memory: Floats?
    private var planes: Floats!, diff: Floats!, rows: Floats!, turned: Floats!, sums: Floats!
    private var means: Floats!, valid: Floats!, change: Floats!, tmp: Floats!, known: Floats!
    private var ones: Floats!, index: Floats!, line: Floats!, worst: Floats!, kept: Floats!

    init(_ smoothing: GeneratedBarsSmoothing = GeneratedBarsSmoothing()) { self.smoothing = smoothing }

    deinit { memory?.deallocate() }

    /// Forgets what was shown: the next result is taken as it is.
    func reset() {
        memory?.deallocate()
        memory = nil
        layout = nil
        tiles = []
        prepared = false
        lastKeep = 0
        lastChange = 0
    }

    /// Before the network runs: `input` is `layout.tiles` tiles of `resolution`² RGBA, alpha 255 where the
    /// picture is known. Works out how much of the shown bars to keep.
    func prepare(input: UnsafePointer<UInt8>, layout: GeneratedBarsLayout, resolution: Int) {
        let g = Self.grid
        guard resolution >= g, resolution % g == 0 else { reset(); return }
        if layout != self.layout || resolution != r || tiles.count != layout.tiles { allocate(layout, resolution) }
        var keepSum: Float = 0, lines = 0
        lastChange = 0
        for k in 0..<layout.tiles {
            reduce(input + k * r * r * 4)
            let had = tiles[k].hasCells
            if had { compare(k) } else {
                tiles[k].cells.update(from: means, count: 3 * g * g)
                tiles[k].valid.update(from: valid, count: g * g)
                tiles[k].hasCells = true
            }
            let (s, n) = weigh(k, layout: layout, fresh: !had)
            keepSum += s; lines += n
        }
        lastKeep = lines > 0 ? keepSum / Float(lines) : 0
        prepared = true
    }

    /// After the network ran: blends `filled` (the same tiles, filled) with what was shown, in place.
    /// Where nothing is kept the bytes are left exactly as they are.
    func apply(to filled: UnsafeMutablePointer<UInt8>) {
        guard prepared else { return }
        prepared = false
        let n = r * r, flags = vImage_Flags(kvImageDoNotTile)
        let top: [Float] = [255, 255, 255, 255], bottom: [Float] = [0, 0, 0, 0]
        for k in tiles.indices {
            for bar in tiles[k].bars {
                let area = bar.area, count = vDSP_Length(area), floatRow = bar.width * 4
                var bytes = vImage_Buffer(data: filled + (k * n + bar.y * r + bar.x) * 4, height: vImagePixelCount(bar.height),
                                          width: vImagePixelCount(bar.width), rowBytes: r * 4)
                func buffer(_ p: Floats) -> vImage_Buffer {
                    vImage_Buffer(data: p, height: vImagePixelCount(bar.height), width: vImagePixelCount(bar.width), rowBytes: floatRow)
                }
                var alpha = buffer(planes + 3 * area)
                var shown = (buffer(bar.shown), buffer(bar.shown + area), buffer(bar.shown + 2 * area))
                guard bar.anyKeep && tiles[k].hasShown else {
                    // Nothing kept: the bytes stay as they are, and are what was shown.
                    vImageConvert_ARGB8888toPlanarF(&bytes, &shown.0, &shown.1, &shown.2, &alpha, top, bottom, flags)
                    continue
                }
                var new = (buffer(planes), buffer(planes + area), buffer(planes + 2 * area))
                vImageConvert_ARGB8888toPlanarF(&bytes, &new.0, &new.1, &new.2, &alpha, top, bottom, flags)
                for c in 0..<3 {
                    let s = bar.shown + c * area, p = planes + c * area
                    vDSP_vsub(p, 1, s, 1, diff, 1, count)              // shown − new
                    vDSP_vma(diff, 1, bar.keep, 1, p, 1, s, 1, count)  // × keep + new
                }
                vImageConvert_PlanarFToARGB8888(&shown.0, &shown.1, &shown.2, &alpha, &bytes, top, bottom, flags)
            }
            tiles[k].hasShown = true
        }
    }

    /// Both steps for tiles in arrays (tests and the harness).
    func smooth(input: [UInt8], filled: inout [UInt8], layout: GeneratedBarsLayout, resolution: Int) {
        precondition(input.count == layout.tiles * resolution * resolution * 4 && filled.count == input.count)
        input.withUnsafeBufferPointer { prepare(input: $0.baseAddress!, layout: layout, resolution: resolution) }
        filled.withUnsafeMutableBufferPointer { apply(to: $0.baseAddress!) }
    }

    // MARK: -

    private func allocate(_ layout: GeneratedBarsLayout, _ resolution: Int) {
        reset()
        let g = Self.grid, cells = g * g, n = resolution * resolution
        self.layout = layout
        r = resolution
        let perTile = 4 * cells + 4 * n
        let total = layout.tiles * perTile + 5 * n + 2 * r * g + 9 * cells + r / g + 2 * r + 2 * g + 1
        let base = Floats.allocate(capacity: total)
        base.initialize(repeating: 0, count: total)
        memory = base
        var next = base
        func take(_ count: Int) -> Floats { defer { next += count }; return next }
        tiles = (0..<layout.tiles).map { k in
            // The bars' pixels along the filled axis: those whose centre is outside the picture.
            let before = -layout.origin(tile: k) / layout.span * Double(r), after = (1 - layout.origin(tile: k)) / layout.span * Double(r)
            let head = min(max(Int((before - 0.5).rounded(.up)), 0), r)
            let tail = min(max(r - Int((after - 0.5).rounded(.down)) - 1, 0), r - head)
            var bars: [Bar] = []
            for (start, length) in [(0, head), (r - tail, tail)] where length > 0 && length < r {
                let (w, h) = layout.vertical ? (r, length) : (length, r)
                bars.append(Bar(x: layout.vertical ? 0 : start, y: layout.vertical ? start : 0, width: w, height: h, shown: take(3 * w * h), keep: take(w * h)))
            }
            return Tile(cells: take(3 * cells), valid: take(cells), bars: bars)
        }
        planes = take(4 * n); diff = take(n)
        rows = take(r * g); turned = take(r * g)
        sums = take(cells); means = take(3 * cells); valid = take(cells); change = take(cells); tmp = take(cells); known = take(cells)
        ones = take(r / g); index = take(r); line = take(r); worst = take(g); kept = take(g + 1)
        for i in 0..<(r / g) { ones[i] = 1 }
        // Where pixel i is between the lines' centres, for `vDSP_vlint` (the table has a line to spare).
        for i in 0..<r { index[i] = min(max((Float(i) + 0.5) * Float(g) / Float(r) - 0.5, 0), Float(g - 1)) }
    }

    /// The sum of one channel of the tile in `planes` per cell, row by row, into `sums`.
    private func cellSums(channel: Int) {
        let g = Self.grid, c = r / g
        vDSP_desamp(planes + channel * r * r, vDSP_Stride(c), ones, rows, vDSP_Length(r * g), vDSP_Length(c))   // r rows of g
        vDSP_mtrans(rows, 1, turned, 1, vDSP_Length(g), vDSP_Length(r))                          // g rows of r
        vDSP_desamp(turned, vDSP_Stride(c), ones, rows, vDSP_Length(g * g), vDSP_Length(c))      // [column][row]
        vDSP_mtrans(rows, 1, sums, 1, vDSP_Length(g), vDSP_Length(g))
    }

    /// `means` and `valid` of a tile: each cell's mean colour over its known pixels (those are zero elsewhere).
    private func reduce(_ tile: UnsafePointer<UInt8>) {
        let g = Self.grid, cells = g * g, count = vDSP_Length(cells), c = r / g, n = r * r
        var bytes = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: tile), height: vImagePixelCount(r), width: vImagePixelCount(r), rowBytes: r * 4)
        func buffer(_ p: Floats) -> vImage_Buffer { vImage_Buffer(data: p, height: vImagePixelCount(r), width: vImagePixelCount(r), rowBytes: r * 4) }
        var p = (buffer(planes), buffer(planes + n), buffer(planes + 2 * n), buffer(planes + 3 * n))
        vImageConvert_ARGB8888toPlanarF(&bytes, &p.0, &p.1, &p.2, &p.3, [255, 255, 255, 255], [0, 0, 0, 0], vImage_Flags(kvImageDoNotTile))
        cellSums(channel: 3)
        // Known pixels per cell; a cell counts when a quarter of it is picture.
        var perPixel: Float = 1 / 255, quarter = -Float(c * c) / 4 + 0.5, big: Float = 1e6, zero: Float = 0, one: Float = 1
        vDSP_vsmul(sums, 1, &perPixel, known, 1, count)
        vDSP_vsadd(known, 1, &quarter, valid, 1, count)
        vDSP_vsmul(valid, 1, &big, valid, 1, count)
        vDSP_vclip(valid, 1, &zero, &one, valid, 1, count)
        vDSP_vclip(known, 1, &one, &big, known, 1, count)             // never divide by nothing
        for ch in 0..<3 {
            cellSums(channel: ch)
            vDSP_vdiv(known, 1, sums, 1, means + ch * cells, 1, count)   // sums / known
            vDSP_vmul(means + ch * cells, 1, valid, 1, means + ch * cells, 1, count)
        }
    }

    /// `change` per cell of `means` against tile `k`'s reference, and the reference moved towards `means` by as
    /// much as the bars will be.
    private func compare(_ k: Int) {
        let g = Self.grid, cells = g * g, count = vDSP_Length(cells), s = smoothing, tile = tiles[k]
        var zero: Float = 0, one: Float = 1, third: Float = 1 / 3
        vDSP_vclr(change, 1, count)
        for ch in 0..<3 {
            vDSP_vsub(means + ch * cells, 1, tile.cells + ch * cells, 1, tmp, 1, count)
            vDSP_vabs(tmp, 1, tmp, 1, count)
            vDSP_vadd(tmp, 1, change, 1, change, 1, count)
        }
        vDSP_vsmul(change, 1, &third, change, 1, count)
        // Only where both have picture; where one has and the other hasn't (the mask changed), that is a change.
        vDSP_vmul(change, 1, valid, 1, change, 1, count)
        vDSP_vmul(change, 1, tile.valid, 1, change, 1, count)
        vDSP_vsub(valid, 1, tile.valid, 1, tmp, 1, count)
        vDSP_vabs(tmp, 1, tmp, 1, count)
        var moved = s.moved
        vDSP_vsma(tmp, 1, &moved, change, 1, change, 1, count)
        // The whole tile's change, over the cells that have picture in either.
        vDSP_vmax(valid, 1, tile.valid, 1, tmp, 1, count)
        var total: Float = 0, either: Float = 0
        vDSP_sve(change, 1, &total, count)
        vDSP_sve(tmp, 1, &either, count)
        let whole = total / max(either, 1)
        lastChange = max(lastChange, whole)
        var wholeKeep = s.keep * (1 - Self.ramp(whole, s.cutStill, s.cutMoved))
        tiles[k].wholeKeep = wholeKeep
        // The reference: each cell kept by its own change.
        let width = max(s.moved - s.still, 1e-6)
        var scale = -1 / width, offset = 1 + s.still / width
        vDSP_vsmsa(change, 1, &scale, &offset, tmp, 1, count)
        vDSP_vclip(tmp, 1, &zero, &one, tmp, 1, count)
        vDSP_vsmul(tmp, 1, &wholeKeep, tmp, 1, count)
        for ch in 0..<3 {
            let a = tile.cells + ch * cells, b = means + ch * cells
            vDSP_vsub(b, 1, a, 1, a, 1, count)             // reference − new
            vDSP_vma(a, 1, tmp, 1, b, 1, a, 1, count)      // × keep + new
        }
        tile.valid.update(from: valid, count: cells)
    }

    private static func ramp(_ x: Float, _ a: Float, _ b: Float) -> Float { min(max((x - a) / max(b - a, 1e-6), 0), 1) }

    /// The bars' `keep` per pixel of tile `k` from `change`. Returns the sum of the lines' shares and how many lines.
    private func weigh(_ k: Int, layout: GeneratedBarsLayout, fresh: Bool) -> (Float, Int) {
        let g = Self.grid, c = r / g, s = smoothing, tile = tiles[k]
        var sum: Float = 0, one: Float = 1
        for (b, bar) in tile.bars.enumerated() {
            tiles[k].bars[b].anyKeep = false
            guard !fresh, tile.wholeKeep > 0 else { continue }
            // The picture's cells next to this bar, the one the seam runs through included.
            let atStart = (layout.vertical ? bar.y : bar.x) == 0, hole = layout.vertical ? bar.height : bar.width
            let first = atStart ? hole / c : max((r - hole - 1) / c - Self.reach + 1, 0)
            let cellCount = vDSP_Length(min(Self.reach, g - first))
            for j in 0..<g {
                if layout.vertical { vDSP_maxv(change + first * g + j, vDSP_Stride(g), worst + j, cellCount) }
                else { vDSP_maxv(change + j * g + first, 1, worst + j, cellCount) }
            }
            var most: Float = 0
            for j in 0..<g {
                let w = max(worst[max(j - 1, 0)], worst[j], worst[min(j + 1, g - 1)])
                kept[j] = tile.wholeKeep * (1 - Self.ramp(w, s.still, s.moved))
                sum += kept[j]
                most = max(most, kept[j])
            }
            kept[g] = kept[g - 1]
            guard most > 0 else { continue }
            tiles[k].bars[b].anyKeep = true
            vDSP_vlint(kept, index, 1, line, 1, vDSP_Length(r), vDSP_Length(g + 1))
            // Bars above and below: every row is the lines' shares. Bars at the sides: every column is.
            if layout.vertical { for i in 0..<bar.height { vDSP_vsmul(line, 1, &one, bar.keep + i * r, 1, vDSP_Length(r)) } }
            else { for i in 0..<bar.width { vDSP_vsmul(line, 1, &one, bar.keep + i, vDSP_Stride(bar.width), vDSP_Length(r)) } }
        }
        return (sum, tile.bars.count * g)
    }
}
