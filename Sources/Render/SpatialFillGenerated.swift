import Accelerate
import CoreML
import Foundation

// Spatial Fill, "Generated" mode (experimental): the picture keeps its true shape and place (as Fit), and the
// bars beside it are painted by a pretrained inpainting network, MI-GAN (Sargsyan et al., ICCV 2023; Picsart AI
// Research, MIT licence, trained on Places2 photographs), from the current frame alone. Only the bars' own last
// picture is carried from one frame to the next, and only where the picture beside them is still
// (`SpatialFillGeneratedSmoothing.swift`), so nothing can trail.
//
// The network takes a square tile of a fixed size with a mask of what to fill. One run costs about 10 ms on this
// project's reference Mac's GPU (16 ms on its Neural Engine), so the default is one run per frame: a single tile
// with the whole picture squeezed into its middle and both bars to fill at its ends. The alternative is a tile per
// bar, each with the bar and the part of the picture next to it: closer to the shapes the network knows, at twice
// the cost. What comes back is shown in the bars, blurred more the further it is from the picture and a little
// dimmed: the network was trained on photographs at a low resolution, and what it paints is a plausible
// continuation, not detail to look at.
//
// The model is converted by `scripts/spatial-fill/migan/setup.sh` (which see) and is not in the repository.
//
// Foundation, CoreGraphics, Accelerate and CoreML only: `scripts/spatial-fill/` compiles this file on its own.

/// Where the tiles are. Positions along the filled axis are in the picture's own extent along it: 0…1 is the
/// picture, below 0 the first bar (left or top), above 1 the second.
struct GeneratedBarsLayout: Equatable {
    /// The screen is taller than the picture: the bars are above and below it.
    var vertical: Bool
    var sourceAspect: Double
    /// Length of each bar.
    var bar: Double
    /// 1: one tile from the outer end of one bar to the outer end of the other. 2: a tile per bar.
    var tiles: Int
    /// With a tile per bar: how much of the picture each takes in beside its bar.
    var context: Double

    /// A tile per bar is as close to square on screen as the limits allow, so the network sees shapes it knows:
    /// at least as much picture as bar (it needs something to continue), at most seven times as much (a thinner
    /// hole than an eighth of the tile is too few pixels to be worth painting).
    init(expansion: Double, sourceAspect: Double, vertical: Bool, tiles: Int = 1) {
        self.vertical = vertical
        self.sourceAspect = sourceAspect
        self.tiles = tiles == 2 ? 2 : 1
        bar = (max(expansion, 1) - 1) / 2
        let square = (vertical ? sourceAspect : 1 / sourceAspect) - bar
        context = min(max(square, bar), max(7 * bar, 1e-6), 1)
    }

    /// What a tile covers along the filled axis.
    var span: Double { tiles == 2 ? bar + context : 1 + 2 * bar }
    /// The picture's extent along the filled axis and across it, in picture heights.
    var alongHeights: Double { vertical ? 1 : sourceAspect }
    var crossHeights: Double { vertical ? sourceAspect : 1 }

    /// Position along the filled axis of tile coordinate `t` (0…1; tile 0 is the left or top one).
    func position(tile: Int, t: Double) -> Double {
        origin(tile: tile) + t * span
    }

    /// Position of a tile's start.
    func origin(tile: Int) -> Double { tile == 0 ? -bar : 1 - context }

    /// The tile that has the bar at position `along`.
    func tile(at along: Double) -> Int { tiles == 2 && along > 0.5 ? 1 : 0 }

    /// `GeneratedBars` in Shaders.metal: (bar, span, 1 = vertical, the picture's aspect), (start of tile 0, of
    /// tile 1, number of tiles, the tiles' size in pixels) and (blur, dimming, coarsest mip level, fade length).
    func shaderValues(resolution: Int, look: GeneratedBarsLook = GeneratedBarsLook()) -> [SIMD4<Float>] {
        [SIMD4(Float(bar), Float(span), vertical ? 1 : 0, Float(sourceAspect)),
         SIMD4(Float(origin(tile: 0)), Float(origin(tile: 1)), Float(tiles), Float(resolution)),
         SIMD4(Float(look.blur), Float(look.dim), Float(GeneratedBarsLook.coarsestLevel(resolution: resolution)), Float(look.fade))]
    }
}

