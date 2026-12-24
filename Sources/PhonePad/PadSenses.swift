#if os(iOS)
import CoreHaptics
import CoreMotion
import UIKit
import simd

/// The Taptic Engine as a controller: a click for every control, each kind with its own feel so the thumb knows what
/// it hit without a look, and the game's rumble on two voices, a deep one and a sharp one, like a pad's two motors.
final class PadHaptics: @unchecked Sendable {
    enum Tick: CaseIterable {
        case press, release, shoulder, trigger, dpad, stick, rim, toggle, clickIn, clickOut
        /// Intensity and sharpness.
        var feel: (Float, Float) {
            switch self {
            case .press: (0.75, 0.75)
            case .release: (0.32, 0.55)
            case .shoulder: (0.7, 0.95)
            case .trigger: (0.95, 0.35)
            case .dpad: (0.6, 1)
            case .stick: (0.45, 0.15)
            case .rim: (0.4, 0.5)
            case .toggle: (1, 0.6)
            // The stick pressed down: deeper than a button.
            case .clickIn: (1, 0.3)
            case .clickOut: (0.55, 0.45)
            }
        }
    }

    private let queue = DispatchQueue(label: "app.igreenlight.pad-haptics", qos: .userInteractive)
    private let supported = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private var engine: CHHapticEngine?
    private var running = false
    private var ticks: [Tick: CHHapticPatternPlayer] = [:]
    /// Taps of any strength, made as they are needed: intensity and sharpness in twentieths.
    private var taps: [SIMD2<Int>: CHHapticPatternPlayer] = [:]
    private var heavy: CHHapticAdvancedPatternPlayer?, light: CHHapticAdvancedPatternPlayer?
    private var rumble = PadRumble()
    private var rumbleStart: TimeInterval = 0
    private var rumbling = false
    private var level: (Float, Float) = (-1, -1)
    private var levelAt: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() { queue.async { _ = self.ready() } }

    func stop() {
        queue.async { [self] in
            endRumble()
            engine?.stop()
            running = false
        }
    }

    /// The engine stops for calls, Siri and the app going away; it is started again by whatever wants it next.
    private func ready() -> Bool {
        guard supported else { return false }
        if running { return true }
        do {
            if engine == nil {
                let e = try CHHapticEngine()
                // Without audio the engine answers sooner.
                e.playsHapticsOnly = true
                e.stoppedHandler = { [weak self] _ in self?.queue.async { self?.lost() } }
                e.resetHandler = { [weak self] in self?.queue.async { self?.lost() } }
                engine = e
            }
            guard let engine else { return false }
            try engine.start()
            for t in Tick.allCases {
                let (intensity, sharpness) = t.feel
                ticks[t] = try engine.makePlayer(with: CHHapticPattern(events: [
                    CHHapticEvent(eventType: .hapticTransient, parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                    ], relativeTime: 0)], parameters: []))
            }
            heavy = try motor(engine, sharpness: 0.08)
            light = try motor(engine, sharpness: 0.6)
            running = true
            return true
        } catch {
            log("PhonePad", "haptics: \(error.localizedDescription)")
            engine = nil
            return false
        }
    }

    private func lost() { running = false; rumbling = false; ticks = [:]; taps = [:]; heavy = nil; light = nil }

    private func motor(_ engine: CHHapticEngine, sharpness: Float) throws -> CHHapticAdvancedPatternPlayer {
        let hum = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
        ], relativeTime: 0, duration: 20)
        // Silent until told otherwise, so that starting it is not felt.
        let p = try engine.makeAdvancedPlayer(with: CHHapticPattern(events: [hum], parameters: [
            CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: 0, relativeTime: 0)]))
        p.loopEnabled = true
        return p
    }

    func play(_ t: Tick) {
        guard AppSettings.shared.padClicks else { return }
        queue.async { [self] in
            guard ready() else { return }
            do { try ticks[t]?.start(atTime: CHHapticTimeImmediate) } catch { lost() }
        }
    }

    /// A stick's bump. `strength` is the player's setting, 0...1.
    func play(_ b: StickTexture.Bump, strength: Float) {
        switch b {
        // Like a spring: firmer and tighter the further out.
        case .notch(let out): tap(0.22 + 0.33 * Float(out), 0.25 + 0.45 * Float(out), strength)
        case .rim: tap(0.95, 0.45, strength)
        case .grain: tap(0.35, 0.9, strength)
        case .center: tap(0.5, 0.1, strength)
        }
    }

    /// The stick let go from `out`: it springs back, harder from further.
    func springBack(from out: Double, strength: Float) {
        guard out > 0.15 else { return }
        tap(0.3 + 0.5 * Float(out), 0.2, strength)
    }

    private func tap(_ intensity: Float, _ sharpness: Float, _ strength: Float) {
        guard strength > 0 else { return }
        let key = SIMD2(Int((min(1, intensity * strength) * 20).rounded()), Int((sharpness * 20).rounded()))
        guard key.x > 0 else { return }
        queue.async { [self] in
            guard ready(), let engine else { return }
            do {
                let player = try taps[key] ?? engine.makePlayer(with: CHHapticPattern(events: [
                    CHHapticEvent(eventType: .hapticTransient, parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: Float(key.x) / 20),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: Float(key.y) / 20),
                    ], relativeTime: 0)], parameters: []))
                taps[key] = player
                try player.start(atTime: CHHapticTimeImmediate)
            } catch { lost() }
        }
    }

    func play(_ r: PadRumble) {
        let strength = Float(AppSettings.shared.padRumble) / 100
        queue.async { [self] in
            guard !r.isSilent, strength > 0, ready() else { endRumble(); return }
            // A phone is felt less than a pad's motors at the low end: lift the quiet part.
            func lift(_ v: Float) -> Float { v <= 0 ? 0 : min(1, pow(v, 0.65) * strength) }
            rumble = r
            rumble.heavy = lift(r.heavy); rumble.light = lift(r.light)
            rumbleStart = now
            do {
                if !rumbling {
                    try heavy?.start(atTime: CHHapticTimeImmediate)
                    try light?.start(atTime: CHHapticTimeImmediate)
                    rumbling = true
                    level = (-1, -1)
                    let t = DispatchSource.makeTimerSource(queue: queue)
                    t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
                    t.setEventHandler { [weak self] in self?.step() }
                    timer?.cancel()
                    t.resume()
                    timer = t
                } else { step() }
            } catch { lost() }
        }
    }

    private func step() {
        guard rumbling else { timer?.cancel(); timer = nil; return }
        let t = now - rumbleStart
        // A moment of silence before the motors stop: the next report usually follows right away.
        if t > rumble.length + 0.3 { endRumble(); return }
        let l = rumble.levels(at: t)
        // Also now and then when nothing changed: the loop's start sets the level back to nothing.
        guard l.heavy != level.0 || l.light != level.1 || now - levelAt > 0.1 else { return }
        level = (l.heavy, l.light)
        levelAt = now
        func set(_ p: CHHapticAdvancedPatternPlayer?, _ v: Float) {
            try? p?.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: v, relativeTime: 0)], atTime: CHHapticTimeImmediate)
        }
        set(heavy, l.heavy); set(light, l.light)
    }

    private func endRumble() {
        timer?.cancel(); timer = nil
        guard rumbling else { return }
        rumbling = false
        try? heavy?.stop(atTime: CHHapticTimeImmediate)
        try? light?.stop(atTime: CHHapticTimeImmediate)
    }
}

