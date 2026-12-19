// afterglow-trace/1, slice "vio": what a visual-inertial tracker is fed, as versioned JSON lines.
// Same family as the hands slice. No pixels: frames are feature tracks. A recorder on a phone
// and the simulator write the same lines, and replay cannot tell them apart.
//
//   {"type":"header","format":"afterglow-trace/1","slice":"vio","device":..,"synthetic":..,
//    "scenario":..,"seed":..,"camera":{..},"imuFromCamera":{"q":[x,y,z,w],"p":[..]},"truth":{..}?}
//   {"type":"imu","t":ns,"g":[x,y,z],"a":[x,y,z]}
//   {"type":"frame","t":ns,"exp":ns,"f":[id,u,v, id,u,v, ...]}
//   {"type":"gt","t":ns,"p":[x,y,z],"q":[x,y,z,w]}        ground truth, never shown to the tracker
//   {"type":"thermal","t":ns,"level":0..3}
//   {"type":"cost","t":ns,"ns":n}                          measured frame cost on the recording device
//
// The header's camera and imuFromCamera are what the platform REPORTED (a starting guess). It
// carries no frame rate, no IMU rate and no time offset: the tracker must find those itself.
// Numbers are written in their shortest exact form, so a trace reads back bit for bit.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public struct GroundTruthPose: Equatable, Sendable {
    public var t: Int64
    public var p: V3
    public var q: Quat      // world-from-IMU
    public init(t: Int64, p: V3, q: Quat) { self.t = t; self.p = p; self.q = q }
}

public struct VioTrace: Equatable, Sendable {
    public static let format = "afterglow-trace/1"
    public static let slice = "vio"

    /// What was really true of the device (simulator only; a phone recording has none).
    public struct Truth: Equatable, Sendable {
        public var tdS: Double
        public var camera: CameraIntrinsics
        public var imuFromCamera: RigidTransform
        public var imuRateHz, frameRateHz, rollingShutterS: Double
    }
    public struct Header: Equatable, Sendable {
        public var device: String
        public var synthetic: Bool
        public var scenario: String
        public var seed: UInt64
        public var camera: CameraIntrinsics
        public var imuFromCamera: RigidTransform
        public var truth: Truth?
    }
    public enum Event: Equatable, Sendable {
        case imu(ImuSample)
        case frame(FeatureFrame)
        case groundTruth(GroundTruthPose)
        case thermal(t: Int64, level: Int)
        case cost(t: Int64, ns: Int64)
    }
    public var header: Header
    public var events: [Event]
    public init(header: Header, events: [Event]) { self.header = header; self.events = events }

    public var groundTruth: [GroundTruthPose] {
        events.compactMap { if case .groundTruth(let g) = $0 { return g } else { return nil } }
    }
}

public struct TraceError: Error, CustomStringConvertible, Equatable {
    public var line: Int
    public var message: String
    public var description: String { "trace line \(line): \(message)" }
}

// MARK: - Writing

func num(_ x: Double) -> String {
    precondition(x.isFinite, "a trace holds finite numbers only")
    if x == 0 { return x.sign == .minus ? "-0.0" : "0" }
    return x == x.rounded() && abs(x) < 1e15 ? String(Int64(x)) : "\(x)"
}
func arr(_ v: V3) -> String { "[\(num(v.x)),\(num(v.y)),\(num(v.z))]" }
func arr(_ q: Quat) -> String { "[\(num(q.x)),\(num(q.y)),\(num(q.z)),\(num(q.w))]" }
func arr(_ a: [Double]) -> String { "[" + a.map(num).joined(separator: ",") + "]" }
func jsonString(_ s: String) -> String {
    var o = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": o += "\\\""
        case "\\": o += "\\\\"
        case "\n": o += "\\n"
        default: if u.value < 0x20 { o += String(format: "\\u%04x", u.value) } else { o.unicodeScalars.append(u) }
        }
    }
    return o + "\""
}
func json(_ c: CameraIntrinsics) -> String {
    "{\"model\":\(jsonString(c.model.rawValue)),\"w\":\(c.width),\"h\":\(c.height),\"fx\":\(num(c.fx)),\"fy\":\(num(c.fy)),\"cx\":\(num(c.cx)),\"cy\":\(num(c.cy)),\"dist\":\(arr(c.dist))}"
}
func json(_ t: RigidTransform) -> String { "{\"q\":\(arr(t.q)),\"p\":\(arr(t.p))}" }