/// How the generated bars are shown.
struct GeneratedBarsLook: Equatable {
    /// Blur radius per distance from the picture (both in picture heights): 0.12 is a radius of 3 % of the
    /// picture's height a quarter of its height out.
    var blur = 0.12
    /// The vignette: how much darker the bar is at its outer end, the screen's border.
    var dim = 0.6
    /// The way into the bar: over this distance from the picture (in picture heights; at most half the bar) the
    /// bar goes from the picture itself, mirrored at its edge, to what the network painted, so there is no line
    /// where the sharp picture meets the soft paint. Short: a few pixels hide the line, while at 3 % the mirror
    /// image of wires and signs at the picture's edge was plain to see.
    var fade = 0.008

    /// Mip level of a tile `resolution` wide for a point `distance` picture heights from the picture.
    func lod(distance: Double, layout: GeneratedBarsLayout, resolution: Int) -> Double {
        let texel = layout.crossHeights / Double(resolution)
        return min(max(log2(max(blur * distance, 1e-9) / texel), 0), Self.coarsestLevel(resolution: resolution))
    }

    /// Never coarser than 4 × 4 texels.
    static func coarsestLevel(resolution: Int) -> Double { max(log2(Double(resolution)) - 2, 0) }

    func brightness(distance: Double, layout: GeneratedBarsLayout) -> Double {
        let t = min(max(distance / max(layout.bar * layout.alongHeights, 1e-9), 0), 1)
        return 1 - dim * t * t * (3 - 2 * t)
    }

