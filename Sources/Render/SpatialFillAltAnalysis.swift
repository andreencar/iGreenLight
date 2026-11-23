import Foundation

// Alternative analysis for Smart Spatial Fill ("Smart (alternative analysis)"), for A/B comparison with the
// default one. Only the analysis differs; the warp, the tracking and the HUD protection are shared.
//
// - Downscale: each analysis pixel is the mean of four bilinear taps a quarter of an analysis pixel either side
//   of its centre (a 2 × 2 box at a 2:1 reduction, sparser at larger ones), into a float image. The video's luma
//   plane is read directly; an RGB source is reduced to Rec. 709 luma and compressed with x / (1 + x), which
//   keeps HDR highlights in range.
// - HUD features, per 8 × 8 cell of the analysis image: the mean gradient |dx| + |dy| (each pixel against its
//   right and lower neighbours), how much the cell's mean luma changed since the last frame, and the mean luma.
//   On the GPU one threadgroup per cell computes them (`spatial_fill_cell_features`); the previous means stay in
//   a buffer for the next frame.
//
// The functions here are the CPU versions of those two passes: the harness uses them, and the tests check the
// GPU against them. Foundation only, like the rest of SpatialFill*.swift.

/// Per cell: mean gradient, change of the mean luma since the previous frame, mean luma.
typealias SpatialFillCellFeature = SIMD3<Float>

enum SpatialFillAltAnalysis {
    /// Cells are 8 × 8 analysis pixels.
    static let cellSize = 8

    static func grid(width: Int, height: Int) -> (cols: Int, rows: Int) { (max(width / cellSize, 1), max(height / cellSize, 1)) }

    /// The features of a `cols` × `rows` grid as those of the picture turned on its side (rows × cols), to go
    /// with `LumaImage.transposed()` for vertical fill.
    static func transposed(_ cells: [SpatialFillCellFeature], cols: Int, rows: Int) -> [SpatialFillCellFeature] {
        var out = cells
        for y in 0..<rows { for x in 0..<cols { out[x * rows + y] = cells[y * cols + x] } }
        return out
    }

    /// The downscale of an RGB picture to `width` × `height` (`compress`: x / (1 + x) after the luma, as for an RGB
    /// source; off mirrors reading a luma plane, which is what a video stream gives).
    static func downscale(_ img: RGBAImage, width w: Int, height h: Int, compress: Bool) -> LumaImage {
        var out = LumaImage(width: w, height: h)
        let sx = Double(img.width) / Double(w), sy = Double(img.height) / Double(h)
        for y in 0..<h { for x in 0..<w {
            var sum = 0.0
            for (ox, oy) in [(-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25)] {
                let c = img.sample((Double(x) + 0.5 + ox) * sx, (Double(y) + 0.5 + oy) * sy)
                let l = (0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]) / 255
                sum += compress ? l / (1 + l) : l
            }
            out[x, y] = Float(sum / 4)
        } }
        return out
    }

    /// The per-cell features of `l`, updating `previousMeans` (one per cell; negative = no previous frame, which
    /// counts as no change).
    static func cellFeatures(_ l: LumaImage, previousMeans: inout [Float]) -> [SpatialFillCellFeature] {
        let (cols, rows) = grid(width: l.width, height: l.height)
        if previousMeans.count != cols * rows { previousMeans = [Float](repeating: -1, count: cols * rows) }
        var out = [SpatialFillCellFeature](repeating: .zero, count: cols * rows)
        let n = Float(cellSize * cellSize)
        for cy in 0..<rows { for cx in 0..<cols {
            var grad: Float = 0, mean: Float = 0
            for j in 0..<cellSize { for i in 0..<cellSize {
                let x = cx * cellSize + i, y = cy * cellSize + j
                let v = l[x, y]
                let right = l[min(x + 1, l.width - 1), y], down = l[x, min(y + 1, l.height - 1)]
                grad += abs(right - v) + abs(down - v)
                mean += v
            } }
            grad /= n; mean /= n
            let c = cy * cols + cx
            let prev = previousMeans[c]
            out[c] = SIMD3(grad, prev < 0 ? 0 : abs(mean - prev), mean)
            previousMeans[c] = mean
        } }
        return out
    }
}
