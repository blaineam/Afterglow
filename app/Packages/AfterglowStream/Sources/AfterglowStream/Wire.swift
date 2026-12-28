import Foundation

/// The messages inside a session, as `streamer/src/wire.rs` has them.
enum Wire {
    static let video: UInt8 = 0x01, audio: UInt8 = 0x02, status: UInt8 = 0x03, pong: UInt8 = 0x04, rumble: UInt8 = 0x05
    static let path: UInt8 = 0x06, bye: UInt8 = 0x07, eventsSeen: UInt8 = 0x08
    static let ping: UInt8 = 0x41, feedback: UInt8 = 0x42, pad: UInt8 = 0x43, events: UInt8 = 0x44, pathAnswer: UInt8 = 0x45, missing: UInt8 = 0x46
    static let shardHeader = 29
    static let shard = 1200 - Noise.header - 16 - shardHeader
}

/// Reads a message front to back; nil at its end.
struct Reader {
    private var rest: Data
    init(_ d: Data) { rest = d }
    var remaining: Data { rest }

    mutating func number<T: FixedWidthInteger>(_: T.Type = T.self) -> T? {
        let n = T.bitWidth / 8
        guard rest.count >= n else { return nil }
        defer { rest = rest.dropFirst(n) }
        return T(littleEndian: rest.prefix(n))
    }

    mutating func bytes(_ n: Int) -> Data? {
        guard rest.count >= n else { return nil }
        defer { rest = rest.dropFirst(n) }
        return rest.prefix(n)
    }
}

/// One piece of one encoded frame.
struct Shard: Equatable {
    var frame: UInt32, key: Bool, hevc: Bool, block: UInt8, blocks: UInt8, index: UInt8, data: UInt8, parity: UInt8
    var length: UInt32, captured: UInt64, sent: UInt32

    static func unpack(_ d: Data) -> (Shard, Data)? {
        var r = Reader(d)
        guard r.number(UInt8.self) == Wire.video, let frame = r.number(UInt32.self), let flags = r.number(UInt8.self), let block = r.number(UInt8.self),
              let blocks = r.number(UInt8.self), let index = r.number(UInt8.self), let data = r.number(UInt8.self), let parity = r.number(UInt8.self),
              r.number(UInt16.self) != nil, let length = r.number(UInt32.self), let captured = r.number(UInt64.self), let sent = r.number(UInt32.self) else { return nil }
        let total = Int(data) + Int(parity)
        guard block < blocks, data > 0, index < total, total <= 255, length > 0, !r.remaining.isEmpty, r.remaining.count <= Wire.shard else { return nil }
        return (Shard(frame: frame, key: flags & 1 != 0, hevc: flags & 2 != 0, block: block, blocks: blocks, index: index, data: data, parity: parity,
                      length: length, captured: captured, sent: sent), Data(r.remaining))
    }
}

/// A controller's whole state, in XInput's terms.
public struct PadState: Equatable, Sendable {
    public struct Buttons: OptionSet, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) { self.rawValue = rawValue }
        public static let up = Buttons(rawValue: 0x0001), down = Buttons(rawValue: 0x0002), left = Buttons(rawValue: 0x0004), right = Buttons(rawValue: 0x0008)
        public static let start = Buttons(rawValue: 0x0010), back = Buttons(rawValue: 0x0020), l3 = Buttons(rawValue: 0x0040), r3 = Buttons(rawValue: 0x0080)
        public static let lb = Buttons(rawValue: 0x0100), rb = Buttons(rawValue: 0x0200), guide = Buttons(rawValue: 0x0400)
        public static let a = Buttons(rawValue: 0x1000), b = Buttons(rawValue: 0x2000), x = Buttons(rawValue: 0x4000), y = Buttons(rawValue: 0x8000)
    }
    public var connected = true
    public var buttons: Buttons = []
    public var leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0
    public var leftX: Int16 = 0, leftY: Int16 = 0, rightX: Int16 = 0, rightY: Int16 = 0
    public init() {}

    /// A stick's -1...1 as the wire has it.
    public static func stick(_ v: Float) -> Int16 { Int16(max(-1, min(1, v.isFinite ? v : 0)) * 32767) }
    public static func trigger(_ v: Float) -> UInt8 { UInt8(max(0, min(1, v.isFinite ? v : 0)) * 255) }

    var atRest: Bool {
        var still = PadState()
        still.connected = connected
        return self == still
    }

    func pack(index: UInt8, sequence: UInt32) -> Data {
        var d = Data([Wire.pad, index])
        d.append(sequence.littleEndianBytes)
        d.append(connected ? 1 : 0)
        d.append(buttons.rawValue.littleEndianBytes)
        d.append(contentsOf: [leftTrigger, rightTrigger])
        for s in [leftX, leftY, rightX, rightY] { d.append(s.littleEndianBytes) }
        return d
    }
}

