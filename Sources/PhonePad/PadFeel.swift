import Foundation
import simd

// How the phone controller feels, apart from the devices: sticks, gyro and rumble as plain arithmetic.
// Points are in screen coordinates (y down); stick values have +y up, like `GamepadFrame`.

/// A stick that starts wherever the thumb lands, because the player is looking at the Mac and can't see the phone.
/// Past the rim the centre comes along behind the thumb, so turning back answers at once instead of after the
/// distance the thumb had overshot.
struct FloatingStick: Equatable {
    /// Thumb travel from the centre to full deflection, in points.
    var radius: Double = 52
    /// Share of the travel that does nothing: a resting thumb rolls a little.
    var rest: Double = 0.06
    /// 1 is linear; above it, the middle of the stick is finer.
    var curve: Double = 1
    private(set) var center = SIMD2<Double>.zero
    private(set) var thumb = SIMD2<Double>.zero
    private(set) var active = false
    private(set) var atRim = false

    mutating func begin(_ p: SIMD2<Double>) { center = p; thumb = p; active = true; atRim = false }

    /// True when the thumb has just reached the rim.
    @discardableResult
    mutating func move(_ p: SIMD2<Double>) -> Bool {
        guard active else { return false }
        thumb = p
        let d = p - center, len = simd_length(d)
        if len > radius { center = p - d / len * radius }
        let was = atRim
        atRim = len >= radius * (was ? 0.85 : 0.995)
        return atRim && !was
    }

    mutating func end() { active = false; atRim = false; thumb = center }

    /// Where the thumb is within the ring, -1...1, y down (for drawing).
    var offset: SIMD2<Double> { active ? (thumb - center) / radius : .zero }

    /// 0...1 in length, +y up.
    var value: SIMD2<Double> {
        let v = offset, len = simd_length(v)
        guard len > rest else { return .zero }
        let out = pow(min(1, (len - rest) / (1 - rest)), curve)
        return SIMD2(v.x, -v.y) / len * out
    }

    /// Lifts a wish (0...1 of what the stick can ask for) past the part of the stick that games ignore, so the
    /// smallest movement of a thumb or the phone already moves something.
    static func lifted(_ wish: SIMD2<Double>, deadZone: Double) -> SIMD2<Double> {
        let len = simd_length(wish)
        guard len > 0.0001 else { return .zero }
        return wish / len * (deadZone + (1 - deadZone) * min(1, len))
    }
}

/// What a thumb on a floating stick should feel, so that glass passes for a sprung stick: notches that get firmer the
/// further it is pushed, a hard stop at the rim, grain while it rolls around the rim, and a dip at the centre.
struct StickTexture {
    enum Bump: Equatable {
        /// How far out the stick is, 0...1.
        case notch(Double)
        case rim, grain, center
    }

    /// Notches between the centre and the rim.
    static let notches = 7.0
    /// Around the rim, in degrees.
    static let grainAngle = 14.0
    /// Closer together than this the taps run into a buzz.
    static let shortestGap: TimeInterval = 0.018

    private var notch = 0.0, angle = 0.0
    private var rim = false, wentOut = false
    private var last: TimeInterval = -.infinity

    /// `offset` is `FloatingStick.offset`. At most one bump for each move.
    mutating func move(offset: SIMD2<Double>, atRim: Bool, now: TimeInterval) -> Bump? {
        let out = min(1, simd_length(offset)), degrees = atan2(offset.y, offset.x) * 180 / .pi
        // The stop is never skipped, however soon after a notch.
        if atRim, !rim {
            rim = true; wentOut = true; angle = degrees; last = now
            return .rim
        }
        if !atRim, rim { rim = false; notch = out * Self.notches }
        guard now - last >= Self.shortestGap else { return nil }
        if rim {
            guard abs(remainder(degrees - angle, 360)) >= Self.grainAngle else { return nil }
            angle = degrees; last = now
            return .grain
        }
        if out > 0.35 { wentOut = true }
        if out < 0.12, wentOut {
            wentOut = false; notch = 0; last = now
            return .center
        }
        // A whole notch from the last one felt, so a thumb resting on an edge doesn't rattle.
        guard abs(out * Self.notches - notch) >= 1 else { return nil }
        notch = out * Self.notches; last = now
        return .notch(out)
    }
}

/// Turning the phone, as right-stick movement.
///
/// The turn is taken in "player space" (Jibb Smart, GyroWiki): sideways is turning about the vertical of the room,
/// however the phone is tilted, whether the player yaws it or rolls it; up and down is about the phone's own long
/// edge. Slow movement is damped rather than cut off, and only slow movement is smoothed, so a flick has no lag.
struct GyroAim {
    /// 1...10.
    var sensitivity = 3.0
    var invertVertical = false

    /// Degrees a second that ask for the whole stick at sensitivity 1.
    static let fullStick = 360.0
    /// Below this (°/s) the turn is scaled down towards nothing; below `still` it is nothing.
    static let tighten = 1.5, still = 0.35
    /// Up to `smoothBelow / 2` the turn is all smoothed, from `smoothBelow` on not at all.
    static let smoothBelow = 6.0
    /// How far from the room's vertical a turn may lean and still count in full.
    static let relax = 1.41

    private var recent: [SIMD2<Double>] = []

    init(sensitivity: Double = 3, invertVertical: Bool = false) {
        self.sensitivity = sensitivity
        self.invertVertical = invertVertical
    }

    mutating func reset() { recent.removeAll() }

