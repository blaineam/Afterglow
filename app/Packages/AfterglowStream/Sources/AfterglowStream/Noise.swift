import CryptoKit
import Foundation

/// The encryption of a session, as `streamer/src/crypto.rs` has it: Noise `IK` for a paired
/// phone, `IKpsk1` for pairing with the code's one-time secret.
enum Noise {
    static let prologue = Data("afterglow-stream-1".utf8)
    static let hello: UInt8 = 1, pair: UInt8 = 2, welcome: UInt8 = 3, data: UInt8 = 4
    static let header = 13

    static func nonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var b = Data(count: 4)
        b.append(n.littleEndianBytes)
        return try ChaChaPoly.Nonce(data: b)
    }

    static func hmac(_ key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    /// Shows the host that the sender knows its public key, before it does any costly work.
    static func stamp(host: Data, packet: Data) -> Data {
        hmac(Data(SHA256.hash(data: Data("afterglow-stamp-1".utf8) + host)), packet).prefix(16)
    }

    static func pairingKey(_ secret: Data) -> Data {
        Data(SHA256.hash(data: Data("afterglow-pair-1".utf8) + secret))
    }
}

/// The phone's half of the handshake.
struct Handshake {
    private var h: Data
    private var ck: Data
    private var key: Data?
    private var n: UInt64 = 0
    private let mine: Curve25519.KeyAgreement.PrivateKey
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private let host: Curve25519.KeyAgreement.PublicKey
    private let psk: Data?

    init(mine: Curve25519.KeyAgreement.PrivateKey, host: Data, secret: Data?,
         ephemeral: Curve25519.KeyAgreement.PrivateKey = .init()) throws {
        self.mine = mine
        self.ephemeral = ephemeral
        self.host = try .init(rawRepresentation: host)
        psk = secret.map(Noise.pairingKey)
        let name = Data("Noise_IK\(secret == nil ? "" : "psk1")_25519_ChaChaPoly_SHA256".utf8)
        h = name.count <= 32 ? name + Data(count: 32 - name.count) : Data(SHA256.hash(data: name))
        ck = h
        mixHash(Noise.prologue)
        mixHash(host)
    }

    private mutating func mixHash(_ d: Data) { h = Data(SHA256.hash(data: h + d)) }

    private mutating func derive(_ input: Data, _ count: Int) -> [Data] {
        let seed = Noise.hmac(ck, input)
        var out: [Data] = []
        for i in 1...count { out.append(Noise.hmac(seed, (out.last ?? Data()) + Data([UInt8(i)]))) }
        return out
    }

    private mutating func mixKey(_ input: Data) {
        let k = derive(input, 2)
        ck = k[0]
        key = k[1]
        n = 0
    }

    private mutating func mix(_ a: Curve25519.KeyAgreement.PrivateKey, _ b: Curve25519.KeyAgreement.PublicKey) throws {
        mixKey(try a.sharedSecretFromKeyAgreement(with: b).withUnsafeBytes { Data($0) })
    }

    private mutating func seal(_ d: Data) throws -> Data {
        guard let key else { throw StreamError.badPacket }
        let box = try ChaChaPoly.seal(d, using: SymmetricKey(data: key), nonce: Noise.nonce(n), authenticating: h)
        let out = box.ciphertext + box.tag
        n += 1
        mixHash(out)
        return out
    }