extension VioTrace {
    public func encoded() -> String {
        var out = ""
        out.reserveCapacity(events.count * 96)
        var h = "{\"type\":\"header\",\"format\":\(jsonString(Self.format)),\"slice\":\(jsonString(Self.slice)),\"device\":\(jsonString(header.device)),\"synthetic\":\(header.synthetic),\"scenario\":\(jsonString(header.scenario)),\"seed\":\(header.seed),\"camera\":\(json(header.camera)),\"imuFromCamera\":\(json(header.imuFromCamera))"
        if let t = header.truth {
            h += ",\"truth\":{\"td\":\(num(t.tdS)),\"camera\":\(json(t.camera)),\"imuFromCamera\":\(json(t.imuFromCamera)),\"imuHz\":\(num(t.imuRateHz)),\"frameHz\":\(num(t.frameRateHz)),\"rollingShutter\":\(num(t.rollingShutterS))}"
        }
        out += h + "}\n"
        for e in events {
            switch e {
            case .imu(let s):
                out += "{\"type\":\"imu\",\"t\":\(s.t),\"g\":\(arr(s.gyro)),\"a\":\(arr(s.accel))}\n"
            case .frame(let f):
                out += "{\"type\":\"frame\",\"t\":\(f.t),\"exp\":\(f.exposure),\"f\":["
                var first = true
                for x in f.features {
                    if !first { out += "," }
                    first = false
                    out += "\(x.id),\(num(x.u)),\(num(x.v))"
                }
                out += "]}\n"
            case .groundTruth(let g):
                out += "{\"type\":\"gt\",\"t\":\(g.t),\"p\":\(arr(g.p)),\"q\":\(arr(g.q))}\n"
            case .thermal(let t, let level):
                out += "{\"type\":\"thermal\",\"t\":\(t),\"level\":\(level)}\n"
            case .cost(let t, let ns):
                out += "{\"type\":\"cost\",\"t\":\(t),\"ns\":\(ns)}\n"
            }
        }
        return out
    }
}

// MARK: - Reading

