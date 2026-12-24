#if os(iOS)
import Foundation
import Network
import CryptoKit
import UIKit
import dnssd

/// The phone's side of `PadHost`: finds Macs, says hello, and then streams the pad's state.
///
/// A touch is sent the moment it is handled; besides that the state goes out 125 times a second. The steady stream
/// covers for lost datagrams and keeps the phone's Wi-Fi radio awake: left idle it naps, and the next press would
/// wait for it.
final class PadLink: ObservableObject, @unchecked Sendable {
    struct Mac: Identifiable, Equatable { let id: String; let endpoint: NWEndpoint }
    enum State: Equatable {
        case searching
        case connecting(String)
        /// The Mac is asking its person; both show the code.
        case asking(String, code: String)
        case refused(String)
        case playing(String)
        case reconnecting(String)
    }
    struct Health: Equatable { var slot: Int?; var inGame = false; var roundTripMs: Double? }

    @Published private(set) var macs: [Mac] = []
    @Published private(set) var state = State.searching
    @Published private(set) var health = Health()
    /// iOS doesn't let the app see the local network (Settings → Privacy → Local Network).
    @Published private(set) var blocked = false

    var onRumble: ((PadRumble) -> Void)?

    private let queue = DispatchQueue(label: "app.igreenlight.pad-link", qos: .userInteractive)
    private static let lastMacKey = "padLastMac"

    // On `queue`.
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var target: Mac?
    private var identity: Curve25519.KeyAgreement.PrivateKey?
    private var nonce = Data()
    private var cipher: PadCipher?
    private var timer: DispatchSourceTimer?
    private var frame = GamepadFrame()
    private var first = false
    private var sentAt: UInt64 = 0
    private var helloAt: UInt64 = 0
    private var openedAt: UInt64 = 0
    private var heardAt: UInt64 = 0
    private var everPlayed = false
    private var newestRumble: UInt32?
    private var roundTrip: Double?
    private var shownAt: UInt64 = 0
    private var name = "iPhone"

    private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    private static let ms: UInt64 = 1_000_000

    private static var parameters: NWParameters {
        let p = NWParameters.udp
        p.serviceClass = .interactiveVoice
        p.includePeerToPeer = false
        return p
    }

    @MainActor func start() {
        let name = UIDevice.current.name
        queue.async { [self] in
            self.name = name
            if identity == nil { identity = PadIdentity.load("pad-phone-key") }
            browse()
        }
    }

    func stop() {
        queue.async { [self] in
            leave()
            browser?.cancel(); browser = nil
        }
    }