    /// `rate` in °/s and `gravity` (pointing down) in screen axes: x right, y up, z out of the screen.
    /// Returns x right and y up in °/s.
    static func turn(rate w: SIMD3<Double>, gravity: SIMD3<Double>) -> SIMD2<Double> {
        let len = simd_length(gravity)
        guard len > 0.1 else { return SIMD2(-w.y, w.x) }
        let g = gravity / len
        // Turning right is negative about "up", so positive about "down".
        let world = w.y * g.y + w.z * g.z
        let most = (w.y * w.y + w.z * w.z).squareRoot()
        let yaw = min(abs(world) * relax, most) * (world < 0 ? -1 : 1)
        return SIMD2(yaw, w.x)
    }

    /// One motion sample. The result is a wish for `FloatingStick.lifted`; it can be longer than 1.
    mutating func update(rate: SIMD3<Double>, gravity: SIMD3<Double>) -> SIMD2<Double> {
        let raw = Self.turn(rate: rate, gravity: gravity)
        let speed = simd_length(raw)
        // Tiered smoothing: each sample is split between what goes straight through and what is averaged (~80 ms).
        let half = Self.smoothBelow / 2
        let direct = min(1, max(0, (speed - half) / half))
        recent.append(raw * (1 - direct))
        if recent.count > 8 { recent.removeFirst() }
        var v = raw * direct + recent.reduce(.zero, +) / Double(recent.count)
        let out = simd_length(v)
        if out < Self.still { return .zero }
        if out < Self.tighten { v *= out / Self.tighten }
        if invertVertical { v.y = -v.y }
        return v * sensitivity / Self.fullStick
    }

    /// Tilting the phone like a steering wheel: -1...1. `lock` is the angle of full lock in degrees.
    static func steer(gravity g: SIMD3<Double>, lock: Double) -> Double {
        // Lying flat, the phone has no "level" to turn away from.
        let upright = (g.x * g.x + g.y * g.y).squareRoot()
        guard upright > 0.25 else { return 0 }
        let angle = atan2(g.x, abs(g.y)) * 180 / .pi
        let past = max(0, abs(angle) - 1.5) / (lock - 1.5)
        return min(1, past) * (angle < 0 ? -1 : 1)
    }
}

/// One rumble report as the phone plays it: the heavy and the light motor over time.
struct PadRumble: Equatable {
    var heavy: Float = 0, light: Float = 0
    var durationMs: UInt16 = 0, delayMs: UInt16 = 0
    var repeatCount: UInt8 = 0

    var isSilent: Bool { (heavy <= 0 && light <= 0) || durationMs == 0 }
    private var period: Double { Double(delayMs) + Double(durationMs) }
    /// Seconds from the report until it is over.
    var length: Double { isSilent ? 0 : period * Double(Int(repeatCount) + 1) / 1000 }

    /// What the motors do `t` seconds after the report: a pause of `delayMs`, then on for `durationMs`, repeated.
    func levels(at t: Double) -> (heavy: Float, light: Float) {
        guard !isSilent, t >= 0, t < length else { return (0, 0) }
        return (t * 1000).truncatingRemainder(dividingBy: period) >= Double(delayMs) ? (heavy, light) : (0, 0)
    }
}

/// The pad a phone is, on the Mac's side: the newest state it sent, made safe for a game that only looks now and then.
/// Written on the network queue, read by the input loop.
final class RemotePad: @unchecked Sendable {
    /// Presses last at least this long for the game: a tap whose press and release arrive in one burst of Wi-Fi
    /// would otherwise never be seen. Two frames of a 60 fps game, one of a 30 fps one.
    static let shortestPress: TimeInterval = 0.034
    /// Nothing heard for this long: let go of everything, rather than keep running into a wall.
    static let silence: TimeInterval = 0.25

    private let lock = NSLock()
    private var latest = GamepadFrame()
    private var heardAt: TimeInterval = -.infinity
    private var pressedAt = [TimeInterval](repeating: -.infinity, count: 16)
    private var triggersAt = (left: -TimeInterval.infinity, right: -TimeInterval.infinity)
    /// Called with what the console wants this pad to play.
    let onRumble: (PadRumble) -> Void

    init(onRumble: @escaping (PadRumble) -> Void = { _ in }) { self.onRumble = onRumble }

    func receive(_ f: GamepadFrame, now: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        let fresh = f.buttonMask & ~latest.buttonMask
        for bit in 0..<16 where fresh & (1 << bit) != 0 { pressedAt[bit] = now }
        if f.leftTrigger > 0.5, latest.leftTrigger <= 0.5 { triggersAt.left = now }
        if f.rightTrigger > 0.5, latest.rightTrigger <= 0.5 { triggersAt.right = now }
        latest = f
        heardAt = now
    }

    func frame(now: TimeInterval) -> GamepadFrame {
        lock.lock(); defer { lock.unlock() }
        guard now - heardAt < Self.silence else { return GamepadFrame() }
        var mask = latest.buttonMask
        for bit in 0..<16 where now - pressedAt[bit] < Self.shortestPress { mask |= 1 << bit }
        var f = GamepadFrame(buttonMask: mask)
        f.leftX = latest.leftX; f.leftY = latest.leftY; f.rightX = latest.rightX; f.rightY = latest.rightY
        f.leftTrigger = now - triggersAt.left < Self.shortestPress ? max(1, latest.leftTrigger) : latest.leftTrigger
        f.rightTrigger = now - triggersAt.right < Self.shortestPress ? max(1, latest.rightTrigger) : latest.rightTrigger
        return f
    }
}