/// A small strict JSON reader: enough for the trace and the baseline, with exact integers and
/// correctly rounded doubles, and no dependence on dictionary order.
public indirect enum JSON: Equatable, Sendable {
    case null, bool(Bool), int(Int64), number(Double), string(String), array([JSON]), object([String: JSON])

    public subscript(key: String) -> JSON? { if case .object(let o) = self { return o[key] } else { return nil } }
    public var double: Double? {
        switch self { case .number(let d): return d; case .int(let i): return Double(i); default: return nil }
    }
    public var int: Int64? { if case .int(let i) = self { return i } else { return nil } }
    public var string: String? { if case .string(let s) = self { return s } else { return nil } }
    public var bool: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var array: [JSON]? { if case .array(let a) = self { return a } else { return nil } }
    public var doubles: [Double]? {
        guard let a = array else { return nil }
        var out: [Double] = []
        out.reserveCapacity(a.count)
        for x in a { guard let d = x.double else { return nil }; out.append(d) }
        return out
    }

    public static func parse(_ text: Substring) -> JSON? {
        var p = Parser(bytes: Array(text.utf8))
        guard let v = p.value() else { return nil }
        p.skip()
        return p.i == p.bytes.count ? v : nil
    }

    struct Parser {
        var bytes: [UInt8]
        var i = 0
        mutating func skip() { while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0D || bytes[i] == 0x0A { i += 1 } }
        mutating func eat(_ c: UInt8) -> Bool { skip(); if i < bytes.count, bytes[i] == c { i += 1; return true }; return false }
        mutating func literal(_ s: String) -> Bool {
            let u = Array(s.utf8)
            if i + u.count <= bytes.count, Array(bytes[i..<i + u.count]) == u { i += u.count; return true }
            return false
        }
        mutating func value() -> JSON? {
            skip()
            guard i < bytes.count else { return nil }
            switch bytes[i] {
            case UInt8(ascii: "{"):
                i += 1
                var o: [String: JSON] = [:]
                if eat(UInt8(ascii: "}")) { return .object(o) }
                repeat {
                    skip()
                    guard let k = string(), eat(UInt8(ascii: ":")), let v = value() else { return nil }
                    if o.updateValue(v, forKey: k) != nil { return nil }
                } while eat(UInt8(ascii: ","))
                return eat(UInt8(ascii: "}")) ? .object(o) : nil
            case UInt8(ascii: "["):
                i += 1
                var a: [JSON] = []
                if eat(UInt8(ascii: "]")) { return .array(a) }
                repeat { guard let v = value() else { return nil }; a.append(v) } while eat(UInt8(ascii: ","))
                return eat(UInt8(ascii: "]")) ? .array(a) : nil
            case UInt8(ascii: "\""): return string().map { .string($0) }
            case UInt8(ascii: "t"): return literal("true") ? .bool(true) : nil
            case UInt8(ascii: "f"): return literal("false") ? .bool(false) : nil
            case UInt8(ascii: "n"): return literal("null") ? .null : nil
            default: return number()
            }
        }
        mutating func string() -> String? {
            guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { return nil }
            i += 1
            var out: [UInt8] = []
            while i < bytes.count {
                let c = bytes[i]; i += 1
                if c == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
                if c == UInt8(ascii: "\\") {
                    guard i < bytes.count else { return nil }
                    let e = bytes[i]; i += 1
                    switch e {
                    case UInt8(ascii: "n"): out.append(0x0A)
                    case UInt8(ascii: "t"): out.append(0x09)
                    case UInt8(ascii: "r"): out.append(0x0D)
                    case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
                    case UInt8(ascii: "u"):
                        guard i + 4 <= bytes.count, let v = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16), let s = Unicode.Scalar(v) else { return nil }
                        i += 4
                        out.append(contentsOf: Array(String(Character(s)).utf8))
                    default: return nil
                    }
                } else if c < 0x20 { return nil } else { out.append(c) }
            }
            return nil
        }
        mutating func number() -> JSON? {
            let start = i
            var isInt = true
            while i < bytes.count {
                let c = bytes[i]
                if c == UInt8(ascii: "-") || c == UInt8(ascii: "+") || (c >= 0x30 && c <= 0x39) { i += 1 }
                else if c == UInt8(ascii: ".") || c == UInt8(ascii: "e") || c == UInt8(ascii: "E") { isInt = false; i += 1 }
                else { break }
            }
            guard i > start else { return nil }
            let s = String(decoding: bytes[start..<i], as: UTF8.self)
            if isInt, let v = Int64(s) { return .int(v) }
            guard let d = Double(s), d.isFinite else { return nil }
            return .number(d)
        }
    }
}

extension VioTrace {
    static func camera(_ j: JSON?) -> CameraIntrinsics? {
        guard let j, let m = j["model"]?.string.flatMap(CameraModel.init(rawValue:)), let w = j["w"]?.int, let h = j["h"]?.int,
              let fx = j["fx"]?.double, let fy = j["fy"]?.double, let cx = j["cx"]?.double, let cy = j["cy"]?.double,
              let dist = j["dist"]?.doubles, dist.count <= 8, w > 0, h > 0, fx > 0, fy > 0 else { return nil }
        return CameraIntrinsics(model: m, width: Int(w), height: Int(h), fx: fx, fy: fy, cx: cx, cy: cy, dist: dist)
    }
    static func v3(_ j: JSON?) -> V3? { guard let d = j?.doubles, d.count == 3 else { return nil }; return V3(d[0], d[1], d[2]) }
    static func quat(_ j: JSON?) -> Quat? {
        guard let d = j?.doubles, d.count == 4 else { return nil }
        let n = d[0] * d[0] + d[1] * d[1] + d[2] * d[2] + d[3] * d[3]
        return abs(n - 1) < 1e-6 ? Quat(x: d[0], y: d[1], z: d[2], w: d[3]) : nil
    }
    static func transform(_ j: JSON?) -> RigidTransform? {
        guard let q = quat(j?["q"]), let p = v3(j?["p"]) else { return nil }
        return RigidTransform(q: q, p: p)
    }

