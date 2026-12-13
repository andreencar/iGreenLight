import Foundation
import GameController
import CoreHaptics

/// GameController-based gamepad source (replaces Greenlight input/gamepad.ts, which polls the Gamepad API).
final class GamepadInput: @unchecked Sendable {
    static let shared = GamepadInput()

    private let lock = NSLock()
    /// One motor of one controller (or the phone's engine, owned by `self`).
    private struct Motor: Hashable { let owner: ObjectIdentifier; let locality: GCHapticsLocality }
    private var engines: [Motor: CHHapticEngine] = [:]
    private var players: [Motor: CHHapticPatternPlayer] = [:]
    var deadzone: Float = 0.08
    /// Controllers by slot: the gamepad index the console sees. A controller keeps its slot for as long as it is
    /// connected (another one disconnecting doesn't move it); a new one takes the lowest free slot of the four.
    /// Refreshed when a controller connects or disconnects, so the 250 Hz input loop doesn't ask GameController each tick.
    private var connected: [(slot: Int, controller: GCController)] = []

    init() {
        GCController.shouldMonitorBackgroundEvents = true
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController {
                let motors = c.haptics?.supportedLocalities.map(\.rawValue).sorted().joined(separator: ", ") ?? "none"
                log("Gamepad", "connected: \(c.vendorName ?? "?") (\(c.productCategory)), rumble motors: \(motors)")
            }
            self?.refreshControllers()
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { log("Gamepad", "disconnected: \(c.vendorName ?? "?")") }
            self?.refreshControllers()
        }
        GCController.startWirelessControllerDiscovery {}
        refreshControllers()
    }

    private func refreshControllers() {
        let present = GCController.controllers().filter { $0.extendedGamepad != nil }
        lock.lock(); defer { lock.unlock() }
        var kept = connected.filter { entry in present.contains { $0 === entry.controller } }
        for c in present where !kept.contains(where: { $0.controller === c }) {
            guard let slot = (0..<4).first(where: { s in !kept.contains { $0.slot == s } }) else { break }
            kept.append((slot, c))
        }
        connected = kept.sorted { $0.slot < $1.slot }
        // A controller that left takes its haptic engine with it; a reconnect gets a fresh one. (The phone's own engine stays.)
        let alive = Set(kept.map { ObjectIdentifier($0.controller) }).union([ObjectIdentifier(self)])
        engines = engines.filter { alive.contains($0.key.owner) }
        let pads = Set(present.compactMap { $0.extendedGamepad.map(ObjectIdentifier.init) })
        holdLock.lock(); holds = holds.filter { pads.contains($0.key) }; holdLock.unlock()
        players = players.filter { alive.contains($0.key.owner) }
    }

    private var slots: [(slot: Int, controller: GCController)] { lock.lock(); defer { lock.unlock() }; return connected }

    // MARK: Menu held for the stream menu
    private let holdLock = NSLock()
    private var holds: [ObjectIdentifier: MenuHold] = [:]
    private var holdOpened = false

    /// Whether the game is to see this pad's Menu as pressed. Both the input loop and `PadNavigator` call it, each
    /// at its own rate, so that the two agree on what was a press and what a hold.
    @discardableResult
    func menuForGame(_ g: GCExtendedGamepad) -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        let key = ObjectIdentifier(g)
        let (send, opened) = holds[key, default: MenuHold()].update(menu: g.buttonMenu.isPressed, view: g.buttonOptions?.isPressed ?? false, now: ProcessInfo.processInfo.systemUptime)
        if opened { holdOpened = true }
        return send
    }

    /// True once for each hold of Menu that became one.
    func takeMenuHold() -> Bool {
        holdLock.lock(); defer { holdLock.unlock() }
        defer { holdOpened = false }
        return holdOpened
    }

    /// Up to four extended gamepads, by slot.
    var controllers: [GCController] { slots.map(\.controller) }

    /// Asked of GameController directly: right for a connect / disconnect notification handler, which may run before
    /// this class has refreshed its own list.
    static var anyConnected: Bool { GCController.controllers().contains { $0.extendedGamepad != nil } }

    var controllerNames: [String] { controllers.map { $0.vendorName ?? "Controller" } }

    private func dz(_ v: Float) -> Float { abs(v) < deadzone ? 0 : v }

    private var _uiOwnsInput = false
    private var waitingForRelease = false
    /// The app's own UI (in-stream menu, a dialog) is using the controller: the console gets neutral pads meanwhile,
    /// and afterwards until every button has been let go, so the press that closed the menu doesn't reach the game.
    var uiOwnsInput: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _uiOwnsInput }
        set { lock.lock(); _uiOwnsInput = newValue; if newValue { waitingForRelease = true }; lock.unlock() }
    }
    /// Same hold-off at the start of a stream, for the A press that started it.
    func holdUntilReleased() { lock.lock(); waitingForRelease = true; lock.unlock() }

    func frames() -> [GamepadFrame] {
        let frames = liveFrames()
        lock.lock(); defer { lock.unlock() }
        guard _uiOwnsInput || waitingForRelease else { return frames }
        // (A worn trigger may not rest at exactly 0.)
        if !_uiOwnsInput, frames.allSatisfy({ $0.buttonMask == 0 && $0.leftTrigger < 0.1 && $0.rightTrigger < 0.1 }) {
            waitingForRelease = false
            return frames
        }
        return frames.map { var n = GamepadFrame(); n.index = $0.index; return n }
    }

    private func liveFrames() -> [GamepadFrame] {
        slots.compactMap { slot, c in
            guard let g = c.extendedGamepad else { return nil }
            var f = GamepadFrame()
            f.index = UInt8(slot)
            f.a = g.buttonA.isPressed; f.b = g.buttonB.isPressed; f.x = g.buttonX.isPressed; f.y = g.buttonY.isPressed
            f.leftShoulder = g.leftShoulder.isPressed; f.rightShoulder = g.rightShoulder.isPressed
            f.leftThumb = g.leftThumbstickButton?.isPressed ?? false
            f.rightThumb = g.rightThumbstickButton?.isPressed ?? false
            f.menu = menuForGame(g)
            f.view = g.buttonOptions?.isPressed ?? false
            f.nexus = g.buttonHome?.isPressed ?? false
            f.dpadUp = g.dpad.up.isPressed; f.dpadDown = g.dpad.down.isPressed
            f.dpadLeft = g.dpad.left.isPressed; f.dpadRight = g.dpad.right.isPressed
            // GameController: +Y is up, same as the Xbox wire format.
            f.leftX = dz(g.leftThumbstick.xAxis.value); f.leftY = dz(g.leftThumbstick.yAxis.value)
            f.rightX = dz(g.rightThumbstick.xAxis.value); f.rightY = dz(g.rightThumbstick.yAxis.value)
            f.leftTrigger = g.leftTrigger.value; f.rightTrigger = g.rightTrigger.value
            // Greenlight: View + Menu together opens the guide on controllers without a reachable home button.
            if f.view && f.menu { f.view = false; f.menu = false; f.nexus = true }
            return f
        }
    }

    /// Plays a rumble report from the console the way xbox.com/play does: each motor gets its own value (left and right
    /// handle, and the triggers where the pad has trigger motors), a new report replaces the one playing, and a repeat
    /// count plays it again. A pad with one actuator, and the phone, get the stronger of the two handle values.
    func vibrate(_ v: InputChannel.Vibration) {
        guard AppSettings.shared.vibration else { return }
        let list = slots
        let owner: ObjectIdentifier
        // A controller's motors take an intensity and nothing else (as SDL and Apple's rumble sample drive them);
        // the phone's Taptic Engine also takes a sharpness, which tells the light motor from the heavy one.
        var outputs: [(locality: GCHapticsLocality, intensity: Float, sharpness: Float?)]
        let makeEngine: (GCHapticsLocality) -> CHHapticEngine?
        if let controller = list.first(where: { $0.slot == v.gamepadIndex })?.controller, let haptics = controller.haptics {
            owner = ObjectIdentifier(controller)
            let has = haptics.supportedLocalities
            let triggers = has.contains(.leftTrigger) && has.contains(.rightTrigger)
            let m = v.motors(hasTriggers: triggers)
            // Left is the heavy low-frequency motor, right the light one.
            outputs = has.contains(.leftHandle) && has.contains(.rightHandle)
                ? [(.leftHandle, m.left, nil), (.rightHandle, m.right, nil)] : [(.default, max(m.left, m.right), nil)]
            if triggers { outputs += [(.leftTrigger, m.leftTrigger, nil), (.rightTrigger, m.rightTrigger, nil)] }
            makeEngine = { haptics.createEngine(withLocality: $0) }
        } else {
            #if os(iOS)
            // No controller (on-screen controls): rumble with the phone's own Taptic Engine.
            guard list.isEmpty, v.gamepadIndex == 0, CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
            owner = ObjectIdentifier(self)
            let m = v.motors(hasTriggers: false)
            outputs = [(.default, max(m.left, m.right), m.right > m.left ? 0.8 : 0.3)]
            makeEngine = { _ in
                let e = try? CHHapticEngine()
                e?.playsHapticsOnly = true
                return e
            }
            #else
            return
            #endif
        }
        let pulses = v.pulses
        lock.lock(); defer { lock.unlock() }
        for out in outputs {
            let key = Motor(owner: owner, locality: out.locality)
            try? players[key]?.stop(atTime: CHHapticTimeImmediate)
            players[key] = nil
            guard out.intensity > 0, !pulses.isEmpty else { continue }
            do {
                let engine: CHHapticEngine
                if let e = engines[key] { engine = e } else {
                    guard let e = makeEngine(out.locality) else { continue }
                    e.isAutoShutdownEnabled = true
                    try e.start()
                    engines[key] = e
                    engine = e
                }
                var parameters = [CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1, out.intensity))]
                if let sharpness = out.sharpness { parameters.append(CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)) }
                let events = pulses.map {
                    CHHapticEvent(eventType: .hapticContinuous, parameters: parameters, relativeTime: $0.start, duration: $0.duration)
                }
                let player = try engine.makePlayer(with: CHHapticPattern(events: events, parameters: []))
                try player.start(atTime: CHHapticTimeImmediate)
                players[key] = player
            } catch {
                log("Gamepad", "haptics error (\(out.locality.rawValue)): \(error.localizedDescription)")
            }
        }
    }

    /// Stops every motor: the stream ended, so no report will come to stop them.
    func stopRumble() {
        lock.lock(); defer { lock.unlock() }
        for player in players.values { try? player.stop(atTime: CHHapticTimeImmediate) }
        players.removeAll()
    }
}