/// Puts the pad together: the touches from the main thread, the gyro from its own, one state out to the link.
final class PadComposer: @unchecked Sendable {
    /// What the touch surface knows. The sticks are wishes: not lifted past the game's dead zone yet.
    struct Touch { var frame = GamepadFrame(); var left = SIMD2<Double>.zero, right = SIMD2<Double>.zero }

    var onFrame: ((GamepadFrame) -> Void)?

    private let lock = NSLock()
    private let motion = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()
    private var touch = Touch()
    private var aim = GyroAim()
    private var gyro = SIMD2<Double>.zero
    private var steer = 0.0
    private var mode = PadGyroMode.off
    private var deadZone = 0.12
    private var paused = false
    private var orientation = UIInterfaceOrientation.landscapeRight

    static var hasGyro: Bool { CMMotionManager().isDeviceMotionAvailable }

    /// Reads the settings and starts or stops the sensors to suit. On the main thread.
    func configure() {
        let s = AppSettings.shared
        lock.lock()
        mode = s.padGyro
        deadZone = Double(s.padDeadZone) / 100
        aim = GyroAim(sensitivity: Double(s.padGyroSensitivity), invertVertical: s.padGyroInvert)
        gyro = .zero; steer = 0
        lock.unlock()
        if s.padGyro == .off || !motion.isDeviceMotionAvailable { motion.stopDeviceMotionUpdates() }
        else if !motion.isDeviceMotionActive {
            motion.deviceMotionUpdateInterval = 1.0 / 100
            motion.startDeviceMotionUpdates(to: motionQueue) { [weak self] m, _ in if let m { self?.moved(m) } }
        }
        publish()
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
        lock.lock(); touch = Touch(); gyro = .zero; steer = 0; lock.unlock()
        publish()
    }

    func setOrientation(_ o: UIInterfaceOrientation) { lock.lock(); orientation = o; lock.unlock() }
    func setPaused(_ p: Bool) { lock.lock(); paused = p; gyro = .zero; steer = 0; aim.reset(); lock.unlock(); publish() }
    func set(_ t: Touch) { lock.lock(); touch = t; lock.unlock(); publish() }

    private func moved(_ m: CMDeviceMotion) {
        lock.lock()
        let o = orientation
        // From the device's axes (portrait) to the screen's as it is held.
        func screen(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
            switch o {
            case .landscapeRight: SIMD3(-y, x, z)
            case .landscapeLeft: SIMD3(y, -x, z)
            case .portraitUpsideDown: SIMD3(-x, -y, z)
            default: SIMD3(x, y, z)
            }
        }
        let gravity = screen(m.gravity.x, m.gravity.y, m.gravity.z)
        let degrees = 180 / Double.pi
        let rate = screen(m.rotationRate.x, m.rotationRate.y, m.rotationRate.z) * degrees
        let wish = aim.update(rate: rate, gravity: gravity)
        let aims = mode == .always || (mode == .aiming && touch.frame.leftTrigger > 0.2)
        gyro = aims && !paused ? wish : .zero
        steer = mode == .steering && !paused ? GyroAim.steer(gravity: gravity, lock: 60 - 4 * aim.sensitivity) : 0
        lock.unlock()
        publish()
    }

    private func publish() {
        lock.lock()
        var f = touch.frame
        var left = touch.left
        if abs(steer) > abs(left.x) { left.x = steer }
        let l = FloatingStick.lifted(left, deadZone: deadZone)
        let r = FloatingStick.lifted(touch.right + gyro, deadZone: deadZone)
        f.leftX = Float(l.x); f.leftY = Float(l.y); f.rightX = Float(r.x); f.rightY = Float(r.y)
        // Handed over under the lock: the two threads must not send their states in the wrong order.
        onFrame?(f)
        lock.unlock()
    }
}
#endif