    /// How much of the network's paint (against the mirrored picture) shows `distance` from the picture.
    func paint(distance: Double, layout: GeneratedBarsLayout) -> Double {
        let t = min(max(distance / max(min(fade, 0.5 * layout.bar * layout.alongHeights), 1e-9), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// The HUD, kept out of what the network is given: a minimap or a health bar at the picture's edge is otherwise
/// continued into the bar as a smear of HUD. Where Smart mode's detector (`SpatialFillHUD`) has a box, the tile is
/// marked "to fill" like the bar, so the network paints scene there and continues that. Only the bars are drawn
/// from the tiles: the HUD in the picture on screen is untouched.
struct GeneratedBarsHUDMask: Equatable {
    /// As many boxes as the detector gives (`GeneratedBarsHUD` in Shaders.metal has room for these).
    static let maxBoxes = 8
    /// Each box is grown by this on every side, in picture heights: soft edges and drop shadows reach past the
    /// detector's cells, and a tile pixel next to the box still averages some of it (2 % is over a tile pixel up
    /// to 32:9, where the whole picture is squeezed into half a tile).
    static let margin = 0.02
    /// The most of a tile's picture the boxes may take. Above it that tile isn't masked at all: the network needs
    /// scene to continue, and that much "HUD" at the edges is more likely a menu or a map screen than a HUD (the
    /// detector's own limit, 45 % of its border cells, is looser, and its boxes are bounding boxes).
    static let maxShare = 1.0 / 3

    /// The grown boxes, share of the picture, clipped to it. Empty when no tile is masked.
    private(set) var boxes: [HUDBox] = []
    /// Per tile: whether the boxes are masked in it.
    private(set) var tiles = [false, false]

    static let none = GeneratedBarsHUDMask()

    init() {}

    init(boxes found: [HUDBox], layout: GeneratedBarsLayout) {
        let mx = Self.margin / max(layout.sourceAspect, 1e-6), my = Self.margin
        let grown = found.prefix(Self.maxBoxes).compactMap { b -> HUDBox? in
            let g = HUDBox(x0: max(b.x0 - mx, 0), y0: max(b.y0 - my, 0), x1: min(b.x1 + mx, 1), y1: min(b.y1 + my, 1))
            return g.x1 > g.x0 && g.y1 > g.y0 ? g : nil
        }
        for k in 0..<layout.tiles {
            let share = Self.share(grown, tile: k, layout: layout)
            tiles[k] = share > 0 && share <= Self.maxShare
        }
        if tiles.contains(true) { boxes = grown }
    }

    /// The part of the picture tile `tile` holds, along the filled axis (0…1).
    static func known(tile: Int, layout: GeneratedBarsLayout) -> ClosedRange<Double> {
        let lo = min(max(layout.origin(tile: tile), 0), 1)
        return lo...max(min(layout.origin(tile: tile) + layout.span, 1), lo)
    }

    /// How much of the picture in tile `tile` the boxes cover together (overlaps count once), 0…1.
    static func share(_ boxes: [HUDBox], tile: Int, layout: GeneratedBarsLayout) -> Double {
        let range = known(tile: tile, layout: layout)
        guard range.upperBound > range.lowerBound else { return 0 }
        let clipped = boxes.compactMap { b -> HUDBox? in
            var c = b
            if layout.vertical { c.y0 = max(b.y0, range.lowerBound); c.y1 = min(b.y1, range.upperBound) }
            else { c.x0 = max(b.x0, range.lowerBound); c.x1 = min(b.x1, range.upperBound) }
            return c.x1 > c.x0 && c.y1 > c.y0 ? c : nil
        }
        // The boxes' edges cut the picture into at most 15 × 15 cells, each inside a box or outside all of them.
        let xs = Set(clipped.flatMap { [$0.x0, $0.x1] }).sorted(), ys = Set(clipped.flatMap { [$0.y0, $0.y1] }).sorted()
        var area = 0.0
        for j in 0..<max(ys.count - 1, 0) {
            for i in 0..<max(xs.count - 1, 0) {
                let x = (xs[i] + xs[i + 1]) / 2, y = (ys[j] + ys[j + 1]) / 2
                if clipped.contains(where: { x > $0.x0 && x < $0.x1 && y > $0.y0 && y < $0.y1 }) { area += (xs[i + 1] - xs[i]) * (ys[j + 1] - ys[j]) }
            }
        }
        return area / (range.upperBound - range.lowerBound)
    }

    /// Whether the picture at `u`, `v` (0…1) is kept from the network in tile `tile`.
    func masks(tile: Int, u: Double, v: Double) -> Bool {
        tiles[tile] && boxes.contains { u >= $0.x0 && u <= $0.x1 && v >= $0.y0 && v <= $0.y1 }
    }

    /// `GeneratedBarsHUD` in Shaders.metal: (number of boxes, 1 = masked in tile 0, in tile 1, unused), then
    /// `maxBoxes` boxes as (x0, y0, x1, y1).
    var shaderValues: [SIMD4<Float>] {
        var out = [SIMD4<Float>](repeating: .zero, count: 1 + Self.maxBoxes)
        out[0] = SIMD4(Float(boxes.count), tiles[0] ? 1 : 0, tiles[1] ? 1 : 0, 0)
        for (i, b) in boxes.enumerated() { out[1 + i] = SIMD4(Float(b.x0), Float(b.y0), Float(b.x1), Float(b.y1)) }
        return out
    }
}

/// The network. Tiles go in and come out as 8-bit RGBA, one after the other, rows top to bottom; on the way in
/// the alpha is the mask (255 = picture, 0 = to fill).
final class GeneratedBarsModel {
    let resolution: Int
    private let model: MLModel
    private let input: MLMultiArray
    private var scratch: [Float] = [], result: [Float] = []

    enum ModelError: LocalizedError {
        case shape, output
        var errorDescription: String? {
            switch self {
            case .shape: "The MI-GAN model doesn't take a four-channel square tile."
            case .output: "The MI-GAN model returned something other than an RGB tile."
            }
        }
    }

    /// `Models/MIGAN<resolution>.mlmodelc` in the app (nil when the app was built without it).
    static func bundledURL(resolution: Int) -> URL? {
        Bundle.main.url(forResource: "MIGAN\(resolution)", withExtension: "mlmodelc", subdirectory: "Models")
    }

    init(contentsOf url: URL, computeUnits: MLComputeUnits = .all) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: config)
        guard let shape = model.modelDescription.inputDescriptionsByName["tiles"]?.multiArrayConstraint?.shape.map(\.intValue),
              shape.count == 4, shape[0] == 1, shape[1] == 4, shape[2] == shape[3] else { throw ModelError.shape }
        resolution = shape[2]
        input = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
    }

    /// Bytes of one tile.
    var tileBytes: Int { resolution * resolution * 4 }

    /// Fills `count` tiles in place, one run of the network each: where the mask said "to fill" the network's
    /// picture, elsewhere the pixels as they were; alpha 255 throughout. Not reentrant (one input array).
    func fill(_ tiles: UnsafeMutablePointer<UInt8>, count: Int = 1) throws {
        for k in 0..<count { try fillOne(tiles + k * tileBytes) }
    }

    private func fillOne(_ tile: UnsafeMutablePointer<UInt8>) throws {
        // vDSP throughout: plain loops over a quarter of a million values cost 20 ms in an unoptimised build.
        let n = resolution * resolution, count = vDSP_Length(n)
        var toUnit: Float = 1 / 255, toBytes: Float = 255, zero: Float = 0, top: Float = 255
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { dst, _ in
            guard let d = dst.baseAddress else { return }
            // Four planes: red, green, blue and the mask (alpha 0 or 255 becomes 0 or 1).
            for c in 0..<4 {
                vDSP_vfltu8(tile + c, 4, d + c * n, 1, count)
                vDSP_vsmul(d + c * n, 1, &toUnit, d + c * n, 1, count)
            }
        }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["tiles": input]))
        guard let filled = out.featureValue(for: "filled")?.multiArrayValue, filled.count == 3 * n else { throw ModelError.output }
        // The network's three planes as 32-bit floats: as they are, or converted (the GPU returns half floats).
        if result.count != 3 * n { result = [Float](repeating: 0, count: 3 * n) }
        switch filled.dataType {
        case .float32:
            filled.withUnsafeBufferPointer(ofType: Float.self) { p in result.withUnsafeMutableBufferPointer { _ = $0.update(fromContentsOf: p) } }
        case .float16:
            filled.withUnsafeBufferPointer(ofType: Float16.self) { p in
                result.withUnsafeMutableBufferPointer { r in
                    var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: p.baseAddress), height: 1, width: vImagePixelCount(3 * n), rowBytes: 3 * n * 2)
                    var dst = vImage_Buffer(data: r.baseAddress, height: 1, width: vImagePixelCount(3 * n), rowBytes: 3 * n * 4)
                    vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                }
            }
        default: throw ModelError.output
        }
        if scratch.count != n { scratch = [Float](repeating: 0, count: n) }
        input.withUnsafeBufferPointer(ofType: Float.self) { src in
            result.withUnsafeBufferPointer { net in
                scratch.withUnsafeMutableBufferPointer { tmp in
                    guard let s = src.baseAddress, let f = net.baseAddress, let t = tmp.baseAddress else { return }
                    let mask = s + 3 * n
                    for c in 0..<3 {
                        // The network's picture where the mask is 0, the tile's own where it is 1.
                        vDSP_vsub(f + c * n, 1, s + c * n, 1, t, 1, count)        // own − network
                        vDSP_vma(t, 1, mask, 1, f + c * n, 1, t, 1, count)        // × mask + network
                        vDSP_vsmul(t, 1, &toBytes, t, 1, count)
                        vDSP_vclip(t, 1, &zero, &top, t, 1, count)
                        vDSP_vfixru8(t, 1, tile + c, 4, count)
                    }
                    vDSP_vfill(&top, t, 1, count)
                    vDSP_vfixru8(t, 1, tile + 3, 4, count)
                }
            }
        }
    }
}