    // MARK: Finding Macs
    private func browse() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: PadWire.service, domain: nil), using: Self.parameters)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { r -> Mac? in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                return Mac(id: name, endpoint: r.endpoint)
            }.sorted { $0.id < $1.id }
            guard let self else { return }
            DispatchQueue.main.async { self.macs = found; self.blocked = false }
            // The Mac used last time: no need to ask.
            if self.target == nil, let last = UserDefaults.standard.string(forKey: Self.lastMacKey), let mac = found.first(where: { $0.id == last }) {
                self.open(mac)
            }
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self else { return }
            switch state {
            case .waiting(let error):
                log("PhonePad", "browsing waits: \(error)")
                if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) { DispatchQueue.main.async { self.blocked = true } }
            case .failed(let error):
                log("PhonePad", "browsing failed: \(error)")
                b?.cancel()
                self.queue.asyncAfter(deadline: .now() + 2) {
                    guard self.browser === b else { return }
                    self.browser = nil
                    self.browse()
                }
            default: break
            }
        }
        browser = b
        b.start(queue: queue)
    }

    // MARK: Connecting
    func connect(_ mac: Mac) { queue.async { self.open(mac) } }

    /// Back to the list, by the player's choice: the controller is unplugged and this Mac isn't joined by itself again.
    func disconnect() {
        queue.async { [self] in
            UserDefaults.standard.removeObject(forKey: Self.lastMacKey)
            leave()
        }
    }

    private func leave() {
        if var c = cipher, let connection {
            for _ in 0..<3 { if let d = c.seal(.bye) { connection.send(content: d, completion: .idempotent) } }
            // Let them out before the socket closes.
            self.connection = nil
            queue.asyncAfter(deadline: .now() + 0.1) { connection.cancel() }
        }
        timer?.cancel(); timer = nil
        connection?.cancel(); connection = nil
        cipher = nil; target = nil; everPlayed = false; newestRumble = nil; roundTrip = nil
        show(.searching)
        silenceRumble()
    }

    private func open(_ mac: Mac) {
        timer?.cancel()
        target = mac
        everPlayed = false
        show(.connecting(mac.id))
        redial()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .microseconds(200))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// A new socket and a new hello. Also after a silence: the Mac may have restarted, or either side changed networks.
    private func redial() {
        guard let target else { return }
        connection?.cancel()
        cipher = nil
        nonce = PadWire.newNonce()
        openedAt = now
        helloAt = 0
        let c = NWConnection(to: target.endpoint, using: Self.parameters)
        connection = c
        c.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, self.connection === c else { return }
            if let data, let d = PadWire.decode(data) { self.handle(d) }
            // (`tick` notices the silence and dials again.)
            if error == nil { self.receive(c) }
        }
    }

    private func handle(_ d: PadWire.Datagram) {
        guard let target else { return }
        switch d {
        case .answer(let verdict, let phoneNonce, let key, let hostNonce):
            guard phoneNonce == nonce, cipher == nil, let identity else { return }
            heardAt = now
            switch verdict {
            case .asking:
                show(.asking(target.id, code: PadWire.code(phoneKey: identity.publicKey.rawRepresentation, hostKey: key, phoneNonce: nonce, hostNonce: hostNonce)))
            case .refused:
                timer?.cancel(); timer = nil
                connection?.cancel(); connection = nil
                show(.refused(target.id))
            case .allowed:
                cipher = PadCipher(own: identity, peer: key, phoneNonce: nonce, hostNonce: hostNonce, isHost: false)
                transmit()
            }
        case .sealed(let counter, let box):
            guard let m = cipher?.open(counter: counter, box: box) else { return }
            heardAt = now
            switch m {
            case .status(let echo, let held, let slot, let inGame):
                if !everPlayed || shown != .playing(target.id) {
                    everPlayed = true
                    UserDefaults.standard.set(target.id, forKey: Self.lastMacKey)
                    show(.playing(target.id))
                    log("PhonePad", "connected to a Mac as controller \(slot.map { "\($0 + 1)" } ?? "none")")
                }
                let ms = Double(micros &- echo &- held) / 1000
                if ms < 2000 { roundTrip = roundTrip.map { $0 * 0.85 + ms * 0.15 } ?? ms }
                let h = Health(slot: slot.map(Int.init), inGame: inGame, roundTripMs: roundTrip)
                // The number is for reading, twice a second; the rest shows at once.
                if h.slot != shownHealth.slot || h.inGame != shownHealth.inGame || now - shownAt > 500 * Self.ms {
                    shownAt = now
                    shownHealth = h
                    DispatchQueue.main.async { self.health = h }
                }
            case .rumble(let id, let r):
                guard id != newestRumble else { return }
                newestRumble = id
                onRumble?(r)
            default: break
            }
        case .hello: break
        }
    }

    // MARK: Sending
    private var micros: UInt32 { UInt32(truncatingIfNeeded: now / 1000) }

    /// The pad changed.
    func send(_ f: GamepadFrame) {
        queue.async { [self] in
            guard f != frame else { return }
            frame = f
            transmit()
        }
    }

    /// Play as controller 1, or as one of its own.
    func setFirst(_ on: Bool) { queue.async { self.first = on; self.transmit() } }

    private func transmit() {
        guard let connection, let d = cipher?.seal(.input(frame, sentAt: micros, first: first)) else { return }
        sentAt = now
        connection.send(content: d, completion: .idempotent)
    }

    private func tick() {
        guard let target, let connection, let identity else { return }
        let t = now
        if cipher != nil {
            if t - heardAt > 1500 * Self.ms {
                show(everPlayed ? .reconnecting(target.id) : .connecting(target.id))
                silenceRumble()
                redial()
            } else if t - sentAt >= 7 * Self.ms { transmit() }
            return
        }
        guard t - helloAt > 300 * Self.ms else { return }
        // No answer at all for a while: perhaps the address changed.
        if t - max(openedAt, heardAt) > 3000 * Self.ms {
            show(everPlayed ? .reconnecting(target.id) : .connecting(target.id))
            redial()
            return
        }
        helloAt = t
        connection.send(content: PadWire.encode(.hello(key: identity.publicKey.rawRepresentation, nonce: nonce, name: name)), completion: .idempotent)
    }

    // MARK: Showing
    private var shown = State.searching
    private var shownHealth = Health()
    private func show(_ s: State) {
        guard s != shown else { return }
        shown = s
        if s == .searching { shownHealth = Health() }
        let h = shownHealth
        DispatchQueue.main.async { self.state = s; self.health = h }
    }

    private func silenceRumble() { onRumble?(PadRumble()) }
}
#endif
