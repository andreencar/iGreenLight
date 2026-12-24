import CryptoKit
import Foundation
import Network
import simd
import Testing
@testable import iGreenLight

/// `#expect` can't call a mutating method on a local value; on one held by a class it can.
private final class Box<T> { var v: T; init(_ v: T) { self.v = v } }
private extension Box<PadCipher> { func seal(_ m: PadWire.Message) -> Data? { v.seal(m) } }
private extension Box<FloatingStick> { func move(_ p: SIMD2<Double>) -> Bool { v.move(p) } }
private extension Box<GyroAim> { func update(rate: SIMD3<Double>, gravity: SIMD3<Double>) -> SIMD2<Double> { v.update(rate: rate, gravity: gravity) } }

@Suite struct PadWireTests {
    private func pair() throws -> (phone: Box<PadCipher>, host: Box<PadCipher>) {
        let phone = Curve25519.KeyAgreement.PrivateKey(), host = Curve25519.KeyAgreement.PrivateKey()
        let a = PadWire.newNonce(), b = PadWire.newNonce()
        return (Box(try #require(PadCipher(own: phone, peer: host.publicKey.rawRepresentation, phoneNonce: a, hostNonce: b, isHost: false))),
                Box(try #require(PadCipher(own: host, peer: phone.publicKey.rawRepresentation, phoneNonce: a, hostNonce: b, isHost: true))))
    }

    private func open(_ d: Data, with c: Box<PadCipher>) -> PadWire.Message? {
        guard case .sealed(let counter, let box) = PadWire.decode(d) else { return nil }
        return c.v.open(counter: counter, box: box)
    }

    @Test func inputSurvivesTheTrip() throws {
        let (phone, host) = try pair()
        var f = GamepadFrame(a: true, dpadLeft: true, rightThumb: true)
        f.nexus = true
        f.leftX = -1; f.rightY = 0.5; f.leftTrigger = 1; f.rightTrigger = 0.25
        let d = try #require(phone.seal(.input(f, sentAt: 0xDEADBEEF)))
        guard case .input(let g, let at, _) = open(d, with: host) else { Issue.record("not input"); return }
        #expect(at == 0xDEADBEEF)
        #expect(g.buttonMask == f.buttonMask)
        #expect(g.leftX == -1 && abs(g.rightY - 0.5) < 0.001 && g.leftTrigger == 1 && abs(g.rightTrigger - 0.25) < 0.001)
    }

    @Test func everyButtonComesBack() {
        for bit in 1..<16 { #expect(GamepadFrame(buttonMask: 1 << bit).buttonMask == 1 << bit) }
    }

    @Test func repeatedOldAndForgedAreRefused() throws {
        let (phone, host) = try pair()
        let first = try #require(phone.seal(.bye)), second = try #require(phone.seal(.bye))
        #expect(open(second, with: host) == .bye)
        #expect(open(second, with: host) == nil)
        #expect(open(first, with: host) == nil)
        var forged = try #require(phone.seal(.bye))
        forged[forged.count - 1] ^= 1
        #expect(open(forged, with: host) == nil)
        let third = try #require(phone.seal(.bye))
        // A forged counter must not shut out what follows.
        #expect(open(PadWire.encode(.sealed(counter: .max, box: Data(count: 40))), with: host) == nil)
        #expect(open(third, with: host) == .bye)
        // What the phone sent can't be played back to the phone.
        #expect(open(first, with: phone) == nil)
    }

    @Test func handshakeRoundTripAndJunk() {
        let key = Data(repeating: 7, count: 32), nonce = PadWire.newNonce()
        #expect(PadWire.decode(PadWire.encode(.hello(key: key, nonce: nonce, name: "Sam’s\niPhone"))) == .hello(key: key, nonce: nonce, name: "Sam’siPhone"))
        let answer = PadWire.Datagram.answer(.asking, phoneNonce: nonce, key: key, nonce: nonce)
        #expect(PadWire.decode(PadWire.encode(answer)) == answer)
        let full = PadWire.encode(answer)
        for n in 0..<full.count { #expect(PadWire.decode(full.prefix(n)) == nil) }
        for n in 0..<24 { #expect(PadWire.message(Data([1]) + Data(count: n)) == nil || n >= 18) }
        #expect(PadWire.message(Data()) == nil)
    }

    @Test func statusAndRumble() throws {
        let (phone, host) = try pair()
        let s = PadWire.Message.status(echo: 5, held: 6, slot: 1, inGame: true)
        let ds = try #require(host.seal(s))
        #expect(open(ds, with: phone) == s)
        let r = PadWire.Message.rumble(id: 9, PadRumble(heavy: 1, light: 0, durationMs: 300, delayMs: 10, repeatCount: 2))
        let dr = try #require(host.seal(r))
        #expect(open(dr, with: phone) == r)
    }
}

@Suite struct PadFeelTests {
    @Test func stickStartsWhereTheThumbLandsAndTrails() {
        let s = Box(FloatingStick(radius: 50, rest: 0))
        s.v.begin(SIMD2(200, 100))
        #expect(s.v.value == .zero)
        #expect(s.move(SIMD2(350, 100)))          // the rim, once
        #expect(!s.move(SIMD2(360, 100)))
        #expect(abs(s.v.value.x - 1) < 0.001)
        // 25 points back from the far point is half a stick at once, not after the 110 it had overshot.
        s.v.move(SIMD2(335, 100))
        #expect(abs(s.v.value.x - 0.5) < 0.001)
        s.v.move(SIMD2(310, 50))
        #expect(s.v.value.y > 0.9)                  // up the screen is up
        s.v.end()
        #expect(s.v.value == .zero)
    }

    @Test func aStickIsFeltAsItMoves() {
        var texture = StickTexture(), t = 0.0
        func bumps(_ path: [SIMD2<Double>]) -> [StickTexture.Bump] {
            path.compactMap { p in t += 0.02; return texture.move(offset: p, atRim: simd_length(p) >= 0.995, now: t) }
        }
        // Out: notches that get firmer, then the stop, once.
        let out = bumps((0...50).map { SIMD2(Double($0) / 50, 0) })
        let levels = out.compactMap { if case .notch(let v) = $0 { v } else { nil } }
        #expect(levels.count >= 5 && levels == levels.sorted())
        #expect(out.filter { $0 == .rim }.count == 1 && out.last == .rim)
        // A quarter of the way round the rim is grain, holding still is nothing.
        let round = bumps((0...90).map { SIMD2(cos(Double($0) * .pi / 180), sin(Double($0) * .pi / 180)) })
        #expect(round.count >= 5 && round.allSatisfy { $0 == .grain })
        #expect(bumps(Array(repeating: SIMD2(0, 1), count: 20)).isEmpty)
        // Back through the centre, once; a thumb trembling between two notches feels nothing.
        #expect(bumps((0...50).map { SIMD2(0, 1 - Double($0) / 50) }).filter { $0 == .center }.count == 1)
        #expect(bumps((0..<40).map { SIMD2(0, $0 % 2 == 0 ? 0.13 : 0.16) }).count <= 1)
    }

    @Test func theStopIsFeltEvenRightAfterANotch() {
        var texture = StickTexture()
        let first = texture.move(offset: SIMD2(0.9, 0), atRim: false, now: 1)
        let second = texture.move(offset: SIMD2(1, 0), atRim: true, now: 1.001)
        #expect(first == .notch(0.9) && second == .rim)
    }

    @Test func liftStartsAtTheDeadZoneAndEndsAtFull() {
        #expect(FloatingStick.lifted(.zero, deadZone: 0.2) == .zero)
        #expect(abs(simd_length(FloatingStick.lifted(SIMD2(0.001, 0), deadZone: 0.2)) - 0.2) < 0.01)
        #expect(abs(simd_length(FloatingStick.lifted(SIMD2(3, 4), deadZone: 0.2)) - 1) < 0.0001)
    }

    @Test func turningRightAimsRightHoweverThePhoneIsHeld() {
        // About the room's vertical, clockwise from above, at 30 °/s: down is the axis.
        for g in [SIMD3(0.0, -1, 0), SIMD3(0, 0, -1), simd_normalize(SIMD3(0, -1, -1))] {
            let t = GyroAim.turn(rate: g * 30, gravity: g)
            #expect(abs(t.x - 30) < 0.01 && abs(t.y) < 0.01)
        }
        // Tipping the phone back aims up.
        #expect(GyroAim.turn(rate: SIMD3(20, 0, 0), gravity: SIMD3(0, -1, 0)).y == 20)
    }

    @Test func aStillHandAimsNowhereAndAFlickIsImmediate() {
        let aim = Box(GyroAim(sensitivity: 3))
        let g = SIMD3(0.0, -1, 0)
        for i in 0..<50 { #expect(aim.update(rate: SIMD3(0.1, i % 2 == 0 ? 0.2 : -0.2, 0), gravity: g) == .zero) }
        // The first sample of a flick comes out whole.
        #expect(abs(aim.update(rate: SIMD3(0, -60, 0), gravity: g).x - 60 * 3 / GyroAim.fullStick) < 0.01)
        #expect(simd_length(aim.update(rate: .zero, gravity: g)) < 0.01)
    }

    @Test func steeringFollowsTheWheel() {
        #expect(GyroAim.steer(gravity: SIMD3(0, -1, 0), lock: 45) == 0)
        // Clockwise: the right edge goes down.
        #expect(GyroAim.steer(gravity: SIMD3(0.5, -0.866, 0), lock: 45) > 0.6)
        #expect(GyroAim.steer(gravity: SIMD3(-1, 0, 0), lock: 45) == -1)
        #expect(GyroAim.steer(gravity: SIMD3(0.1, 0.1, -1), lock: 45) == 0)
    }

    @Test func rumbleRepeatsWithItsPauses() {
        let r = PadRumble(heavy: 1, light: 0.5, durationMs: 100, delayMs: 50, repeatCount: 1)
        #expect(r.levels(at: 0.02).heavy == 0)
        #expect(r.levels(at: 0.1).heavy == 1 && r.levels(at: 0.1).light == 0.5)
        #expect(r.levels(at: 0.17).heavy == 0)
        #expect(r.levels(at: 0.25).heavy == 1)
        #expect(r.levels(at: 0.31).heavy == 0)
        #expect(PadRumble().length == 0)
    }

    @Test func aTapThatArrivesInOneBurstIsStillSeen() {
        let pad = RemotePad()
        pad.receive(GamepadFrame(a: true), now: 10)
        pad.receive(GamepadFrame(), now: 10.0001)
        #expect(pad.frame(now: 10.01).a)
        #expect(!pad.frame(now: 10.05).a)
    }

    @Test func aSilentPhoneLetsGo() {
        let pad = RemotePad()
        var f = GamepadFrame(x: true); f.leftX = 1
        pad.receive(f, now: 10)
        #expect(pad.frame(now: 10.2).leftX == 1)
        #expect(pad.frame(now: 10.3) == GamepadFrame())
    }
}

#if os(macOS)
/// A made-up phone against the real host, over UDP on this Mac.
@Suite(.serialized) @MainActor struct PadHostTests {
    private final class FakePhone: @unchecked Sendable {
        let key = Curve25519.KeyAgreement.PrivateKey(), nonce = PadWire.newNonce()
        let connection: NWConnection
        private let lock = NSLock()
        private var cipher: PadCipher?
        private var _verdict: PadWire.Verdict?, _code: String?, _messages: [PadWire.Message] = []
        var verdict: PadWire.Verdict? { lock.withLock { _verdict } }
        var code: String? { lock.withLock { _code } }
        var messages: [PadWire.Message] { lock.withLock { _messages } }

        init(port: NWEndpoint.Port) {
            connection = NWConnection(host: "127.0.0.1", port: port, using: PadHost.parameters)
            connection.start(queue: DispatchQueue(label: "fake phone"))
            receive()
        }

        private func receive() {
            connection.receiveMessage { [weak self] data, _, _, error in
                guard let self else { return }
                if let data, let d = PadWire.decode(data) { lock.withLock { self.handle(d) } }
                if error == nil { receive() }
            }
        }

        private func handle(_ d: PadWire.Datagram) {
            switch d {
            case .answer(let v, _, let hostKey, let hostNonce):
                _verdict = v
                _code = PadWire.code(phoneKey: key.publicKey.rawRepresentation, hostKey: hostKey, phoneNonce: nonce, hostNonce: hostNonce)
                if cipher == nil { cipher = PadCipher(own: key, peer: hostKey, phoneNonce: nonce, hostNonce: hostNonce, isHost: false) }
            case .sealed(let counter, let box):
                if let m = cipher?.open(counter: counter, box: box) { _messages.append(m) }
            case .hello: break
            }
        }

        func hello() {
            connection.send(content: PadWire.encode(.hello(key: key.publicKey.rawRepresentation, nonce: nonce, name: "Test phone")), completion: .idempotent)
        }
        func send(_ m: PadWire.Message) {
            if let d = lock.withLock({ cipher?.seal(m) }) { connection.send(content: d, completion: .idempotent) }
        }
    }

    private func eventually(_ what: Comment, _ done: () -> Bool, each: () -> Void = {}) async throws {
        for _ in 0..<150 {
            each()
            if done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record(what)
    }

    private func remote(_ slot: Int) -> GamepadFrame? { GamepadInput.shared.frames().first { Int($0.index) == slot } }

    @Test func aPhoneAsksPlaysRumblesAndLeaves() async throws {
        let defaults = try #require(UserDefaults(suiteName: "PadHostTests"))
        defaults.removePersistentDomain(forName: "PadHostTests")
        let host = PadHost(identity: Curve25519.KeyAgreement.PrivateKey(), defaults: defaults, advertises: false)
        host.setEnabled(true)
        defer { host.setEnabled(false); defaults.removePersistentDomain(forName: "PadHostTests") }
        try await eventually("the host listens", { host.port != nil })
        let phone = FakePhone(port: try #require(host.port))

        // Asked about, with the same digits on both sides; until then nothing it sends counts.
        try await eventually("the Mac asks", { host.request != nil && phone.code != nil }, each: phone.hello)
        let request = try #require(host.request)
        #expect(request.name == "Test phone" && request.code == phone.code)
        #expect(phone.verdict == .asking)
        phone.send(.input(GamepadFrame(a: true), sentAt: 1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.phones.isEmpty)

        host.answer(request, allow: true)
        var held = GamepadFrame(b: true); held.leftX = 1
        try await eventually("it joins", { host.phones.first?.slot != nil }, each: { phone.send(.input(held, sentAt: 1)) })
        let slot = try #require(host.phones.first?.slot)
        #expect(slot >= 1)
        try await eventually("the game sees it", { remote(slot)?.b == true && remote(slot)?.leftX == 1 }, each: { phone.send(.input(held, sentAt: 2)) })
        try await eventually("the phone hears how it stands", { phone.messages.contains { if case .status(_, _, let s, _) = $0 { s == UInt8(slot) } else { false } } },
                             each: { phone.send(.input(held, sentAt: 3)) })

        GamepadInput.shared.startRumble()
        GamepadInput.shared.vibrate(.init(gamepadIndex: slot, leftMotor: 1, rightMotor: 0, leftTrigger: 0, rightTrigger: 0, durationMs: 200, delayMs: 0, repeatCount: 0))
        try await eventually("the rumble arrives", { phone.messages.contains { if case .rumble(_, let r) = $0 { r.heavy == 1 && r.durationMs == 200 } else { false } } })
        GamepadInput.shared.stopRumble()
        try await eventually("and is stopped", { phone.messages.contains { if case .rumble(_, let r) = $0 { r.isSilent } else { false } } })

        // It changes to controller 1: merged into that one, its own is gone, and the rumble follows.
        try await eventually("it is controller 1", { host.phones.first?.slot == 0 }, each: { phone.send(.input(held, sentAt: 4, first: true)) })
        try await eventually("which the game sees", { remote(0)?.b == true && remote(slot) == nil }, each: { phone.send(.input(held, sentAt: 5, first: true)) })
        GamepadInput.shared.startRumble()
        GamepadInput.shared.vibrate(.init(gamepadIndex: 0, leftMotor: 1, rightMotor: 0, leftTrigger: 0, rightTrigger: 0, durationMs: 333, delayMs: 0, repeatCount: 0))
        try await eventually("with its rumble", { phone.messages.contains { if case .rumble(_, let r) = $0 { r.durationMs == 333 } else { false } } })
        GamepadInput.shared.stopRumble()
        try await eventually("and back", { host.phones.first?.slot == slot && remote(0)?.b != true }, each: { phone.send(.input(held, sentAt: 6)) })

        phone.send(.bye)
        try await eventually("it is unplugged", { host.phones.isEmpty && remote(slot) == nil })
        #expect(host.known.map(\.name) == ["Test phone"])

        // Remembered by the next launch, and without touching the switch that turns all this on.
        let next = PadHost(identity: Curve25519.KeyAgreement.PrivateKey(), defaults: defaults, advertises: false)
        #expect(next.known == host.known)
        #expect(defaults.object(forKey: AppSettings.phonePadsKey) == nil)
    }

    @Test func aPhoneTurnedAwayStaysOut() async throws {
        let defaults = try #require(UserDefaults(suiteName: "PadHostTests2"))
        defaults.removePersistentDomain(forName: "PadHostTests2")
        let host = PadHost(identity: Curve25519.KeyAgreement.PrivateKey(), defaults: defaults, advertises: false)
        host.setEnabled(true)
        defer { host.setEnabled(false) }
        try await eventually("the host listens", { host.port != nil })
        let phone = FakePhone(port: try #require(host.port))
        try await eventually("the Mac asks", { host.request != nil && phone.code != nil }, each: phone.hello)
        host.answer(try #require(host.request), allow: false)
        try await eventually("it is told", { phone.verdict == .refused })
        for _ in 0..<5 { phone.send(.input(GamepadFrame(a: true), sentAt: 1)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(host.phones.isEmpty && host.known.isEmpty && host.request == nil)
    }
}
#endif
