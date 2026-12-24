#if os(macOS)
import Foundation
import Network
import CryptoKit

/// The Mac's side of "use the phone as a controller": announces itself on the local network, asks the person at the
/// Mac about a phone it doesn't know, and plugs each phone in as a controller of its own (`GamepadInput.attach`).
final class PadHost: ObservableObject, @unchecked Sendable {
    static let shared = PadHost()

    struct Request: Identifiable, Equatable { let id: Data; let name: String; let code: String }
    struct Phone: Identifiable, Equatable { let id: Data; let name: String; let slot: Int? }
    struct Known: Codable, Equatable { let key: Data; var name: String }

    // Published on the main thread.
    /// A phone waiting to be let in.
    @Published private(set) var request: Request?
    @Published private(set) var phones: [Phone] = []
    /// Phones that were let in before.
    @Published private(set) var known: [Known]
    @Published private(set) var port: NWEndpoint.Port?

    private final class Peer {
        let connection: NWConnection
        var key = Data(), name = "", phoneNonce = Data(), hostNonce = Data()
        /// The keys in use, and the ones of a newer hello until something arrives that was sealed with them: a hello
        /// is not proof of who sent it, so on its own it must not cut off the phone that is playing.
        var cipher: PadCipher?, next: PadCipher?
        var pad: RemotePad?, slot: Int?
        var heard = PadHost.now
        var inputs = 0
        var toldFull = false
        /// The player chose to be controller 1.
        var first = false
        init(_ c: NWConnection) { connection = c }
    }

    private let queue = DispatchQueue(label: "app.igreenlight.pad-host", qos: .userInteractive)
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private static let knownKey = "phonePads"

    // On `queue`.
    private var listener: NWListener?
    private var wanted = false
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var identity: Curve25519.KeyAgreement.PrivateKey?
    private var allowed: Set<Data>
    private var refusedAt: [Data: TimeInterval] = [:]
    private var asking: Request?
    private var housekeeping: DispatchSourceTimer?
    private var rumbleID: UInt32 = 0

    private let defaults: UserDefaults
    private let advertises: Bool

    /// The arguments are for the tests: a key that isn't in the Keychain, and nothing announced on the network.
    init(identity: Curve25519.KeyAgreement.PrivateKey? = nil, defaults: UserDefaults = .standard, advertises: Bool = true) {
        self.identity = identity
        self.defaults = defaults
        self.advertises = advertises
        let stored = defaults.data(forKey: Self.knownKey).flatMap { try? JSONDecoder().decode([Known].self, from: $0) } ?? []
        known = stored
        allowed = Set(stored.map(\.key))
    }

    /// UDP on the network the Mac is on. Not peer-to-peer Wi-Fi: that takes the radio off the network's channel
    /// again and again, which the stream would pay for (`AWDLHold`). Voice class goes ahead of other traffic in the air.
    static var parameters: NWParameters {
        let p = NWParameters.udp
        p.serviceClass = .interactiveVoice
        p.includePeerToPeer = false
        return p
    }

    func setEnabled(_ on: Bool) { queue.async { self.wanted = on; if !on { log("PhonePad", "phones as controllers: off") }; on ? self.start() : self.stop() } }

    // MARK: The person at the Mac
    func answer(_ r: Request, allow: Bool) {
        if allow {
            known.removeAll { $0.key == r.id }
            known.append(Known(key: r.id, name: r.name))
            save()
        }
        queue.async { [self] in
            if allow { allowed.insert(r.id) } else { refusedAt[r.id] = Self.now }
            if asking?.id == r.id { ask(nil) }
            for p in peers.values where p.key == r.id { reply(p) }
            log("PhonePad", "\(allow ? "let in" : "turned away") \(r.name)")
        }
    }

    func forget(_ k: Known) {
        known.removeAll { $0.key == k.key }
        save()
        queue.async { [self] in
            allowed.remove(k.key)
            for p in peers.values where p.key == k.key { drop(p, "forgotten") }
        }
    }

    private func save() { defaults.set(try? JSONEncoder().encode(known), forKey: Self.knownKey) }

