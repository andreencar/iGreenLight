import Foundation
import CryptoKit

/// What a phone used as a controller and the Mac say to each other, over UDP on the local network.
///
/// The phone finds the Mac with Bonjour and says hello until the Mac answers. The first time, the person at the Mac
/// has to allow it; both screens show the same four digits meanwhile. From then on every datagram is encrypted with
/// keys made from both sides' key pairs, so nothing else on the network can press buttons.
///
/// Every input datagram is the whole state of the pad, not a change to it: a lost one is made good by the next, a few
/// milliseconds later, and nothing is ever resent or waited for.
enum PadWire {
    static let service = "_igreenlight-pad._udp"
    static let nonceSize = 16
    private static let magic: [UInt8] = [0x69, 0x47, 0x50, 1]   // "iGP", version

    enum Verdict: UInt8 { case asking = 0, allowed = 1, refused = 2 }

    enum Datagram: Equatable {
        /// Phone → Mac, repeated until it is answered with a verdict.
        case hello(key: Data, nonce: Data, name: String)
        /// Mac → phone. `phoneNonce` says which hello it answers.
        case answer(Verdict, phoneNonce: Data, key: Data, nonce: Data)
        case sealed(counter: UInt64, box: Data)
    }

    static func encode(_ d: Datagram) -> Data {
        var w = ByteWriter()
        magic.forEach { w.u8($0) }
        switch d {
        case .hello(let key, let nonce, let name):
            w.u8(1)
            w.data.append(key); w.data.append(nonce)
            w.data.append(Data(name.utf8.prefix(120)))
        case .answer(let verdict, let phoneNonce, let key, let nonce):
            w.u8(2); w.u8(verdict.rawValue)
            w.data.append(phoneNonce); w.data.append(key); w.data.append(nonce)
        case .sealed(let counter, let box):
            w.u8(3); w.u64(counter)
            w.data.append(box)
        }
        return w.data
    }

    static func decode(_ data: Data) -> Datagram? {
        var r = PadReader(data)
        guard r.bytes(4) == Data(magic), let kind = r.u8() else { return nil }
        switch kind {
        case 1:
            guard let key = r.bytes(32), let nonce = r.bytes(nonceSize) else { return nil }
            // Shown to the person at the Mac: one short line, whatever the other side sent.
            let name = String(decoding: r.rest.prefix(120), as: UTF8.self)
                .components(separatedBy: .controlCharacters.union(.newlines)).joined()
            return .hello(key: key, nonce: nonce, name: String(name.prefix(40)))
        case 2:
            guard let v = r.u8().flatMap(Verdict.init(rawValue:)), let phoneNonce = r.bytes(nonceSize),
                  let key = r.bytes(32), let nonce = r.bytes(nonceSize) else { return nil }
            return .answer(v, phoneNonce: phoneNonce, key: key, nonce: nonce)
        case 3:
            guard let counter = r.u64() else { return nil }
            return .sealed(counter: counter, box: r.rest)
        default: return nil
        }
    }

    static func newNonce() -> Data { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) } }

    /// The digits both screens show while the Mac asks.
    static func code(phoneKey: Data, hostKey: Data, phoneNonce: Data, hostNonce: Data) -> String {
        let hash = SHA256.hash(data: phoneKey + hostKey + phoneNonce + hostNonce)
        let n = hash.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%04d", n % 10_000)
    }

    // MARK: Inside the sealed datagrams

    enum Message: Equatable {
        /// Phone → Mac. `sentAt` is the phone's clock in microseconds, which the Mac's status sends back.
        /// `first`: play as controller 1, together with whatever else is that on the Mac.
        case input(GamepadFrame, sentAt: UInt32, first: Bool = false)
        /// Phone → Mac: the player left, so the controller is unplugged at once.
        case bye
        /// Mac → phone. `echo` and `held`: the newest `sentAt`, and how many microseconds the Mac has had it.
        case status(echo: UInt32, held: UInt32, slot: UInt8?, inGame: Bool)
        /// Mac → phone. Sent several times over, since a lost "stop" would leave the phone buzzing; `id` tells them apart.
        case rumble(id: UInt32, PadRumble)
    }

    static func encode(_ m: Message) -> Data {
        var w = ByteWriter()
        switch m {
        case .input(let f, let sentAt, let first):
            w.u8(1); w.u32(sentAt); w.u16(f.buttonMask)
            for axis in [f.leftX, f.leftY, f.rightX, f.rightY] { w.u16(UInt16(bitPattern: InputPacket.axis(axis))) }
            w.u16(InputPacket.trigger(f.leftTrigger)); w.u16(InputPacket.trigger(f.rightTrigger))
            w.u8(first ? 1 : 0)
        case .bye:
            w.u8(2)
        case .status(let echo, let held, let slot, let inGame):
            w.u8(3); w.u32(echo); w.u32(held); w.u8(slot ?? 0xFF); w.u8(inGame ? 1 : 0)
        case .rumble(let id, let r):
            w.u8(4); w.u32(id)
            for motor in [r.heavy, r.light] { w.u16(InputPacket.trigger(motor)) }
            w.u16(r.durationMs); w.u16(r.delayMs); w.u8(r.repeatCount)
        }
        return w.data
    }

    static func message(_ data: Data) -> Message? {
        var r = PadReader(data)
        switch r.u8() {
        case 1:
            guard let sentAt = r.u32(), let mask = r.u16(),
                  let lx = r.u16(), let ly = r.u16(), let rx = r.u16(), let ry = r.u16(),
                  let lt = r.u16(), let rt = r.u16() else { return nil }
            func axis(_ v: UInt16) -> Float { max(-1, Float(Int16(bitPattern: v)) / 32767) }
            var f = GamepadFrame(buttonMask: mask)
            f.leftX = axis(lx); f.leftY = axis(ly); f.rightX = axis(rx); f.rightY = axis(ry)
            f.leftTrigger = Float(lt) / 65535; f.rightTrigger = Float(rt) / 65535
            return .input(f, sentAt: sentAt, first: r.u8() == 1)
        case 2: return .bye
        case 3:
            guard let echo = r.u32(), let held = r.u32(), let slot = r.u8(), let game = r.u8() else { return nil }
            return .status(echo: echo, held: held, slot: slot < 4 ? slot : nil, inGame: game != 0)
        case 4:
            guard let id = r.u32(), let heavy = r.u16(), let light = r.u16(),
                  let duration = r.u16(), let delay = r.u16(), let count = r.u8() else { return nil }
            return .rumble(id: id, PadRumble(heavy: Float(heavy) / 65535, light: Float(light) / 65535,
                                            durationMs: duration, delayMs: delay, repeatCount: count))
        default: return nil
        }
    }
}

