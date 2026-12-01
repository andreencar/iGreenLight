import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Spatial Fill (experimental): fill a screen wider than the picture with the whole picture, keeping the middle
// close to its true shape and stretching the sides more. The mapping is a 1D lookup table along the axis that is
// expanded: node i holds, for the output position i / (count − 1) across the screen, the horizontal position in
// the picture (both 0…1). The present pass interpolates it per pixel.
//
// Milestone 0 has one fixed, content-independent warp ("panoramic", the curve wide-screen TVs have long used
// for 4:3 material). The content-aware solver of later milestones writes the same table, so the GPU side, the
// tests and the comparison harness stay as they are.
//
// This file uses Foundation, CoreGraphics and ImageIO only: `scripts/spatial-fill/` compiles it on its own.

/// What Spatial Fill does when the screen is wider than the picture.
enum SpatialFillMode: String, CaseIterable, Identifiable, Codable {
    case off, panoramic, smart, smartAlt, generated, generatedFine, generated2
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off (use the Scaling setting)"
        case .panoramic: "Panoramic (fixed warp)"
        case .smart: "Smart (follows the picture)"
        case .smartAlt: "Smart, alternative analysis"
        case .generated: "Generated bars (MI-GAN)"
        case .generatedFine: "Generated bars, finer (MI-GAN 512, 2× cost)"
        case .generated2: "Generated bars, a tile per bar (2× cost)"
        }
    }
    /// Both Smart modes: the same warp, tracking and HUD protection; only the analysis differs.
    var isSmart: Bool { self == .smart || self == .smartAlt }
    /// The picture keeps its true shape and a network paints the bars (`SpatialFillGenerated.swift`).
    var isGenerated: Bool { self == .generated || self == .generatedFine || self == .generated2 }
}

struct SpatialFillLUT: Equatable {
    /// Nodes in the table; matches the shader's fixed array.
    static let nodeCount = 257
    /// Output position → picture position, `nodeCount` values from 0 to 1, never decreasing.
    var nodes: [Float]

    /// The picture's width-to-height ratio over the screen's, at least 1: how much wider the screen is.
    static func expansion(sourceAspect: Double, screenAspect: Double) -> Double {
        max(screenAspect / max(sourceAspect, 1e-6), 1)
    }

    /// How much taller the screen is than the picture (at least 1), for vertical fill.
    static func verticalExpansion(sourceAspect: Double, screenAspect: Double) -> Double {
        max(sourceAspect / max(screenAspect, 1e-6), 1)
    }

    /// Vertical fill goes up to this: a 16:10 laptop (×1.11–1.15) or a 4:3 tablet (×1.33), not a phone held
    /// upright (×3.9), where filling the height would distort far too much; that keeps Fit.
    static let maxVerticalExpansion = 1.36

    static var identity: SpatialFillLUT {
        SpatialFillLUT(nodes: (0..<nodeCount).map { Float($0) / Float(nodeCount - 1) })
    }

    /// Picture position for output position `u` (0…1), by linear interpolation between nodes, as the shader does it.
    func sourceX(_ u: Double) -> Double {
        let n = Double(nodes.count - 1)
        let t = min(max(u, 0), 1) * n
        let i = min(Int(t), nodes.count - 2)
        let f = t - Double(i)
        return Double(nodes[i]) * (1 - f) + Double(nodes[i + 1]) * f
    }

    /// Horizontal stretch at output position `u` relative to the vertical scale: 1 is the picture's true shape,
    /// 2 twice as wide as it should be. `expansion` as in `expansion(sourceAspect:screenAspect:)`.
    func stretch(at u: Double, expansion: Double) -> Double {
        let h = 1.0 / Double((nodes.count - 1) * 4)
        let a = max(u - h, 0), b = min(u + h, 1)
        let dx = sourceX(b) - sourceX(a)
        return dx > 1e-9 ? expansion * (b - a) / dx : .infinity
    }
}