/// Tells a press of Menu (≡) from a hold, for one controller: holding it opens the stream menu. The game is
/// told nothing while that is undecided: a press let go in time reaches
/// it as a short press afterwards, a hold never does. Menu pressed with View is the Xbox button, as it always was.
struct MenuHold {
    static let holdTime: TimeInterval = 0.6
    /// How long the press the game gets lasts.
    static let tapTime: TimeInterval = 0.1

    private enum Phase: Equatable { case idle, undecided(since: TimeInterval), held, passed, tap(until: TimeInterval) }
    private var phase = Phase.idle

    /// `send`: whether the game is to see Menu as pressed. `opened`: the hold has just become one.
    mutating func update(menu: Bool, view: Bool, now: TimeInterval) -> (send: Bool, opened: Bool) {
        if case .tap(let until) = phase {
            if now < until { return (true, false) }
            phase = .idle
        }
        switch phase {
        case .idle:
            guard menu else { return (false, false) }
            if view { phase = .passed; return (true, false) }
            phase = .undecided(since: now)
            return (false, false)
        case .undecided(let since):
            if !menu { phase = .tap(until: now + Self.tapTime); return (true, false) }
            if view { phase = .passed; return (true, false) }
            if now - since >= Self.holdTime { phase = .held; return (false, true) }
            return (false, false)
        case .held:
            if !menu { phase = .idle }
            return (false, false)
        case .passed:
            if !menu { phase = .idle }
            return (menu, false)
        case .tap:
            return (true, false)
        }
    }
}