// MARK: - CPU reference (tests and the offline harness)

enum SpatialFillGeneratedReference {
    /// The tiles as `spatial_fill_tiles_fragment` draws them: each tile pixel is the mean of a 4 × 4 grid of
    /// bilinear taps over its footprint in the picture; where its centre is in the bar or in a masked HUD box,
    /// zero with alpha 0.
    static func tiles(from source: RGBAImage, layout: GeneratedBarsLayout, resolution r: Int, hud: GeneratedBarsHUDMask = .none) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: layout.tiles * r * r * 4)
        let sw = Double(source.width), sh = Double(source.height)
        for k in 0..<layout.tiles {
            for y in 0..<r {
                for x in 0..<r {
                    let along = (Double(layout.vertical ? y : x) + 0.5) / Double(r), cross = (Double(layout.vertical ? x : y) + 0.5) / Double(r)
                    let p = layout.position(tile: k, t: along)
                    guard p >= 0, p <= 1 else { continue }
                    if hud.masks(tile: k, u: layout.vertical ? cross : p, v: layout.vertical ? p : cross) { continue }
                    let footAlong = layout.span / Double(r), footCross = 1 / Double(r)
                    var sum = SIMD4<Double>(repeating: 0)
                    for j in 0..<4 {
                        for i in 0..<4 {
                            let a = p + ((Double(i) + 0.5) / 4 - 0.5) * footAlong, c = cross + ((Double(j) + 0.5) / 4 - 0.5) * footCross
                            sum += layout.vertical ? source.sample(c * sw, a * sh) : source.sample(a * sw, c * sh)
                        }
                    }
                    let o = (k * r * r + y * r + x) * 4
                    for c in 0..<3 { out[o + c] = UInt8(min(max((sum[c] / 16).rounded(), 0), 255)) }
                    out[o + 3] = 255
                }
            }
        }
        return out
    }

    /// One filled tile with its mip chain (2 × 2 box per level), as the GPU's `generateMipmaps` makes it.
    struct Pyramid {
        var levels: [RGBAImage]
        init(tile: RGBAImage) {
            levels = [tile]
            while let last = levels.last, last.width > 1 {
                let w = last.width / 2, h = max(last.height / 2, 1)
                var next = RGBAImage(width: w, height: h)
                for y in 0..<h { for x in 0..<w {
                    var sum = SIMD4<Double>(repeating: 0)
                    for dy in 0..<2 { for dx in 0..<2 {
                        let i = ((y * 2 + dy) * last.width + x * 2 + dx) * 4
                        sum += SIMD4(Double(last.pixels[i]), Double(last.pixels[i + 1]), Double(last.pixels[i + 2]), 255)
                    } }
                    next.set(x, y, sum / 4)
                } }
                levels.append(next)
            }
        }

        /// Trilinear read at `u`, `v` (0…1), clamped to the edge.
        func sample(_ u: Double, _ v: Double, lod: Double) -> SIMD4<Double> {
            let l = min(max(lod, 0), Double(levels.count - 1))
            let a = levels[Int(l)], b = levels[min(Int(l) + 1, levels.count - 1)], f = l - Double(Int(l))
            return a.sample(u * Double(a.width), v * Double(a.height)) * (1 - f) + b.sample(u * Double(b.width), v * Double(b.height)) * f
        }
    }

    static func pyramids(filled: [UInt8], resolution r: Int) -> [Pyramid] {
        (0..<(filled.count / (r * r * 4))).map { k in
            Pyramid(tile: RGBAImage(width: r, height: r, pixels: Array(filled[(k * r * r * 4)..<((k + 1) * r * r * 4)])))
        }
    }

    /// The colour of a bar pixel at content position `u`, `v` (outside 0…1 along the filled axis), as
    /// `generated_bar` in Shaders.metal computes it.
    static func barColour(_ u: Double, _ v: Double, source: RGBAImage?, pyramids: [Pyramid], layout: GeneratedBarsLayout, look: GeneratedBarsLook, resolution: Int) -> SIMD4<Double> {
        let along = layout.vertical ? v : u, cross = min(max(layout.vertical ? u : v, 0), 1)
        let k = layout.tile(at: along)
        let t = (along - layout.origin(tile: k)) / layout.span
        let distance = max(-along, along - 1, 0) * layout.alongHeights
        let lod = look.lod(distance: distance, layout: layout, resolution: resolution)
        let c = layout.vertical ? pyramids[k].sample(cross, t, lod: lod) : pyramids[k].sample(t, cross, lod: lod)
        // The picture mirrored at its edge, for the way in (without `source`: the network's paint alone).
        guard let source else { return c * look.brightness(distance: distance, layout: layout) }
        let m = along < 0 ? -along : 2 - along
        let mu = layout.vertical ? cross : m, mv = layout.vertical ? m : cross
        let mirrored = source.sample(mu * Double(source.width), mv * Double(source.height))
        let w = look.paint(distance: distance, layout: layout)
        return (mirrored * (1 - w) + c * w) * look.brightness(distance: distance, layout: layout)
    }

    /// The picture at its true shape in the middle of a `width` × `height` screen, with generated bars.
    /// Nil where Spatial Fill doesn't apply (no bars, or bars above and below that are too tall).
    static func layout(sourceWidth: Int, sourceHeight: Int, width: Int, height: Int, tiles: Int = 1) -> GeneratedBarsLayout? {
        let aspect = Double(sourceWidth) / Double(sourceHeight), screen = Double(width) / Double(height)
        let rh = SpatialFillLUT.expansion(sourceAspect: aspect, screenAspect: screen)
        let rv = SpatialFillLUT.verticalExpansion(sourceAspect: aspect, screenAspect: screen)
        if rh > 1.001 { return GeneratedBarsLayout(expansion: rh, sourceAspect: aspect, vertical: false, tiles: tiles) }
        if rv > 1.001, rv <= SpatialFillLUT.maxVerticalExpansion { return GeneratedBarsLayout(expansion: rv, sourceAspect: aspect, vertical: true, tiles: tiles) }
        return nil
    }

    static func render(_ source: RGBAImage, width: Int, height: Int, filled: [UInt8], layout: GeneratedBarsLayout,
                       look: GeneratedBarsLook = GeneratedBarsLook(), resolution: Int) -> RGBAImage {
        var out = RGBAImage(width: width, height: height)
        let sw = Double(source.width), sh = Double(source.height), dw = Double(width), dh = Double(height)
        let s = min(dw / sw, dh / sh), cw = sw * s, ch = sh * s, ox = (dw - cw) / 2, oy = (dh - ch) / 2
        let pyr = pyramids(filled: filled, resolution: resolution)
        for y in 0..<height {
            let v = (Double(y) + 0.5 - oy) / ch
            for x in 0..<width {
                let u = (Double(x) + 0.5 - ox) / cw
                var c = u < 0 || u > 1 || v < 0 || v > 1
                    ? barColour(u, v, source: source, pyramids: pyr, layout: layout, look: look, resolution: resolution)
                    : source.sample(u * sw, v * sh)
                c[3] = 255
                out.set(x, y, c)
            }
        }
        return out
    }
}
