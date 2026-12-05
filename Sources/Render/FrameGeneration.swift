import Foundation
import CoreVideo

/// Frame generation (experimental): a 30 fps game shown at 60, with a picture made up between every two real
/// ones. The real frames are shown as they are; what the modes differ in is how the made-up one is computed.
/// See `FrameGenerator`.
enum FrameGeneration: String, CaseIterable, Identifiable, Codable {
    case off, fastest, fast, balanced, sharp
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: "Off"
        case .fastest: "Up to 60 fps, fastest (generated at 576p)"
        case .fast: "Up to 60 fps, fast (generated at 720p)"
        case .balanced: "Up to 60 fps, balanced (generated at 75 % size, in tiles)"
        case .sharp: "Up to 60 fps, sharp (full size, in tiles)"
        }
    }
}

/// How one picture is cut up for the interpolator, which takes at most 1280×720 at a time.
///
/// Fast: the whole picture, scaled down to fit, in one pass. Fastest: the same at no more than 1024×576,
/// which takes the interpolator about half as long. Sharp: a picture that doesn't fit is cut into
/// 2×2 tiles that overlap, each interpolated by itself and cross-faded where they meet; a 1080p picture is
/// cut without scaling, a 1440p one has its tiles scaled to about 95 %. Balanced: the same four tiles at
/// three quarters of their size, whatever the picture's: a 1440p picture is generated at about 1080p, a
/// 1080p one at about 810p, for a little over half of what Sharp costs.
struct FrameGenPlan: Hashable {
    /// A part of the source picture, in its pixels.
    struct Tile: Hashable { var x, y, width, height: Int }

