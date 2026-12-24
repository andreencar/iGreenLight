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
    private let hapticsQueue = DispatchQueue(label: "app.igreenlight.haptics", qos: .userInitiated)
    /// The newest rumble report for each pad that hasn't been played yet.
    private var pendingRumble: [Int: InputChannel.Vibration] = [:]
    private var rumbleDraining = false
    private var rumbleRetryAt: [Motor: TimeInterval] = [:]
    /// A stream is running. A report that arrives while one is being torn down would start a motor nobody stops.
    private var rumbleAllowed = false
    var deadzone: Float = 0.08
    /// Controllers by slot: the gamepad index the console sees. A controller keeps its slot for as long as it is
    /// connected (another one disconnecting doesn't move it); a new one takes the lowest free slot of the four.
    /// Refreshed when a controller connects or disconnects, so the 250 Hz input loop doesn't ask GameController each tick.
    private struct Slot {
        let slot: Int
        let controller: GCController
        let home: GCControllerButtonInput?
        #if os(macOS)
        var previousGesture: GCControllerElement.SystemGestureState?

        mutating func forwardHome(_ enabled: Bool) {
            guard let home else { return }
            if enabled, previousGesture == nil {
                previousGesture = home.preferredSystemGestureState
                home.preferredSystemGestureState = .disabled
                log("Gamepad", "Requested direct Home button input for pad \(slot)")
            } else if !enabled, let previousGesture {
                home.preferredSystemGestureState = previousGesture
                self.previousGesture = nil
            }
        }
        #endif
    }

    private var connected: [Slot] = []

    #if os(macOS)
    private var forwardingHome = false

    /// Limit the gesture override to sessions where the Mac sends controller input.
    func forwardHomeButton(_ enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        forwardingHome = enabled
        for index in connected.indices { connected[index].forwardHome(enabled) }
    }
    #endif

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
        #if os(macOS)
        for index in connected.indices where !present.contains(where: { $0 === connected[index].controller }) {
            connected[index].forwardHome(false)
        }
        #endif
        var kept = connected.filter { entry in present.contains { $0 === entry.controller } }
        for c in present where !kept.contains(where: { $0.controller === c }) {
            guard let slot = (0..<4).first(where: { s in remotes[s] == nil && !kept.contains { $0.slot == s } }) else { break }
            #if os(macOS)
            let home = c.physicalInputProfile.buttons[GCInputButtonHome] ?? c.extendedGamepad?.buttonHome
            var entry = Slot(slot: slot, controller: c, home: home)
            if home == nil { log("Gamepad", "No Home button exposed for pad \(slot)") }
            entry.forwardHome(forwardingHome)
            kept.append(entry)
            #else
            kept.append(Slot(slot: slot, controller: c, home: c.extendedGamepad?.buttonHome))
            #endif
        }
        connected = kept.sorted { $0.slot < $1.slot }
        #if os(iOS)
        // For `SystemEcho`: when A or B went down or came up. (Handlers run on the main queue; nothing else sets these.)
        for g in present.compactMap(\.extendedGamepad) {
            let changed: GCControllerButtonValueChangedHandler = { _, _, _ in
                let held = GCController.controllers().contains { ($0.extendedGamepad?.buttonA.isPressed ?? false) || ($0.extendedGamepad?.buttonB.isPressed ?? false) }
                SystemEcho.shared.notePad(held: held)
            }
            g.buttonA.pressedChangedHandler = changed
            g.buttonB.pressedChangedHandler = changed
        }
        #endif
        // A controller that left takes its haptic engine with it; a reconnect gets a fresh one. (The phone's own engine stays.)
        let alive = Set(kept.map { ObjectIdentifier($0.controller) }).union([ObjectIdentifier(self)])
        let departed = engines.filter { !alive.contains($0.key.owner) }.map(\.value)
        if !departed.isEmpty { hapticsQueue.async { for engine in departed { engine.stop() } } }
        engines = engines.filter { alive.contains($0.key.owner) }
        let pads = Set(present.compactMap { $0.extendedGamepad.map(ObjectIdentifier.init) })
        holdLock.lock(); holds = holds.filter { pads.contains($0.key) }; holdLock.unlock()
        players = players.filter { alive.contains($0.key.owner) }
        rumbleRetryAt = rumbleRetryAt.filter { alive.contains($0.key.owner) }
    }

    // MARK: Phones as controllers (`PadHost`)
    private var remotes: [Int: RemotePad] = [:]
    /// Phones that play as controller 1, merged into it like the keyboard: many games listen to no other.
    private var firsts: [RemotePad] = []
    private var framesAt: TimeInterval = -.infinity

    /// Plugs a phone in, and returns its slot. Unless it asks to be `first` it gets one of its own, never the first:
    /// that one is for whoever is at the Mac, whose keyboard and mouse are merged into it. nil: all are taken.
    func attach(_ pad: RemotePad, first: Bool = false) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if first { firsts.append(pad); return 0 }
        guard let slot = (1..<4).first(where: { s in remotes[s] == nil && !connected.contains { $0.slot == s } }) else { return nil }
        remotes[slot] = pad
        return slot
    }

    func detach(_ pad: RemotePad) {
        lock.lock(); remotes = remotes.filter { $0.value !== pad }; firsts.removeAll { $0 === pad }; lock.unlock()
        // A controller that found all four taken can have the place now.
        DispatchQueue.main.async { self.refreshControllers() }
    }

    /// A stream is reading the controllers right now.
    var isFeedingGame: Bool { lock.lock(); defer { lock.unlock() }; return ProcessInfo.processInfo.systemUptime - framesAt < 1 }

    private func remoteFrames() -> [GamepadFrame] {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        framesAt = now
        let pads = remotes
        lock.unlock()
        return pads.sorted { $0.key < $1.key }.map { slot, pad in
            var f = pad.frame(now: now)
            f.index = UInt8(slot)
            return f
        }
    }

    private var slots: [Slot] { lock.lock(); defer { lock.unlock() }; return connected }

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

    /// The phones are other players': they carry on while the app's own UI has this one's controller.
    func frames() -> [GamepadFrame] {
        var pads = localFrames()
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); let shared = firsts; lock.unlock()
        for phone in shared {
            let f = phone.frame(now: now)
            if let i = pads.firstIndex(where: { $0.index == 0 }) { pads[i] = pads[i].merged(with: f) } else { pads.insert(f, at: 0) }
        }
        return pads + remoteFrames()
    }

    private func localFrames() -> [GamepadFrame] {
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
        slots.compactMap { entry in
            guard let g = entry.controller.extendedGamepad else { return nil }
            var f = GamepadFrame()
            f.index = UInt8(entry.slot)
            f.a = g.buttonA.isPressed; f.b = g.buttonB.isPressed; f.x = g.buttonX.isPressed; f.y = g.buttonY.isPressed
            f.leftShoulder = g.leftShoulder.isPressed; f.rightShoulder = g.rightShoulder.isPressed
            f.leftThumb = g.leftThumbstickButton?.isPressed ?? false
            f.rightThumb = g.rightThumbstickButton?.isPressed ?? false
            f.menu = menuForGame(g)
            f.view = g.buttonOptions?.isPressed ?? false
            f.nexus = entry.home?.isPressed ?? false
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
        lock.lock()
        let own = remotes[v.gamepadIndex]
        let phones = !rumbleAllowed ? [] : own.map { [$0] } ?? (v.gamepadIndex == 0 ? firsts : [])
        lock.unlock()
        for phone in phones {
            let m = v.motors(hasTriggers: false)
            phone.onRumble(PadRumble(heavy: m.left, light: m.right, durationMs: UInt16(clamping: v.durationMs),
                                     delayMs: UInt16(clamping: v.delayMs), repeatCount: UInt8(clamping: v.repeatCount)))
        }
        if own != nil { return }
        // With the setting off, a report that stops the motors still goes through: one may be playing.
        let silent = v.leftMotor <= 0 && v.rightMotor <= 0 && v.leftTrigger <= 0 && v.rightTrigger <= 0
        guard AppSettings.shared.vibration || silent else { return }
        // Not on the caller's queue: that is the one the controller's input goes out on, and a haptic engine can
        // take its time (or fail slowly) to start. Only the newest report for a pad is worth playing.
        lock.lock()
        guard rumbleAllowed else { lock.unlock(); return }
        pendingRumble[v.gamepadIndex] = v
        let start = !rumbleDraining
        rumbleDraining = true
        lock.unlock()
        guard start else { return }
        hapticsQueue.async { [self] in
            while true {
                lock.lock()
                guard let (index, next) = pendingRumble.first else { rumbleDraining = false; lock.unlock(); return }
                pendingRumble[index] = nil
                lock.unlock()
                play(next)
            }
        }
    }

    /// On `hapticsQueue`. The lock is held only to read and store the engines and players, never across CoreHaptics.
    private func play(_ v: InputChannel.Vibration) {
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
        let now = ProcessInfo.processInfo.systemUptime
        for out in outputs {
            let key = Motor(owner: owner, locality: out.locality)
            lock.lock()
            let playing = players[key], retryAt = rumbleRetryAt[key] ?? 0
            let known0 = engines[key]
            players[key] = nil
            lock.unlock()
            var known = known0
            if let playing {
                do { try playing.stop(atTime: CHHapticTimeImmediate) } catch {
                    // The pattern can't be told to stop, so the motor would run to the pattern's end: stop its engine.
                    known?.stop()
                    known = nil
                    lock.lock(); engines[key] = nil; lock.unlock()
                    log("Gamepad", "haptics: stop failed (\(out.locality.rawValue)): \(error.localizedDescription); engine stopped")
                }
            }
            // A motor that just failed is left alone for a while, not asked again on every report.
            guard out.intensity > 0, !pulses.isEmpty, now >= retryAt else { continue }
            do {
                let engine: CHHapticEngine
                if let known { engine = known } else {
                    guard let e = makeEngine(out.locality) else { continue }
                    e.isAutoShutdownEnabled = true
                    try e.start()
                    lock.lock(); engines[key] = e; lock.unlock()
                    engine = e
                }
                var parameters = [CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1, out.intensity))]
                if let sharpness = out.sharpness { parameters.append(CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)) }
                let events = pulses.map {
                    CHHapticEvent(eventType: .hapticContinuous, parameters: parameters, relativeTime: $0.start, duration: $0.duration)
                }
                let player = try engine.makePlayer(with: CHHapticPattern(events: events, parameters: []))
                try player.start(atTime: CHHapticTimeImmediate)
                lock.lock(); players[key] = player; lock.unlock()
            } catch {
                // The engine may be dead (the controller's accessory was reset): drop it, so the next try starts a
                // fresh one, and wait before that try.
                lock.lock(); let dead = engines[key]; engines[key] = nil; rumbleRetryAt[key] = now + 10; lock.unlock()
                dead?.stop()
                log("Gamepad", "haptics error (\(out.locality.rawValue)): \(error.localizedDescription); trying again in 10 s")
            }
        }
    }

    /// A stream is starting: its rumble reports are played from here on.
    func startRumble() { lock.lock(); rumbleAllowed = true; lock.unlock() }

    /// Stops every motor: the stream ended, so no report will come to stop them.
    func stopRumble() {
        lock.lock()
        rumbleAllowed = false
        pendingRumble.removeAll()
        let phones = Array(remotes.values) + firsts
        lock.unlock()
        for phone in phones { phone.onRumble(PadRumble()) }
        // On the queue the reports play on, so that one being played right now has stored its engine and player
        // by the time they are collected. The engines too: a player that can't be stopped would leave its motor
        // running after the stream.
        hapticsQueue.async { [self] in
            lock.lock()
            let playing = Array(players.values), running = Array(engines.values)
            players.removeAll()
            engines.removeAll()
            lock.unlock()
            for player in playing { try? player.stop(atTime: CHHapticTimeImmediate) }
            for engine in running { engine.stop() }
        }
    }
}