/// What the present pass needs: the table for most of the picture, and in HUD rows a second table that keeps
/// the HUD at its true shape and anchored to the screen edge, blended in per row band (`rows`, top to bottom).
/// Blending two monotone tables keeps every row monotone.
///
/// `vertical`: the screen is taller than the picture, and the tables map screen height to picture height; the
/// row weights then go across the width. Everything else is the same with the axes swapped.
struct SpatialFillMapping: Equatable {
    static let rowCount = 64
    var lut: SpatialFillLUT
    var hudLUT: SpatialFillLUT?
    var rows: [Float] = [Float](repeating: 0, count: SpatialFillMapping.rowCount)
    var vertical = false

    init(lut: SpatialFillLUT, hudLUT: SpatialFillLUT? = nil, rows: [Float]? = nil, vertical: Bool = false) {
        self.lut = lut; self.hudLUT = hudLUT; self.vertical = vertical
        if let rows { self.rows = rows }
    }

    /// Weight of the HUD table at picture height `v` (0 top … 1 bottom), linear between row-band centres.
    func rowWeight(_ v: Double) -> Double {
        guard hudLUT != nil else { return 0 }
        let n = Double(rows.count)
        let t = min(max(v * n - 0.5, 0), n - 1)
        let i = min(Int(t), rows.count - 2), f = t - Double(i)
        return Double(rows[i]) * (1 - f) + Double(rows[i + 1]) * f
    }

    /// Picture position along the filled axis for screen position `u` along it, at `v` across it (both 0…1).
    func sourceX(_ u: Double, _ v: Double) -> Double {
        let a = lut.sourceX(u)
        guard let h = hudLUT else { return a }
        let w = rowWeight(v)
        return w > 0 ? a + (h.sourceX(u) - a) * w : a
    }
}

/// The fixed panoramic warp. The slope of picture position over output position is `A − B·(2|u − ½|)^p`:
/// flat in the middle (stretch `centreStretch`), falling off towards the sides, with an integral of 1 so the
/// whole picture is shown. Where a true 1:1 middle would stretch the sides past `maxEdgeStretch`, the middle
/// takes a little stretch too (any expansion is shared between them; there is no free lunch at 32:9).
struct PanoramicWarp: Equatable {
    var expansion: Double
    /// Shape of the falloff: 2 is a parabola.
    var power: Double = 2
    var centreStretch: Double
    var edgeStretch: Double

    /// `maxEdgeStretch` defaults to 1.5 × the expansion: 2× at 21:9 from 16:9, 3× at 32:9.
    init(expansion: Double, power: Double = 2, maxEdgeStretch: Double? = nil) {
        let r = max(expansion, 1), p = power
        let e = max(maxEdgeStretch ?? 1.5 * r, r)
        // Slope at the edge k_e = (p + 1) − p·A with A = r / s_c, and the edge stretch is r / k_e. Solve for s_c.
        var s = p * r / ((p + 1) - r / e)
        s = min(max(s, 1), r)
        self.expansion = r
        self.power = p
        centreStretch = s
        let ke = (p + 1) - p * r / s
        edgeStretch = ke > 1e-9 ? r / ke : .infinity
    }

    /// Picture position for output position `u`.
    func sourceX(_ u: Double) -> Double {
        let r = expansion, p = power
        let a = r / centreStretch, b = (a - 1) * (p + 1)
        let t = min(max(u, 0), 1) - 0.5
        let x = 0.5 + a * t - b * (t < 0 ? -1 : 1) * pow(2 * abs(t), p + 1) / (2 * (p + 1))
        return min(max(x, 0), 1)
    }

    var lut: SpatialFillLUT {
        let n = SpatialFillLUT.nodeCount
        return SpatialFillLUT(nodes: (0..<n).map { Float(sourceX(Double($0) / Double(n - 1))) })
    }
}

// MARK: - CPU reference renderer (tests and the offline harness)