    private mutating func open(_ d: Data) throws -> Data {
        guard let key, d.count >= 16 else { throw StreamError.badPacket }
        let box = try ChaChaPoly.SealedBox(nonce: Noise.nonce(n), ciphertext: d.dropLast(16), tag: d.suffix(16))
        let out = try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: h)
        n += 1
        mixHash(d)
        return out
    }

    /// The first packet.
    mutating func question(index: UInt32, payload: Data) throws -> Data {
        var p = Data([psk == nil ? Noise.hello : Noise.pair]) + index.littleEndianBytes
        let e = ephemeral.publicKey.rawRepresentation
        mixHash(e)
        if psk != nil { mixKey(e) }
        p += e
        try mix(ephemeral, host)
        p += try seal(mine.publicKey.rawRepresentation)
        try mix(mine, host)
        if let psk {
            let k = derive(psk, 3)
            ck = k[0]
            mixHash(k[1])
            key = k[2]
            n = 0
        }
        p += try seal(payload)
        return p + Noise.stamp(host: host.rawRepresentation, packet: p)
    }

    /// The host's answer: the session's channel and what the host said.
    func finish(_ packet: Data, index: UInt32) throws -> (Channel, Data) {
        // A copy, so that a forged answer leaves the real one readable.
        var s = self
        let p = Data(packet)
        guard p.count >= 9 + 32 + 16, p[0] == Noise.welcome, p[5..<9].elementsEqual(index.littleEndianBytes) else { throw StreamError.badPacket }
        let e = Data(p[9..<41])
        s.mixHash(e)
        if psk != nil { s.mixKey(e) }
        let theirs = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: e)
        try s.mix(ephemeral, theirs)
        try s.mix(mine, theirs)
        let said = try s.open(Data(p[41...]))
        let keys = s.derive(Data(), 2)
        return (Channel(send: keys[0], receive: keys[1], remote: UInt32(littleEndian: Data(p[1..<5]))), said)
    }
}

/// A session's two keys, its packet numbers, and the last 2048 numbers seen, so that a recorded
/// packet cannot be played again. Used from one queue.
final class Channel {
    private let sendKey, receiveKey: SymmetricKey
    private let remote: UInt32
    private var counter: UInt64 = 0
    private var next: UInt64 = 0
    private var seen = [UInt64](repeating: 0, count: 32)

    init(send: Data, receive: Data, remote: UInt32) {
        sendKey = SymmetricKey(data: send)
        receiveKey = SymmetricKey(data: receive)
        self.remote = remote
    }

    func seal(_ message: Data) -> Data? {
        guard let nonce = try? Noise.nonce(counter), let box = try? ChaChaPoly.seal(message, using: sendKey, nonce: nonce) else { return nil }
        var p = Data(capacity: Noise.header + message.count + 16)
        p.append(Noise.data)
        p.append(remote.littleEndianBytes)
        p.append(counter.littleEndianBytes)
        p.append(box.ciphertext)
        p.append(box.tag)
        counter += 1
        return p
    }

    /// The message in a packet and its number; nil for a forged, damaged or repeated one.
    func open(_ packet: Data) -> (message: Data, number: UInt64)? {
        let p = packet.startIndex == 0 ? packet : Data(packet)
        guard p.count >= Noise.header + 16, p[0] == Noise.data else { return nil }
        let n = UInt64(littleEndian: p[5..<13])
        guard n < .max - 1, isNew(n), let nonce = try? Noise.nonce(n),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: p[Noise.header..<(p.count - 16)], tag: p.suffix(16)),
              let m = try? ChaChaPoly.open(box, using: receiveKey) else { return nil }
        accept(n)
        return (m, n)
    }

    private func isNew(_ n: UInt64) -> Bool {
        if n >= next { return true }
        if next - n > 2048 { return false }
        return seen[Int(n / 64 % 32)] & (1 << (n % 64)) == 0
    }

    private func accept(_ n: UInt64) {
        if n >= next {
            var i = max(next, n > 2047 ? n - 2047 : 0)
            while i <= n { seen[Int(i / 64 % 32)] &= ~(1 << (i % 64)); i += 1 }
            next = n + 1
        }
        seen[Int(n / 64 % 32)] |= 1 << (n % 64)
    }
}

public enum StreamError: Error { case badPacket, noAnswer }

extension FixedWidthInteger {
    var littleEndianBytes: Data { withUnsafeBytes(of: littleEndian) { Data($0) } }

    init(littleEndian d: Data) {
        var v: Self = 0
        for (i, b) in d.prefix(Self.bitWidth / 8).enumerated() { v |= Self(truncatingIfNeeded: b) << Self(i * 8) }
        self = v
    }
}