    // MARK: Listening
    private func start() {
        guard wanted, listener == nil else { return }
        if identity == nil { identity = PadIdentity.load("pad-host-key") }
        do {
            let l = try NWListener(using: Self.parameters)
            if advertises { l.service = NWListener.Service(type: PadWire.service) }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self, weak l] state in
                switch state {
                case .ready:
                    let port = l?.port
                    log("PhonePad", "ready for phones on port \(port?.rawValue ?? 0)")
                    DispatchQueue.main.async { self?.port = port }
                case .waiting(let error): log("PhonePad", "listener waits: \(error)")
                case .failed(let error):
                    log("PhonePad", "listener failed: \(error); again in 5 s")
                    l?.cancel()
                    guard let self, self.listener === l else { return }
                    self.listener = nil
                    self.queue.asyncAfter(deadline: .now() + 5) { self.start() }
                default: break
                }
            }
            listener = l
            l.start(queue: queue)
        } catch { log("PhonePad", "can't listen: \(error)") }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.tidy() }
        housekeeping?.cancel()
        t.resume()
        housekeeping = t
    }

    private func stop() {
        listener?.cancel(); listener = nil
        housekeeping?.cancel(); housekeeping = nil
        for p in peers.values { drop(p, "turned off") }
        ask(nil)
    }

    private func accept(_ c: NWConnection) {
        // Far more than there are controllers; only so that junk on the network can't pile up.
        guard peers.count < 16 else { c.cancel(); return }
        let p = Peer(c)
        peers[ObjectIdentifier(c)] = p
        c.stateUpdateHandler = { [weak self, weak p] state in
            if case .failed = state, let p { self?.drop(p, "connection failed") }
        }
        c.start(queue: queue)
        receive(p)
    }

    private func receive(_ p: Peer) {
        p.connection.receiveMessage { [weak self, weak p] data, _, _, error in
            guard let self, let p, self.peers[ObjectIdentifier(p.connection)] === p else { return }
            if let data, let d = PadWire.decode(data) { self.handle(d, from: p) }
            if let error { self.drop(p, "\(error)"); return }
            self.receive(p)
        }
    }

    // MARK: Talking to a phone
    private func handle(_ d: PadWire.Datagram, from p: Peer) {
        switch d {
        case .hello(let key, let nonce, let name):
            if p.phoneNonce != nonce || p.key != key {
                // A phone in play keeps its key; another one gets a connection of its own.
                guard p.cipher == nil || p.key == key, let identity else { return }
                p.key = key
                p.phoneNonce = nonce
                p.hostNonce = PadWire.newNonce()
                p.next = PadCipher(own: identity, peer: key, phoneNonce: nonce, hostNonce: p.hostNonce, isHost: true)
                guard p.next != nil else { return }
            }
            p.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? "iPhone" : name
            p.heard = Self.now
            reply(p)
        case .sealed(let counter, let box):
            guard allowed.contains(p.key) else { return }
            var message = p.cipher?.open(counter: counter, box: box)
            if message == nil, let m = p.next?.open(counter: counter, box: box) {
                message = m
                p.cipher = p.next
                p.next = nil
                if case .input(_, _, let first) = m { p.first = first }
                join(p)
            }
            guard let message else { return }
            p.heard = Self.now
            switch message {
            case .input(let frame, let sentAt, let first):
                if first != p.first {
                    p.first = first
                    if let pad = p.pad { GamepadInput.shared.detach(pad); p.pad = nil; p.slot = nil }
                    join(p)
                }
                p.pad?.receive(frame, now: p.heard)
                p.inputs += 1
                // About ten times a second: tells the phone it is still connected, and how fast.
                if p.inputs % 12 == 1 {
                    let held = UInt32(max(0, (Self.now - p.heard) * 1_000_000))
                    send(.status(echo: sentAt, held: held, slot: p.slot.map(UInt8.init), inGame: GamepadInput.shared.isFeedingGame), to: p)
                }
            case .bye: drop(p, "left")
            default: break
            }
        case .answer: break
        }
    }

    private func verdict(_ key: Data) -> PadWire.Verdict {
        if allowed.contains(key) { return .allowed }
        // Asked again after a while, in case "Don't Allow" was a slip.
        if let at = refusedAt[key], Self.now - at < 30 { return .refused }
        return .asking
    }

    private func reply(_ p: Peer) {
        guard let identity else { return }
        let v = verdict(p.key), hostKey = identity.publicKey.rawRepresentation
        if v == .asking {
            let r = Request(id: p.key, name: p.name, code: PadWire.code(phoneKey: p.key, hostKey: hostKey, phoneNonce: p.phoneNonce, hostNonce: p.hostNonce))
            // One at a time; the next phone keeps saying hello and gets its turn.
            if asking == nil || asking?.id == p.key, asking != r { ask(r) }
        }
        let d = PadWire.encode(.answer(v, phoneNonce: p.phoneNonce, key: hostKey, nonce: p.hostNonce))
        p.connection.send(content: d, completion: .idempotent)
    }

    private func send(_ m: PadWire.Message, to p: Peer) {
        guard let d = p.cipher?.seal(m) else { return }
        p.connection.send(content: d, completion: .idempotent)
    }

    /// The phone proved who it is: plug it in, or carry on with the controller it already was.
    private func join(_ p: Peer) {
        for old in peers.values where old !== p && old.key == p.key {
            if p.pad == nil, old.pad != nil { p.pad = old.pad; p.slot = old.slot; old.pad = nil }
            drop(old, "replaced")
        }
        if p.pad == nil {
            let key = p.key
            let pad = RemotePad { [weak self] r in self?.queue.async { self?.rumble(r, key: key) } }
            p.slot = GamepadInput.shared.attach(pad, first: p.first)
            p.pad = p.slot == nil ? nil : pad
            if let slot = p.slot { log("PhonePad", "\(p.name) joined as controller \(slot + 1)") }
            else if !p.toldFull { p.toldFull = true; log("PhonePad", "no room for \(p.name): all four controllers are taken") }
        }
        publish()
    }

    private func rumble(_ r: PadRumble, key: Data) {
        guard let p = peers.values.first(where: { $0.key == key && $0.pad != nil }) else { return }
        rumbleID &+= 1
        let id = rumbleID
        send(.rumble(id: id, r), to: p)
        for again in [0.012, 0.03] {
            queue.asyncAfter(deadline: .now() + again) { [weak self, weak p] in
                guard let self, let p, self.rumbleID == id else { return }
                self.send(.rumble(id: id, r), to: p)
            }
        }
    }

    private func drop(_ p: Peer, _ why: String) {
        guard peers.removeValue(forKey: ObjectIdentifier(p.connection)) != nil else { return }
        p.connection.cancel()
        if let pad = p.pad {
            GamepadInput.shared.detach(pad)
            log("PhonePad", "\(p.name) unplugged: \(why)")
        }
        publish()
    }

    private func tidy() {
        let now = Self.now
        // Long enough for a phone call to be declined without the game pausing for a lost controller.
        for p in peers.values where now - p.heard > 10 { drop(p, "not heard for 10 s") }
        // The phone gave up waiting: take the question away.
        if let asking, !peers.values.contains(where: { $0.key == asking.id && now - $0.heard < 3 }) { ask(nil) }
        // A controller may have made room since the phone found all four taken.
        for p in peers.values where p.cipher != nil && p.pad == nil { join(p) }
    }

    private func ask(_ r: Request?) {
        asking = r
        DispatchQueue.main.async { self.request = r }
    }

    private func publish() {
        let list = peers.values.filter { $0.cipher != nil }.map { Phone(id: $0.key, name: $0.name, slot: $0.slot) }.sorted { ($0.slot ?? 9) < ($1.slot ?? 9) }
        DispatchQueue.main.async { if self.phones != list { self.phones = list } }
    }
}
#endif

import CryptoKit
import Foundation

/// This device's own key pair, made on first use.
enum PadIdentity {
    static func load(_ account: String) -> Curve25519.KeyAgreement.PrivateKey {
        if let d = Keychain.get(account), let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: d) { return key }
        let key = Curve25519.KeyAgreement.PrivateKey()
        Keychain.set(key.rawRepresentation, for: account)
        return key
    }
}