/// An 8-bit RGBA picture in memory, rows top to bottom.
struct RGBAImage {
    var width: Int, height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int, pixels: [UInt8]? = nil) {
        self.width = width; self.height = height
        self.pixels = pixels ?? [UInt8](repeating: 0, count: width * height * 4)
    }

    /// Bilinear read at a pixel-centre coordinate system (x in 0…width), clamped to the edge like the GPU sampler.
    func sample(_ x: Double, _ y: Double) -> SIMD4<Double> {
        let fx = min(max(x - 0.5, 0), Double(width - 1)), fy = min(max(y - 0.5, 0), Double(height - 1))
        let x0 = Int(fx), y0 = Int(fy), x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let ax = fx - Double(x0), ay = fy - Double(y0)
        func px(_ x: Int, _ y: Int) -> SIMD4<Double> {
            let i = (y * width + x) * 4
            return SIMD4(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2]), Double(pixels[i + 3]))
        }
        let top = px(x0, y0) * (1 - ax) + px(x1, y0) * ax
        let bottom = px(x0, y1) * (1 - ax) + px(x1, y1) * ax
        return top * (1 - ay) + bottom * ay
    }

    mutating func set(_ x: Int, _ y: Int, _ c: SIMD4<Double>) {
        let i = (y * width + x) * 4
        for k in 0..<4 { pixels[i + k] = UInt8(min(max(c[k].rounded(), 0), 255)) }
    }

    // MARK: PNG

    init?(png url: URL) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        self.init(cgImage: image)
    }

    init?(cgImage image: CGImage) {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        self.init(width: w, height: h, pixels: px)
    }

    var cgImage: CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    func writePNG(to url: URL) throws {
        guard let image = cgImage,
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// The layouts the harness compares: the three existing Scaling modes and the Spatial Fill warp.
enum SpatialFillBaseline: String, CaseIterable {
    case fit, zoom, stretch, panoramic, smart
}

enum SpatialFillReference {
    /// Draws `source` into a `width` × `height` screen the way the present pass would (bilinear, black bars).
    /// `lut` replaces the table the warp baselines would compute (`.smart` computes one from the frame alone).
    static func render(_ source: RGBAImage, width: Int, height: Int, baseline: SpatialFillBaseline,
                       lut given: SpatialFillLUT? = nil, mapping: SpatialFillMapping? = nil,
                       params: SpatialFillParams = SpatialFillParams()) -> RGBAImage {
        var out = RGBAImage(width: width, height: height)
        let sw = Double(source.width), sh = Double(source.height), dw = Double(width), dh = Double(height)
        let rh = SpatialFillLUT.expansion(sourceAspect: sw / sh, screenAspect: dw / dh)
        let rv = SpatialFillLUT.verticalExpansion(sourceAspect: sw / sh, screenAspect: dw / dh)
        let vertical = rh <= 1.001 && rv > 1.001 && rv <= SpatialFillLUT.maxVerticalExpansion
        let r = vertical ? rv : rh
        var lut: SpatialFillLUT?
        if r > 1.001 && (rh > 1.001 || vertical) {
            switch baseline {
            case .panoramic: lut = mapping?.lut ?? given ?? PanoramicWarp(expansion: r).lut
            case .smart:
                let (aw, ah) = LumaImage.analysisSize(sourceWidth: source.width, sourceHeight: source.height)
                let l = source.luma(width: aw, height: ah)
                lut = mapping?.lut ?? given ?? SpatialFillWarpBuilder.lut(for: vertical ? l.transposed() : l, expansion: r, params: params)
            default: break
            }
        }
        // Content rect in screen pixels, as `MetalVideoRenderer.render` lays it out.
        var cw = dw, ch = dh
        switch baseline {
        case .fit: let s = min(dw / sw, dh / sh); cw = sw * s; ch = sh * s
        case .zoom: let s = max(dw / sw, dh / sh); cw = sw * s; ch = sh * s
        case .stretch: break
        case .panoramic, .smart: if lut == nil { let s = min(dw / sw, dh / sh); cw = sw * s; ch = sh * s }
        }
        let ox = (dw - cw) / 2, oy = (dh - ch) / 2
        for y in 0..<height {
            let v = (Double(y) + 0.5 - oy) / ch
            for x in 0..<width {
                var u = (Double(x) + 0.5 - ox) / cw
                if u < 0 || u > 1 || v < 0 || v > 1 { out.set(x, y, SIMD4(0, 0, 0, 255)); continue }
                var sv = v
                if vertical, lut != nil {
                    sv = mapping.map { $0.sourceX(v, u) } ?? lut!.sourceX(v)
                } else if let mapping, lut != nil { u = mapping.sourceX(u, v) }
                else if let lut { u = lut.sourceX(u) }
                var c = source.sample(u * sw, sv * sh)
                c[3] = 255
                out.set(x, y, c)
            }
        }
        return out
    }

    /// Numbers that say how a layout treats the picture, for the harness report.
    struct Metrics {
        /// Stretch at the centre of the screen.
        var middleStretch: Double
        /// Largest stretch over the middle half of the screen width (1 = true shape).
        var centreStretch: Double
        /// Smallest stretch over the middle half (below 1: squeezed).
        var centreMinStretch: Double = 1
        /// Largest stretch anywhere in the picture.
        var maxStretch: Double
        /// Largest change of stretch per 1 % of screen width: how abruptly it bends.
        var maxStretchSlope: Double
        /// Share of the picture's area that is on screen.
        var visibleFraction: Double
        /// Share of the screen covered by the picture.
        var screenCoverage: Double
    }

    static func metrics(sourceAspect: Double, screenAspect: Double, baseline: SpatialFillBaseline) -> Metrics {
        let r = SpatialFillLUT.expansion(sourceAspect: sourceAspect, screenAspect: screenAspect)
        let narrower = screenAspect < sourceAspect   // the screen is taller than the picture
        switch baseline {
        case .fit:
            return Metrics(middleStretch: 1, centreStretch: 1, maxStretch: 1, maxStretchSlope: 0, visibleFraction: 1,
                           screenCoverage: narrower ? screenAspect / sourceAspect : 1 / r)
        case .zoom:
            return Metrics(middleStretch: 1, centreStretch: 1, maxStretch: 1, maxStretchSlope: 0,
                           visibleFraction: narrower ? screenAspect / sourceAspect : 1 / r, screenCoverage: 1)
        case .stretch:
            let s = narrower ? sourceAspect / screenAspect : r
            return Metrics(middleStretch: s, centreStretch: s, centreMinStretch: s, maxStretch: s, maxStretchSlope: 0, visibleFraction: 1, screenCoverage: 1)
        case .panoramic, .smart:
            guard r > 1 else { return metrics(sourceAspect: sourceAspect, screenAspect: screenAspect, baseline: .fit) }
            return metrics(lut: PanoramicWarp(expansion: r).lut, expansion: r)
        }
    }

    /// Metrics of any warp table, from the stretch of each of its intervals (the table is linear between
    /// nodes, so that is exact); the slope is between neighbouring intervals, per 1 % of the screen width.
    static func metrics(lut: SpatialFillLUT, expansion r: Double) -> Metrics {
        let n = lut.nodes.count - 1, du = 1 / Double(n)
        let stretch = (0..<n).map { i -> Double in
            let dx = Double(lut.nodes[i + 1] - lut.nodes[i])
            return dx > 1e-9 ? r * du / dx : .infinity
        }
        var centre = 0.0, centreMin = Double.infinity, slope = 0.0
        for i in 0..<n {
            let u = (Double(i) + 0.5) * du
            if abs(u - 0.5) <= 0.25 { centre = max(centre, stretch[i]); centreMin = min(centreMin, stretch[i]) }
            if i > 0 { slope = max(slope, abs(stretch[i] - stretch[i - 1]) / (du * 100)) }
        }
        return Metrics(middleStretch: (stretch[n / 2 - 1] + stretch[n / 2]) / 2, centreStretch: centre, centreMinStretch: centreMin,
                       maxStretch: stretch.max() ?? r, maxStretchSlope: slope, visibleFraction: 1, screenCoverage: 1)
    }
}