/// Tells the system's own press of a button from one made by hand.
///
/// On an iPad the system also acts on a controller's A itself: as A comes up it presses an on-screen button of its
/// choosing, on top of what the app does with A (during a stream that button was Disconnect). The press arrives as
/// the button's action, a few hundredths of a second later; it is not a `UIPress` the app could refuse, and neither
/// making the button unfocusable nor claiming gamepad events with `GCEventInteraction` stops it. So the actions of
/// on-screen controls ask here first: an action that comes while A or B is held or just after one moved, with no
/// finger or pointer down shortly before, is the system's and is dropped. The app's own controller navigation
/// (`PadNavigator`) doesn't go through the controls' actions and is not affected.
final class SystemEcho: @unchecked Sendable {
    static let shared = SystemEcho()

    /// The decision, apart from the clock and the devices.
    struct State: Equatable {
        /// A or B is down.
        var padHeld = false
        /// When A or B last went down or came up.
        var lastPad: TimeInterval?
        var lastTouch: TimeInterval?
        /// How long after a controller button moved an action counts as the system's.
        static let padWindow: TimeInterval = 1
        /// How long after a finger came down an action counts as made by hand (a tap acts when the finger lifts).
        static let touchWindow: TimeInterval = 1

        func isEcho(now: TimeInterval) -> Bool {
            if let lastTouch, now >= lastTouch, now - lastTouch < Self.touchWindow { return false }
            if padHeld { return true }
            guard let lastPad, now >= lastPad else { return false }
            return now - lastPad < Self.padWindow
        }
    }

    private let lock = NSLock()
    private var state = State()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func notePad(held: Bool) { lock.lock(); state.padHeld = held; state.lastPad = now; lock.unlock() }
    func noteTouch() { lock.lock(); state.lastTouch = now; lock.unlock() }

    func run(_ control: String, _ action: () -> Void) {
        if isEcho {
            log("Input", "ignored the system's press of \(control) for a controller button")
            return
        }
        action()
    }

    var isEcho: Bool {
        #if os(iOS)
        lock.lock(); defer { lock.unlock() }
        return state.isEcho(now: now)
        #else
        return false
        #endif
    }
}

/// Runs the action of an on-screen control, unless it is the system pressing it for a controller button (`SystemEcho`).
func byHand(_ control: String, _ action: () -> Void) { SystemEcho.shared.run(control, action) }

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