/// Keyboard and mouse. Sent again until the computer has seen each, once and in order.
public enum InputEvent: Equatable, Sendable {
    /// A USB HID keyboard usage, which is what `UIKeyboardHIDUsage` holds.
    case key(UInt16, down: Bool)
    /// A place on the screen, 0...1 across and down.
    case move(Float, Float)
    case nudge(Int16, Int16)
    /// 0 left, 1 right, 2 middle.
    case button(UInt8, down: Bool)
    case wheel(Int16, Int16)
    case character(Unicode.Scalar)

    static func pack(_ events: some Collection<InputEvent>, first: UInt32) -> Data {
        let events = events.prefix(100)
        var d = Data([Wire.events])
        d.append(first.littleEndianBytes)
        d.append(UInt8(events.count))
        for e in events {
            let (kind, x, y): (UInt8, UInt16, UInt16) = switch e {
            case .key(let usage, let down): (1, usage, down ? 1 : 0)
            case .move(let x, let y): (2, UInt16(max(0, min(1, x)) * 65535), UInt16(max(0, min(1, y)) * 65535))
            case .nudge(let x, let y): (3, UInt16(bitPattern: x), UInt16(bitPattern: y))
            case .button(let b, let down): (4, UInt16(b), down ? 1 : 0)
            case .wheel(let x, let y): (5, UInt16(bitPattern: x), UInt16(bitPattern: y))
            case .character(let c): (6, UInt16(truncatingIfNeeded: c.value), UInt16(c.value >> 16))
            }
            d.append(kind)
            d.append(x.littleEndianBytes)
            d.append(y.littleEndianBytes)
        }
        return d
    }
}

/// A computer this phone may connect to.
public struct Computer: Codable, Equatable, Sendable, Identifiable {
    public var key: Data
    public var name: String
    public var addresses: [String]
    public var id: Data { key }
    public init(key: Data, name: String, addresses: [String]) { (self.key, self.name, self.addresses) = (key, name, addresses) }
}

/// What the code on a computer's screen says: who it is, where it is, and a secret that lets one
/// phone in, once.
public struct Invitation: Equatable, Sendable {
    public var host: Data
    public var secret: Data
    public var addresses: [String]

    public init?(_ link: String) {
        let start = "afterglow-pc:1/"
        guard link.count < 600, link.hasPrefix(start) else { return nil }
        let p = link.dropFirst(start.count).split(separator: "/", omittingEmptySubsequences: false)
        guard p.count == 3, let host = Data(hex: p[0]), host.count == 32, let secret = Data(hex: p[1]), secret.count == 16 else { return nil }
        let places = p[2].split(separator: ",").prefix(8).map(String.init).filter { Address($0) != nil }
        guard !places.isEmpty else { return nil }
        (self.host, self.secret, addresses) = (host, secret, places)
    }
}

/// "192.168.1.5:47811" or "[fd7a::1]:47811". Numbers only: a code can't send the phone to a name.
struct Address {
    let host: String, port: UInt16
    init?(_ s: String) {
        guard let colon = s.lastIndex(of: ":"), let port = UInt16(s[s.index(after: colon)...]), port > 0 else { return nil }
        var h = String(s[..<colon])
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) } else if h.contains(":") { return nil }
        guard !h.isEmpty, h.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == ":" }) else { return nil }
        (host, self.port) = (h, port)
    }
}

extension Data {
    init?(hex s: some StringProtocol) {
        let c = Array(s.utf8)
        guard c.count % 2 == 0 else { return nil }
        func digit(_ b: UInt8) -> UInt8? {
            switch b { case 48...57: b - 48; case 97...102: b - 87; case 65...70: b - 55; default: nil }
        }
        self.init(capacity: c.count / 2)
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let a = digit(c[i]), let b = digit(c[i + 1]) else { return nil }
            append(a << 4 | b)
        }
    }
}