    /// Strict: an unknown format, slice or line type, a malformed line, or time running
    /// backwards within a stream is an error naming the line.
    public static func decode(_ text: String) throws -> VioTrace {
        var header: Header?
        var events: [Event] = []
        var lastImu = Int64.min, lastFrame = Int64.min
        var n = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            n += 1
            if line.isEmpty { continue }
            guard let j = JSON.parse(line), let type = j["type"]?.string else { throw TraceError(line: n, message: "not a JSON object with a type") }
            if n == 1 {
                guard type == "header", j["format"]?.string == format else { throw TraceError(line: n, message: "not an \(format) header") }
                guard j["slice"]?.string == slice else { throw TraceError(line: n, message: "not the \(slice) slice") }
                guard let cam = camera(j["camera"]), let ext = transform(j["imuFromCamera"]) else { throw TraceError(line: n, message: "bad camera or imuFromCamera") }
                var truth: Truth?
                if let t = j["truth"] {
                    guard let td = t["td"]?.double, let c = camera(t["camera"]), let e = transform(t["imuFromCamera"]),
                          let ih = t["imuHz"]?.double, let fh = t["frameHz"]?.double, let rs = t["rollingShutter"]?.double else { throw TraceError(line: n, message: "bad truth") }
                    truth = Truth(tdS: td, camera: c, imuFromCamera: e, imuRateHz: ih, frameRateHz: fh, rollingShutterS: rs)
                }
                header = Header(device: j["device"]?.string ?? "", synthetic: j["synthetic"]?.bool ?? false, scenario: j["scenario"]?.string ?? "",
                                seed: UInt64(j["seed"]?.int ?? 0), camera: cam, imuFromCamera: ext, truth: truth)
                continue
            }
            guard header != nil else { throw TraceError(line: n, message: "no header") }
            guard let t = j["t"]?.int else { throw TraceError(line: n, message: "no integer t") }
            switch type {
            case "imu":
                guard let g = v3(j["g"]), let a = v3(j["a"]) else { throw TraceError(line: n, message: "bad imu") }
                guard t > lastImu else { throw TraceError(line: n, message: "imu time does not advance") }
                lastImu = t
                events.append(.imu(ImuSample(t: t, gyro: g, accel: a)))
            case "frame":
                guard let e = j["exp"]?.int, e >= 0, let f = j["f"]?.array, f.count % 3 == 0 else { throw TraceError(line: n, message: "bad frame") }
                guard t > lastFrame else { throw TraceError(line: n, message: "frame time does not advance") }
                lastFrame = t
                var feats: [Feature] = []
                feats.reserveCapacity(f.count / 3)
                for k in stride(from: 0, to: f.count, by: 3) {
                    guard let id = f[k].int, let u = f[k + 1].double, let v = f[k + 2].double else { throw TraceError(line: n, message: "bad feature") }
                    feats.append(Feature(id: id, u: u, v: v))
                }
                events.append(.frame(FeatureFrame(t: t, exposure: e, features: feats)))
            case "gt":
                guard let p = v3(j["p"]), let q = quat(j["q"]) else { throw TraceError(line: n, message: "bad gt") }
                events.append(.groundTruth(GroundTruthPose(t: t, p: p, q: q)))
            case "thermal":
                guard let l = j["level"]?.int, (0...3).contains(l) else { throw TraceError(line: n, message: "bad thermal") }
                events.append(.thermal(t: t, level: Int(l)))
            case "cost":
                guard let c = j["ns"]?.int, c >= 0 else { throw TraceError(line: n, message: "bad cost") }
                events.append(.cost(t: t, ns: c))
            default:
                throw TraceError(line: n, message: "unknown type \(type)")
            }
        }
        guard let header else { throw TraceError(line: 1, message: "empty trace") }
        return VioTrace(header: header, events: events)
    }
}
