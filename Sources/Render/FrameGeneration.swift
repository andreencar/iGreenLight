import Foundation
import CoreVideo

/// Frame generation (experimental): a 30 fps game shown at 60, with a picture made up between every two real
/// ones. The real frames are shown as they are; what the modes differ in is how the made-up one is computed.
/// See `FrameGenerator`.
enum FrameGeneration: String, CaseIterable, Identifiable, Codable {
    case off, fast, balanced, sharp
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .fast: "30 → 60 fps, fast (generated at 720p)"
        case .balanced: "30 → 60 fps, balanced (generated at 1080p, in tiles)"
        case .sharp: "30 → 60 fps, sharp (full size, in tiles)"
        }
    }
}

/// How one picture is cut up for the interpolator, which takes at most 1280×720 at a time.
///
/// Fast: the whole picture, scaled down to fit, in one pass. Sharp: a picture that doesn't fit is cut into
/// 2×2 tiles that overlap, each interpolated by itself and cross-faded where they meet; a 1080p picture is
/// cut without scaling, a 1440p one has its tiles scaled to about 95 %. Balanced: the same four tiles, each
/// no larger than a quarter of a 1080p picture needs, so a 1440p picture is generated at about 1080p (a
/// 1080p one in one pass takes the interpolator 86 ms; in four tiles, 15) and a 1080p one as in Sharp.
struct FrameGenPlan: Hashable {
    /// A part of the source picture, in its pixels.
    struct Tile: Hashable { var x, y, width, height: Int }

    /// The most the interpolator takes, long side by short side (measured: 1296×736 and 1280×800 are refused,
    /// 1920×1080 is taken but needs 86 ms a frame on an M1 Max against 5.5 ms for 1280×720).
    static let maxLong = 1280, maxShort = 720
    /// Balanced's tiles: what a 1920×1080 picture is cut into.
    static let balancedLong = 1024, balancedShort = 576
    /// How far a tile reaches past the middle of the picture, in source pixels: neighbours overlap by twice this.
    /// The interpolator is unsure of itself near the edge of what it is given: with 32, small text in the
    /// overlap came out garbled; with 64 it doesn't.
    static let reach = 64

    let sourceWidth: Int, sourceHeight: Int
    /// The size every tile is interpolated at.
    let tileWidth: Int, tileHeight: Int
    let tiles: [Tile]

    /// Nil for `.off` and for a picture too small or oddly sized to work on.
    init?(width: Int, height: Int, mode: FrameGeneration) {
        guard mode != .off, width >= 128, height >= 128, width % 2 == 0, height % 2 == 0 else { return nil }
        sourceWidth = width; sourceHeight = height
        let capW = width >= height ? Self.maxLong : Self.maxShort, capH = width >= height ? Self.maxShort : Self.maxLong
        func down16(_ v: Double) -> Int { max(16, Int(v) / 16 * 16) }
        func up16(_ v: Int) -> Int { (v + 15) / 16 * 16 }
        if width <= capW, height <= capH {
            // Fits as it is: one pass at the picture's own size, in either mode.
            tileWidth = width; tileHeight = height
            tiles = [Tile(x: 0, y: 0, width: width, height: height)]
        } else if mode == .fast {
            let s = min(Double(capW) / Double(width), Double(capH) / Double(height))
            tileWidth = down16(Double(width) * s + 0.5); tileHeight = down16(Double(height) * s + 0.5)
            tiles = [Tile(x: 0, y: 0, width: width, height: height)]
        } else {
            // Each tile: half the picture and a little more, in multiples of 16 (other sizes run at half the speed).
            let rw = min(width, up16(width / 2 + Self.reach))
            let rh = min(height, up16(height / 2 + Int((Double(Self.reach) * Double(height) / Double(width)).rounded())))
            let long = mode == .balanced ? Self.balancedLong : Self.maxLong, short = mode == .balanced ? Self.balancedShort : Self.maxShort
            tileWidth = min(rw, width >= height ? long : short); tileHeight = min(rh, width >= height ? short : long)
            tiles = [0, height - rh].flatMap { y in [0, width - rw].map { x in Tile(x: x, y: y, width: rw, height: rh) } }
        }
    }