    /// The most the interpolator takes, long side by short side (measured: 1296×736 and 1280×800 are refused,
    /// 1920×1080 is taken but needs 86 ms a frame on an M1 Max against 5.5 ms for 1280×720).
    static let maxLong = 1280, maxShort = 720
    /// Fastest's one pass.
    static let fastestLong = 1024, fastestShort = 576
    /// Balanced's tiles, as a share of the picture's own scale.
    static let balancedScale = 0.75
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
        let small = mode == .fastest
        let oneW = small ? (width >= height ? Self.fastestLong : Self.fastestShort) : capW, oneH = small ? (width >= height ? Self.fastestShort : Self.fastestLong) : capH
        if width <= oneW, height <= oneH {
            // Fits as it is: one pass at the picture's own size, in either mode.
            tileWidth = width; tileHeight = height
            tiles = [Tile(x: 0, y: 0, width: width, height: height)]
        } else if mode == .fast || mode == .fastest {
            let s = min(Double(oneW) / Double(width), Double(oneH) / Double(height))
            tileWidth = down16(Double(width) * s + 0.5); tileHeight = down16(Double(height) * s + 0.5)
            tiles = [Tile(x: 0, y: 0, width: width, height: height)]
        } else {
            // Each tile: half the picture and a little more, in multiples of 16 (other sizes run at half the speed).
            let rw = min(width, up16(width / 2 + Self.reach))
            let rh = min(height, up16(height / 2 + Int((Double(Self.reach) * Double(height) / Double(width)).rounded())))
            let scale = mode == .balanced ? Self.balancedScale : 1
            tileWidth = min(down16(Double(rw) * scale), capW); tileHeight = min(down16(Double(rh) * scale), capH)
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

/// Tells the repeats of a game below 60 fps from its new pictures, when they are not exact copies.
///
/// A 30 fps game in a 60 fps stream sends every picture twice, but the second is often not the first bit
/// for bit: the encoder spends the frame on touching the picture up, and with a noisy picture or a tight
/// bitrate that moves far more samples than `FrameSignature.Difference.isRepeat` allows. What stays true is
/// the rhythm: every other frame changes little and the ones between change a lot. So the change is tracked
/// separately for the stream's even and odd frames, and a frame is a repeat when its half of the stream
/// changes much less than the other half, and it does itself.
struct RepeatRhythm {
    private var last: UInt32?
    private var slot = 0
    /// How much the picture lately changed on even and on odd frames (mean codes), and when each was last fed.
    private(set) var change = [0.0, 0.0]
    private var fed = [Int.min / 2, Int.min / 2]

    /// A frame arrived that differs from the one before it by `difference`. True when it is that picture again.
    mutating func isRepeat(rtp: UInt32, difference: FrameSignature.Difference) -> Bool {
        defer { last = rtp }
        if let last {
            let ticks = Int32(truncatingIfNeeded: rtp &- last)
            guard FrameCadence.moving.contains(ticks) else { self = RepeatRhythm(); return difference.isRepeat }
            slot += max(1, Int((Double(ticks) / Double(FrameCadence.slot)).rounded()))
        }
        let mine = slot & 1, other = 1 - mine
        change[mine] = fed[mine] < slot - 8 ? difference.mean : change[mine] * 0.75 + difference.mean * 0.25
        fed[mine] = slot
        if difference.isRepeat { return true }
        // The other half has to be there (a stream of new pictures only has one half) and to be moving.
        guard fed[other] >= slot - 4, change[other] > 0.05 else { return false }
        return change[mine] < change[other] * 0.3 && difference.mean < change[other] * 0.5
    }
}

/// The steps between two pictures of a stream, in 90 kHz RTP ticks, as frame generation tells them apart.
enum FrameCadence {
    /// One frame of the stream.
    static let slot: Int32 = 1500
    /// From here on a step is long: there is room for a generated frame in it.
    static let long: Int32 = 2550
    /// Steps a moving picture takes: from a 60 fps frame to an eighth of a second. Beyond that the picture
    /// stood still or the stream stalled, and there is nothing in between to make up.
    static let moving: ClosedRange<Int32> = 1200...11_250
}

/// When to show a frame, going by its RTP timestamp and not by when it happened to arrive.
///
/// Frames reach the app unevenly (the network holds one back, the next is on its heels), and shown as they
/// arrive the 60 fps rhythm would be as uneven. The clock keeps track of how early a frame can arrive
/// (`arrived` answers when this one would have, at best) and of how late they have lately been (`margin`);
/// a frame shown at the first plus the second is on time whenever it is no later than its recent
/// neighbours. The margin rises at once and falls slowly, so the timeline moves by a fraction of a
/// millisecond a frame instead of jumping.
struct FrameClock {
    /// The most the clock waits for late frames; a frame later than this is shown late.
    static let maxMargin = 0.033

    private var baseRTP: UInt32?
    private var base = 0.0
    /// Seconds a frame is held so that late ones are still on time.
    private(set) var margin = 0.0

    /// A new picture arrived at `time`. The answer is when it would have arrived with no delay on the way.
    mutating func arrived(rtp: UInt32, at time: Double) -> Double {
        guard let start = baseRTP else { baseRTP = rtp; base = time; return time }
        var seconds = Double(Int32(truncatingIfNeeded: rtp &- start)) / 90_000
        if abs(seconds) > 600 {
            // Keep the distance small, the timestamp being 32 bits.
            base += seconds; baseRTP = rtp; seconds = 0
        }
        let offset = time - seconds
        if offset < base {
            base = offset
            margin *= 0.99
        } else {
            let late = offset - base
            // The two clocks drift apart slowly: follow, a little.
            base += late * 0.01
            margin = max(min(late, Self.maxMargin), margin * 0.99)
        }
        return base + seconds
    }
}

/// How many of the game's new pictures a second reach the display, and how many frames a second do once the
/// generated ones are added, over the last two seconds. Nothing is counted before the display says it showed
/// it. Fed from the decoder's thread (what arrived) and from the display's callbacks (what was shown).
final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var isOn = false
    private var signature: FrameSignature?
    private var rhythm = RepeatRhythm()
    /// Which picture each frame that arrived lately carries, and the pictures the display hasn't shown yet.
    private var picture: [UInt32: Int] = [:]
    private var order: [UInt32] = []
    private var unshown = Set<Int>()
    private var pictures = 0
    private var real: [Double] = [], generated: [Double] = []
    private static let window = 2.0

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isOn }
        set {
            lock.lock(); defer { lock.unlock() }
            guard newValue != isOn else { return }
            isOn = newValue; signature = nil; rhythm = RepeatRhythm(); real = []; generated = []
            picture = [:]; order = []; unshown = []
        }
    }

    /// A frame came out of the decoder. One that can't be read (not 8-bit, not in memory) is taken for new.
    func arrived(_ buffer: CVPixelBuffer?, rtp: UInt32) {
        guard enabled else { return }
        let now = buffer.flatMap { FrameSignature($0) }
        lock.lock(); defer { lock.unlock() }
        var isRepeat = false
        if let now, let before = signature { isRepeat = rhythm.isRepeat(rtp: rtp, difference: now.difference(from: before)) }
        signature = now
        // A repeat carries the picture before it: shown in its place, it is that picture reaching the display.
        if !isRepeat || pictures == 0 { pictures += 1; unshown.insert(pictures) }
        picture[rtp] = pictures
        order.append(rtp)
        if order.count > 64 {
            let old = order.removeFirst()
            if let p = picture.removeValue(forKey: old), p != pictures, !picture.values.contains(p) { unshown.remove(p) }
        }
    }

    /// The display showed a frame, at `time`: one of the stream's (by its timestamp) or a generated one.
    func shown(rtp: UInt32, generated isGenerated: Bool, at time: Double) {
        lock.lock(); defer { lock.unlock() }
        guard isOn else { return }
        if isGenerated { generated.append(time) }
        else if let p = picture[rtp], unshown.remove(p) != nil { real.append(time) }
    }

    /// Frames a second on the display: the game's own new pictures, and those with the generated ones.
    func reading(at time: Double) -> (real: Int, shown: Int) {
        lock.lock(); defer { lock.unlock() }
        real.removeAll { $0 < time - Self.window }
        generated.removeAll { $0 < time - Self.window }
        let r = Double(real.count) / Self.window, g = Double(generated.count) / Self.window
        return (Int(r.rounded()), Int((r + g).rounded()))
    }
}