/// The encryption of one connection: a key for each direction, and a counter that is also the nonce.
struct PadCipher {
    private let sendKey: SymmetricKey, receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var newest: UInt64 = 0

    /// Both sides make the same two keys. nil: the other side's key is not one.
    init?(own: Curve25519.KeyAgreement.PrivateKey, peer: Data, phoneNonce: Data, hostNonce: Data, isHost: Bool) {
        guard let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer),
              let secret = try? own.sharedSecretFromKeyAgreement(with: peerKey) else { return nil }
        func key(_ direction: String) -> SymmetricKey {
            secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: phoneNonce + hostNonce,
                                           sharedInfo: Data("iGreenLight pad \(direction)".utf8), outputByteCount: 32)
        }
        let toHost = key("to host"), toPhone = key("to phone")
        sendKey = isHost ? toPhone : toHost
        receiveKey = isHost ? toHost : toPhone
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var w = ByteWriter()
        w.u32(0); w.u64(counter)
        return try! ChaChaPoly.Nonce(data: w.data)   // always 12 bytes
    }

    mutating func seal(_ message: PadWire.Message) -> Data? {
        sent += 1
        guard let box = try? ChaChaPoly.seal(PadWire.encode(message), using: sendKey, nonce: Self.nonce(sent)) else { return nil }
        return PadWire.encode(.sealed(counter: sent, box: box.ciphertext + box.tag))
    }

    /// nil for anything forged, repeated, or older than what already came: old input is worth nothing.
    mutating func open(counter: UInt64, box: Data) -> PadWire.Message? {
        guard counter > newest, box.count > 16,
              let sealed = try? ChaChaPoly.SealedBox(nonce: Self.nonce(counter), ciphertext: box.dropLast(16), tag: box.suffix(16)),
              let plain = try? ChaChaPoly.open(sealed, using: receiveKey) else { return nil }
        newest = counter
        return PadWire.message(plain)
    }
}

struct PadReader {
    private let b: [UInt8]
    private var at = 0
    init(_ data: Data) { b = [UInt8](data) }
    var rest: Data { Data(b[at...]) }
    mutating func bytes(_ n: Int) -> Data? {
        guard at + n <= b.count else { return nil }
        defer { at += n }
        return Data(b[at..<at + n])
    }
    private mutating func integer<T: FixedWidthInteger>(_: T.Type) -> T? {
        let n = MemoryLayout<T>.size
        guard at + n <= b.count else { return nil }
        defer { at += n }
        return (0..<n).reduce(T(0)) { $0 | T(b[at + $1]) << T(8 * $1) }
    }
    mutating func u8() -> UInt8? { integer(UInt8.self) }
    mutating func u16() -> UInt16? { integer(UInt16.self) }
    mutating func u32() -> UInt32? { integer(UInt32.self) }
    mutating func u64() -> UInt64? { integer(UInt64.self) }
}

extension GamepadFrame {
    init(buttonMask m: UInt16) {
        self.init()
        func on(_ bit: UInt16) -> Bool { m & bit != 0 }
        nexus = on(2); menu = on(4); view = on(8)
        a = on(16); b = on(32); x = on(64); y = on(128)
        dpadUp = on(256); dpadDown = on(512); dpadLeft = on(1024); dpadRight = on(2048)
        leftShoulder = on(4096); rightShoulder = on(8192); leftThumb = on(16384); rightThumb = on(32768)
    }
}