    /// Pixels of the source that two neighbouring tiles share, per axis (0 with one tile).
    var overlap: (x: Int, y: Int) {
        guard tiles.count == 4 else { return (0, 0) }
        return (2 * tiles[0].width - sourceWidth, 2 * tiles[0].height - sourceHeight)
    }

    /// Whether the tiles are interpolated at the source's own scale.
    var unscaled: Bool { tiles.allSatisfy { $0.width == tileWidth && $0.height == tileHeight } }

    var summary: String {
        tiles.count == 1 ? (unscaled ? "\(tileWidth)x\(tileHeight)" : "at \(tileWidth)x\(tileHeight)")
            : "\(tiles.count) tiles of \(tileWidth)x\(tileHeight)" + (unscaled ? "" : String(format: " (%.0f %%)", 100 * Double(tileWidth) / Double(tiles[0].width)))
    }
}

/// A coarse copy of a frame's brightness, to tell whether the next frame is the same picture again (a 30 fps
/// game in a 60 fps stream sends every picture twice) or a different scene altogether.
struct FrameSignature: Equatable {
    static let columns = 96, rows = 54
    var samples: [UInt8]

    init(samples: [UInt8]) { self.samples = samples }

    /// From the luma plane of an 8-bit biplanar buffer; nil for anything else.
    init?(_ buffer: CVPixelBuffer) {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        guard w >= Self.columns, h >= Self.rows, let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: Self.columns * Self.rows)
        for r in 0..<Self.rows {
            let row = bytes + ((2 * r + 1) * h / (2 * Self.rows)) * stride
            for c in 0..<Self.columns { out[r * Self.columns + c] = row[(2 * c + 1) * w / (2 * Self.columns)] }
        }
        samples = out
    }

    struct Difference: Equatable {
        /// Share of the samples that moved by more than a few codes, and the mean move in codes (of 255).
        var changed: Double, mean: Double
        /// The same picture again: a repeat is decoded bit for bit, or all but (an encoder may spend the spare
        /// bits on touching it up, which moves samples by a code or two).
        var isRepeat: Bool { changed < 0.001 }
        /// A different picture altogether, which there is nothing to interpolate towards.
        var isCut: Bool { mean > 60 }
    }

    func difference(from other: FrameSignature) -> Difference {
        guard samples.count == other.samples.count, !samples.isEmpty else { return Difference(changed: 1, mean: 255) }
        var changed = 0, sum = 0
        for i in 0..<samples.count {
            let d = abs(Int(samples[i]) - Int(other.samples[i]))
            sum += d
            if d > 6 { changed += 1 }
        }
        return Difference(changed: Double(changed) / Double(samples.count), mean: Double(sum) / Double(samples.count))
    }
}

/// Decides whether the stream is, right now, a steady 30 fps game: the only case in which a frame is generated.
/// It is told of every frame that isn't a repeat; a 60 fps game, a menu that stands still and a game that
/// stutters all fail the test, and their frames are then shown untouched and without delay.
struct FrameCadence {
    /// Steps between new pictures that count as 30 fps, in 90 kHz RTP ticks (3000 is exact).
    static let step: ClosedRange<Int32> = 2550...3450
    /// This many good steps in a row before generation starts; one bad step stops it.
    static let needed = 4

    private var last: UInt32?
    private var good = 0
    /// Seconds between the last two new pictures, while `isSteady`.
    private(set) var interval = 0.0
    var isSteady: Bool { good >= Self.needed }

    /// A new picture with this RTP timestamp arrived. True when a frame should be generated before it.
    mutating func newPicture(rtp: UInt32) -> Bool {
        defer { last = rtp }
        guard let last else { return false }
        let ticks = Int32(truncatingIfNeeded: rtp &- last)
        if Self.step.contains(ticks) {
            good += 1
            interval = Double(ticks) / 90_000
        } else {
            good = 0
        }
        return isSteady
    }

    mutating func reset() { self = FrameCadence() }
}
