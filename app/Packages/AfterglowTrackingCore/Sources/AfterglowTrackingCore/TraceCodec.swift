import Foundation
import simd

// Line schemas of the hands slice of afterglow-trace/1 (key order is fixed, so output is byte-stable):
//
//  header  {"type":"header","format":"afterglow-trace/1","slice":"hands","device":"iPhone17,1",
//           "camera":{"model":"pinhole","source":"wide","w":1920,"h":1440,"fx":1384,"fy":1384,"cx":960,"cy":720},
//           "hz":20,"app":{"commit":"abc1234","build":"689"},
//           "solver":{"pinchStartResults":3,"minHandConfidence":0.3},"seed":7,"synthetic":true,"scenario":"static_hold"}
//          seed and scenario only when set. solver.fresh:false only on a part that continues a solver an earlier part ended with (the first
//          part of a recording starts from a reset solver; a replay of a later part needs the parts before it). minHandConfidence is the live
//          result filter's value, informational (a replay starts after the filter).
//  frame   {"type":"frame","t":5000.016667,"dl":80000,"pose":[12 numbers: the camera-to-world matrix's three columns' x,y,z then its translation, 4 decimals; or all 16, column-major],
//           "track":"normal","thermal":"nominal",                     (each only when it changed since the previous frame; start "normal"/"nominal")
//           "depth":{"s":"simulated","h":[[palm,thumbTip,indexTip,joint3,joint7] or null, ...]},     (no "depth": no depth map; "s" only when changed)
//           "hands":[{"c":"R","hc":91,"lm":[x0,y0,...x20,y20],"lc":[21 integers]}, ...],
//           "fused":[{"slot":0,"p":true,"h":0.91,"cf":90,"d":0.4512,"pp":[x,y,z],"j":[63 numbers]}, ...],  (optional)
//           "gt":[{"id":0,"r":true,"v":true,"p":false,"d":0.45,"j":[63 numbers]}, ...]}                    (sim only)
//          t: capture time in seconds (6 decimals). dl: arrival minus capture, integer microseconds.
//          sh: the time the hands were last drawn for, minus arrival, integer microseconds; left out when they are the same.
//          lm: image pixels in whole tenths (11141 = 1114.1 px): the wrist's x,y, then each other landmark's x,y offset from the joint before it on its finger (the wrist for 1, 5, 9, 13, 17)
//          ("lma": all absolute, null where non-finite, for a hand with a bad landmark). hc and lc: confidence in whole hundredths (87 = 0.87).
//          c: "L", "R" or "U" (unknown). Depth values: metres, 3 decimals, null where unread; trailing nulls dropped (a short array is padded with nulls).
//          fused/gt joints: world metres, 4 decimals. Non-finite numbers are written as null.
//  label   {"type":"label","t":5003.2,"ev":"pinchStart","hand":"right"}      ev: pinchStart | pinchEnd; hand: left | right | unknown
//  drops   {"type":"drops","t":5004.1,"n":3}      device recorder only: n results were not recorded just before capture time t (its queue was full); a reader keeps it
//          in file position (a gap the solver saw and the file did not) and sums them
//
// Time: a frame's t is the image's capture time. A label's t is the moment of the owner's press on the same clock, written when the press
// arrived, so it can sit after frames captured before it (a result reaches the app 50-100 ms after its image). It is not corrected for the
// owner's reaction time, which is unmeasured. Read file order as arrival order and use the times.
//
// A reader ignores line types and keys it does not know. Writers add keys only with a minor version.

public enum TraceError: Error, Equatable, CustomStringConvertible {
    case empty
    case notATrace
    case unsupportedVersion(String)
    case malformedHeader(String)

    public var description: String {
        switch self {
        case .empty: return "the trace file is empty"
        case .notATrace: return "not an afterglow trace: the first line is not a trace header"
        case .unsupportedVersion(let f): return "unsupported trace format \"\(f)\": this build reads afterglow-trace/\(TraceHeader.majorVersion).x"
        case .malformedHeader(let why): return "malformed trace header: \(why)"
        }
    }
}

public enum TraceEncoder {
    public static func line(_ header: TraceHeader) -> String {
        var s = "{\"type\":\"header\",\"format\":\(quote(header.format)),\"slice\":\"hands\",\"device\":\(quote(header.device)),"
        s += "\"camera\":{\"model\":\(quote(header.cameraModel)),\"source\":\(quote(header.cameraSource)),\"w\":\(header.width),\"h\":\(header.height),"
        s += "\"fx\":\(TraceFixed.text(header.focalLength.x, 2)),\"fy\":\(TraceFixed.text(header.focalLength.y, 2)),"
        s += "\"cx\":\(TraceFixed.text(header.principalPoint.x, 2)),\"cy\":\(TraceFixed.text(header.principalPoint.y, 2))},"
        s += "\"hz\":\(TraceFixed.text(Int64((header.detectorHz * 100).rounded()), 2)),"
        s += "\"app\":{\"commit\":\(quote(header.appCommit)),\"build\":\(quote(header.appBuild))},"
        s += "\"solver\":{\"pinchStartResults\":\(header.pinchStartResults),\"minHandConfidence\":\(TraceFixed.text(header.minHandConfidence, 3))\(header.solverFresh ? "" : ",\"fresh\":false")}"
        if let seed = header.seed { s += ",\"seed\":\(seed)" }
        s += ",\"synthetic\":\(header.synthetic)"
        if let scenario = header.scenario { s += ",\"scenario\":\(quote(scenario))" }
        return s + "}"
    }

    /// What a frame line leaves out when it is unchanged from the line before it.
    public struct CarryState: Sendable {
        public var tracking = "normal"
        public var thermal = "nominal"
        public var depthSummary: String?
        public init() {}
    }

    /// A frame line written on its own: every field present.
    public static func line(_ frame: TraceFrame) -> String {
        var carry = CarryState(); carry.tracking = ""; carry.thermal = ""
        return line(frame, carry: &carry)
    }

    /// A frame line as a stream writes it: tracking state, thermal state and the depth summary only when they changed.
    public static func line(_ frame: TraceFrame, carry: inout CarryState) -> String {
        var s = "{\"type\":\"frame\",\"t\":\(TraceFixed.text(frame.captureMicros, 6)),\"dl\":\(frame.arrivalMicros - frame.captureMicros),"
        if let shown = frame.shownMicros { s += "\"sh\":\(shown - frame.arrivalMicros)," }
        s += "\"pose\":"
        // An affine pose (bottom row 0 0 0 1, as ARKit's always is) is written as its 12 other numbers.
        let p = frame.cameraToWorld
        numbers(&s, p.count == 16 && p[3] == 0 && p[7] == 0 && p[11] == 0 && p[15] == 1 ? [p[0], p[1], p[2], p[4], p[5], p[6], p[8], p[9], p[10], p[12], p[13], p[14]] : p, 4)
        if frame.trackingState != carry.tracking { s += ",\"track\":\(quote(frame.trackingState))"; carry.tracking = frame.trackingState }
        if frame.thermalState != carry.thermal { s += ",\"thermal\":\(quote(frame.thermalState))"; carry.thermal = frame.thermalState }
        if let summary = frame.depthSummary {
            s += ",\"depth\":{"
            if summary != carry.depthSummary { s += "\"s\":\(quote(summary)),"; carry.depthSummary = summary }
            s += "\"h\":["
            for (i, d) in frame.handDepth.enumerated() {
                if i > 0 { s += "," }
                if let d { var v = d.values; while v.last.map({ $0 == nil }) == true { v.removeLast() }; numbers(&s, v, 3) } else { s += "null" }
            }
            s += "]}"
        }
        s += ",\"hands\":["
        for (i, h) in frame.hands.enumerated() {
            if i > 0 { s += "," }
            let c = h.chirality == .left ? "L" : h.chirality == .right ? "R" : "U"
            s += "{\"c\":\"\(c)\",\"hc\":\(percent(h.confidence)),"
            // Landmark 0 (the wrist) in whole tenths of a pixel, the others as offsets from their parent joint. A hand
            // with a non-finite landmark is written absolute, null where missing, under "lma".
            let tenths = h.landmarks.map { (TraceFixed.scaled($0.x, 1), TraceFixed.scaled($0.y, 1)) }
            let finite = !tenths.isEmpty && tenths.allSatisfy { $0.0 != nil && $0.1 != nil }
            s += finite ? "\"lm\":[" : "\"lma\":["
            for (k, p) in tenths.enumerated() {
                if k > 0 { s += "," }
                if finite {
                    let q = k == 0 ? (0, 0) : (tenths[parent(of: k)].0!, tenths[parent(of: k)].1!)
                    s += "\(p.0! - Int64(q.0)),\(p.1! - Int64(q.1))"
                } else {
                    s += "\(p.0.map(String.init) ?? "null"),\(p.1.map(String.init) ?? "null")"
                }
            }
            s += "]"
            s += ",\"lc\":["
            for (k, v) in h.confidences.enumerated() { if k > 0 { s += "," }; s += percent(v) }
            s += "]}"
        }
        s += "]"
        if let fused = frame.fused {
            s += ",\"fused\":["
            for (i, f) in fused.enumerated() {
                if i > 0 { s += "," }
                s += "{\"slot\":\(f.slot),\"p\":\(f.pinched),\"h\":\(TraceFixed.text(f.handedness, 3)),\"cf\":\(percent(f.confidence)),\"d\":\(TraceFixed.text(f.distance, 4)),\"pp\":"
                numbers(&s, [f.pinchPoint.x, f.pinchPoint.y, f.pinchPoint.z], 4)
                s += ",\"j\":"
                numbers(&s, f.joints.flatMap { [$0.x, $0.y, $0.z] }, 4)
                s += "}"
            }
            s += "]"
        }
        if let truth = frame.truth {
            s += ",\"gt\":["
            for (i, g) in truth.enumerated() {
                if i > 0 { s += "," }
                s += "{\"id\":\(g.id),\"r\":\(g.isRight),\"v\":\(g.inView),\"p\":\(g.pinched),\"d\":\(TraceFixed.text(g.depth, 4)),\"j\":"
                numbers(&s, g.joints.flatMap { [$0.x, $0.y, $0.z] }, 4)
                s += "}"
            }
            s += "]"
        }
        return s + "}"
    }

    public static func line(_ label: TraceLabel) -> String {
        "{\"type\":\"label\",\"t\":\(TraceFixed.text(label.micros, 6)),\"ev\":\"\(label.event.rawValue)\",\"hand\":\"\(label.side.rawValue)\"}"
    }

    /// The recorder's note that `count` results were dropped (its queue was full) just before capture time `micros`.
    public static func line(dropped count: Int, micros: Int64) -> String {
        "{\"type\":\"drops\",\"t\":\(TraceFixed.text(micros, 6)),\"n\":\(count)}"
    }

    public static func line(_ entry: TraceEntry, carry: inout CarryState) -> String {
        switch entry {
        case .frame(let f): return line(f, carry: &carry)
        case .label(let l): return line(l)
        case .drops(let n, let t): return line(dropped: n, micros: t)
        case .damaged: return ""
        }
    }

    /// The whole file: every line newline-terminated.
    public static func encode(_ trace: HandTrace) -> Data {
        var s = line(trace.header) + "\n"
        var carry = CarryState()
        for e in trace.entries { s += line(e, carry: &carry); s += "\n" }
        return Data(s.utf8)
    }

    static func numbers(_ s: inout String, _ values: [Float?], _ decimals: Int) {
        s += "["
        for (i, v) in values.enumerated() {
            if i > 0 { s += "," }
            if let v { s += TraceFixed.text(v, decimals) } else { s += "null" }
        }
        s += "]"
    }
    static func numbers(_ s: inout String, _ values: [Float], _ decimals: Int) {
        s += "["
        for (i, v) in values.enumerated() {
            if i > 0 { s += "," }
            s += TraceFixed.text(v, decimals)
        }
        s += "]"
    }
    static func percent(_ v: Float) -> String { TraceFixed.scaled(v, 2).map(String.init) ?? "null" }

    /// The landmark each one is written relative to: the wrist for the wrist's four neighbours (1, 5, 9, 13, 17), else the joint before it on its finger.
    static func parent(of k: Int) -> Int { k == 1 || k % 4 == 1 ? 0 : k - 1 }

    static func quote(_ text: String) -> String {
        var out = "\""
        for u in text.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}

public struct TraceReadResult: Sendable {
    public var trace: HandTrace
    /// Lines whose type this reader does not know (kept out of `trace`).
    public var unknownLines = 0
    /// Lines of a known type that could not be read (damaged or the wrong shape); their positions are in `trace.damagedLines`.
    public var malformedLines = 0
    /// The file ended in the middle of a line (a crash or a full disk): that last line is dropped.
    public var truncatedTail = false
}

public enum TraceReader {
    public static func read(url: URL) throws -> TraceReadResult { try read(data: Data(contentsOf: url)) }

    /// Reads a whole trace. Throws `TraceError` for a file that is not a trace this build reads;
    /// everything after the header is best effort and never traps.
    public static func read(data: Data) throws -> TraceReadResult {
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
        let endsClean = data.last == 0x0A
        if endsClean { lines.removeLast() }   // the empty piece after the final newline
        // Blank lines carry nothing.
        let indexed = lines.enumerated().filter { !$0.element.allSatisfy { $0 == 0x20 || $0 == 0x0D || $0 == 0x09 } }
        guard let first = indexed.first else { throw TraceError.empty }
        guard let object = parse(first.element), (object["type"] as? String) == "header", let format = object["format"] as? String,
              format.hasPrefix("afterglow-trace/") else {
            if first.offset == lines.count - 1 && !endsClean { throw TraceError.malformedHeader("the header line is cut short") }
            throw TraceError.notATrace
        }
        let version = format.dropFirst("afterglow-trace/".count)
        guard let major = Int(version.split(separator: ".").first ?? ""), major == TraceHeader.majorVersion else {
            throw TraceError.unsupportedVersion(format)
        }
        let header = try decodeHeader(object, format: format)
        var result = TraceReadResult(trace: HandTrace(header: header))
        var carry = TraceEncoder.CarryState()
        for (offset, line) in indexed.dropFirst() {
            let isLastUnterminated = offset == lines.count - 1 && !endsClean
            func damaged() { result.malformedLines += 1; result.trace.entries.append(.damaged(line: offset + 1)) }
            guard let o = parse(line), let type = o["type"] as? String else {
                if isLastUnterminated { result.truncatedTail = true } else { damaged() }
                continue
            }
            switch type {
            case "frame":
                if let f = decodeFrame(o, carry: &carry) { result.trace.entries.append(.frame(f)) } else { damaged() }
            case "label":
                if let l = decodeLabel(o) { result.trace.entries.append(.label(l)) } else { damaged() }
            case "drops":
                if let n = num(o["n"]), n >= 0, n < 1e9, let t = num(o["t"]), t.isFinite, abs(t) < 1e9 {
                    result.trace.droppedFrames += Int(n)
                    result.trace.entries.append(.drops(count: Int(n), micros: TraceFixed.micros(t)))
                } else { damaged() }
            default:
                result.unknownLines += 1
            }
        }
        return result
    }

    static func parse(_ line: Data) -> [String: Any]? {
        guard !line.isEmpty, line.first == 0x7B else { return nil }   // "{"
        return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    // MARK: decoding

    static func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }
    static func numOrNaN(_ v: Any?) -> Double? { v is NSNull ? .nan : num(v) }
    static func fixedOrNaN(_ v: Any?, _ decimals: Int) -> Float? { v is NSNull ? .nan : fixed(v, decimals) }

    /// The 21 landmarks of a hand line: "lm" (wrist absolute, the rest each relative to its parent joint) or "lma" (all absolute).
    static func landmarks(_ h: [String: Any]) -> [SIMD2<Float>]? {
        let relative = h["lm"] != nil
        guard let a = (relative ? h["lm"] : h["lma"]) as? [Any], a.count == 42 else { return nil }
        var v: [Double] = []
        for e in a {
            if e is NSNull { v.append(.nan); continue }
            guard let d = num(e) else { return nil }
            v.append(d)
        }
        if relative {
            for k in 1..<21 {
                let p = TraceEncoder.parent(of: k)
                v[2 * k] += v[2 * p]
                v[2 * k + 1] += v[2 * p + 1]
            }
        }
        return (0..<21).map { SIMD2(Float(v[2 * $0] / 10), Float(v[2 * $0 + 1] / 10)) }
    }

    static func flag(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber else { return nil }
        return n.boolValue
    }
    /// Numbers stored with `decimals` decimals (fixed-point), read back exactly: see `TraceFixed.snap`. With a `scale` they are whole
    /// counts of 1/scale (percent): the integers parse exactly.
    static func floats(_ v: Any?, count: Int, scale: Double = 1, decimals: Int? = nil) -> [Float]? {
        guard let a = v as? [Any], a.count == count else { return nil }
        var out: [Float] = []
        out.reserveCapacity(count)
        for e in a {
            if e is NSNull { out.append(.nan); continue }
            guard let d = num(e) else { return nil }
            out.append(decimals.map { TraceFixed.snap(d, $0) } ?? Float(d / scale))
        }
        return out
    }
    static func fixed(_ v: Any?, _ decimals: Int) -> Float? { num(v).map { TraceFixed.snap($0, decimals) } }
    static func optionalFloats(_ v: Any?, maxCount count: Int, decimals: Int? = nil) -> [Float?]? {
        guard let a = v as? [Any], a.count <= count else { return nil }
        var out: [Float?] = []
        for e in a {
            if e is NSNull { out.append(nil); continue }
            guard let d = num(e) else { return nil }
            out.append(decimals.map { TraceFixed.snap(d, $0) } ?? Float(d))
        }
        while out.count < count { out.append(nil) }
        return out
    }

    static func decodeHeader(_ o: [String: Any], format: String) throws -> TraceHeader {
        guard let cam = o["camera"] as? [String: Any], let w = num(cam["w"]), let h = num(cam["h"]),
              let fx = num(cam["fx"]), let fy = num(cam["fy"]), let cx = num(cam["cx"]), let cy = num(cam["cy"]),
              w >= 1, h >= 1, w < 100_000, h < 100_000 else { throw TraceError.malformedHeader("camera size and intrinsics are required") }
        if let slice = o["slice"] as? String, slice != "hands" { throw TraceError.malformedHeader("this is the \"\(slice)\" slice, not the hands slice") }
        guard fx.isFinite, fy.isFinite, fx > 0, fy > 0, fx < 1e6, fy < 1e6 else { throw TraceError.malformedHeader("the focal length must be positive") }
        guard cx.isFinite, cy.isFinite, cx >= 0, cx <= w, cy >= 0, cy <= h else { throw TraceError.malformedHeader("the principal point must be inside the image") }
        let app = o["app"] as? [String: Any] ?? [:]
        let solver = o["solver"] as? [String: Any] ?? [:]
        var header = TraceHeader(device: o["device"] as? String ?? "", cameraSource: cam["source"] as? String ?? "wide", width: Int(w), height: Int(h),
                                 focalLength: SIMD2(TraceFixed.snap(fx, 2), TraceFixed.snap(fy, 2)), principalPoint: SIMD2(TraceFixed.snap(cx, 2), TraceFixed.snap(cy, 2)),
                                 detectorHz: num(o["hz"]) ?? 0, appCommit: app["commit"] as? String ?? "", appBuild: app["build"] as? String ?? "",
                                 pinchStartResults: num(solver["pinchStartResults"]).map { Int(max(1, min($0, 100))) } ?? 3,
                                 minHandConfidence: fixed(solver["minHandConfidence"], 3) ?? HandSolver.minHandConfidence,
                                 solverFresh: flag(solver["fresh"]) ?? true, seed: (o["seed"] as? NSNumber).map { $0.uint64Value },
                                 synthetic: flag(o["synthetic"]) ?? false, scenario: o["scenario"] as? String)
        header.format = format
        header.cameraModel = cam["model"] as? String ?? "pinhole"
        return header
    }

    static func decodeFrame(_ o: [String: Any], carry: inout TraceEncoder.CarryState) -> TraceFrame? {
        guard let t = num(o["t"]), t.isFinite, abs(t) < 1e9 else { return nil }
        var pose: [Float]
        if let p = floats(o["pose"], count: 16, decimals: 4) { pose = p }
        else if let q = floats(o["pose"], count: 12, decimals: 4) { pose = [q[0], q[1], q[2], 0, q[3], q[4], q[5], 0, q[6], q[7], q[8], 0, q[9], q[10], q[11], 1] }
        else { return nil }
        let dl = num(o["dl"]) ?? 0
        guard dl.isFinite, abs(dl) < 1e12 else { return nil }
        let capture = TraceFixed.micros(t)
        guard let handObjects = o["hands"] as? [Any] else { return nil }
        var hands: [TraceHand] = []
        for case let h as [String: Any] in handObjects {
            guard let lm = landmarks(h), let lc = floats(h["lc"], count: 21, scale: 100), let hc = numOrNaN(h["hc"]) else { return nil }
            let c: RawHand.Chirality = (h["c"] as? String) == "L" ? .left : (h["c"] as? String) == "R" ? .right : .unknown
            hands.append(TraceHand(chirality: c, confidence: Float(hc / 100), landmarks: lm, confidences: lc))
        }
        guard hands.count == handObjects.count else { return nil }
        var summary: String?
        var depth: [TraceHandDepth?] = []
        if let d = o["depth"] as? [String: Any] {
            summary = d["s"] as? String ?? carry.depthSummary ?? ""
            carry.depthSummary = summary
            for e in d["h"] as? [Any] ?? [] {
                if let v = optionalFloats(e, maxCount: 5, decimals: 3) {
                    depth.append(TraceHandDepth(palmMedian: v[0], thumbTip: v[1], indexTip: v[2], thumbJoint: v[3], indexJoint: v[4]))
                } else { depth.append(nil) }
            }
            if depth.count != hands.count { depth = [TraceHandDepth?](repeating: nil, count: hands.count) }
        }
        var fused: [TraceFused]?
        if let list = o["fused"] as? [Any] {
            var out: [TraceFused] = []
            for case let f as [String: Any] in list {
                guard let slot = num(f["slot"]), let j = floats(f["j"], count: 63, decimals: 4), let pp = floats(f["pp"], count: 3, decimals: 4),
                      let p = flag(f["p"]), let h = fixedOrNaN(f["h"], 3), let cf = numOrNaN(f["cf"]), let d = fixedOrNaN(f["d"], 4) else { return nil }
                out.append(TraceFused(slot: Int(slot), joints: stride(from: 0, to: 63, by: 3).map { SIMD3(j[$0], j[$0 + 1], j[$0 + 2]) }, pinched: p,
                                      pinchPoint: SIMD3(pp[0], pp[1], pp[2]), handedness: h, confidence: Float(cf / 100), distance: d))
            }
            fused = out
        }
        var truth: [TraceTruth]?
        if let list = o["gt"] as? [Any] {
            var out: [TraceTruth] = []
            for case let g as [String: Any] in list {
                guard let id = num(g["id"]), let r = flag(g["r"]), let v = flag(g["v"]), let p = flag(g["p"]), let d = fixedOrNaN(g["d"], 4),
                      let j = floats(g["j"], count: 63, decimals: 4) else { return nil }
                out.append(TraceTruth(id: Int(id), isRight: r, inView: v, pinched: p, depth: d,
                                      joints: stride(from: 0, to: 63, by: 3).map { SIMD3(j[$0], j[$0 + 1], j[$0 + 2]) }))
            }
            truth = out
        }
        // A few frames either way is all a display time can be; anything else is a damaged number and is left out.
        let shown = num(o["sh"]).flatMap { $0.isFinite && abs($0) <= 1e6 ? $0 : nil }
        carry.tracking = o["track"] as? String ?? carry.tracking
        carry.thermal = o["thermal"] as? String ?? carry.thermal
        return TraceFrame(captureMicros: capture, arrivalMicros: capture + Int64(dl), cameraToWorld: pose,
                          trackingState: carry.tracking, thermalState: carry.thermal,
                          depthSummary: summary, hands: hands, handDepth: depth, fused: fused, truth: truth,
                          shownMicros: shown.map { capture + Int64(dl) + Int64($0) })
    }

    static func decodeLabel(_ o: [String: Any]) -> TraceLabel? {
        guard let t = num(o["t"]), t.isFinite, abs(t) < 1e9, let ev = (o["ev"] as? String).flatMap(TraceLabel.Event.init(rawValue:)) else { return nil }
        let side = (o["hand"] as? String).flatMap(TraceLabel.Side.init(rawValue:)) ?? .unknown
        return TraceLabel(micros: TraceFixed.micros(t), event: ev, side: side)
    }
}

/// Streams a trace to disk. Each line is one `write` of the whole line, so a crash or a killed app
/// leaves every earlier line intact and at worst one cut-short last line, which `TraceReader`
/// tolerates. Thread-safe.
public final class TraceWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var closed = false
    private var carry = TraceEncoder.CarryState()
    public private(set) var bytesWritten: Int64 = 0

    /// Creates (replacing) the file and writes the header.
    public init(url: URL, header: TraceHeader) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        try write(TraceEncoder.line(header))
    }

    /// Continues an existing trace (after a restart): the header is not written again. If the file
    /// ended in a cut-short line, a newline is added first so the next line starts clean.
    public init(resuming url: URL) throws {
        let reader = try FileHandle(forReadingFrom: url)
        let end = try reader.seekToEnd()
        var lastByte: Data?
        if end > 0 {
            try reader.seek(toOffset: end - 1)
            lastByte = try reader.read(upToCount: 1)
        }
        try reader.close()
        // What the reader holds after the lines already there (tracking, thermal, the depth summary), so the first frame written does
        // not leave out a key the reader would then fill in wrongly from the old state.
        var state = TraceEncoder.CarryState()
        if let existing = try? TraceReader.read(url: url) {
            for f in existing.trace.frames {
                state.tracking = f.trackingState
                state.thermal = f.thermalState
                if let d = f.depthSummary { state.depthSummary = d }
            }
        }
        carry = state
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        if let lastByte, lastByte != Data([0x0A]) { try handle.write(contentsOf: Data([0x0A])) }
    }

    public func append(_ frame: TraceFrame) throws { try write { TraceEncoder.line(frame, carry: &$0) } }
    public func append(_ label: TraceLabel) throws { try write { _ in TraceEncoder.line(label) } }
    public func append(_ entry: TraceEntry) throws {
        if case .damaged = entry { return }   // a reading artefact, nothing to write
        try write { TraceEncoder.line(entry, carry: &$0) }
    }
    /// Notes that `count` results were dropped before capture time `micros` (the recorder's bounded queue was full).
    public func appendDrops(_ count: Int, micros: Int64) throws { try write(TraceEncoder.line(dropped: count, micros: micros)) }

    private func write(_ make: (inout TraceEncoder.CarryState) -> String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        var next = carry
        let line = make(&next)
        try send(line)
        carry = next
    }

    private func write(_ line: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        try send(line)
    }

    private func send(_ line: String) throws {
        let data = Data((line + "\n").utf8)
        try handle.write(contentsOf: data)
        bytesWritten += Int64(data.count)
    }

    /// Forces the file to disk (call now and then; a crash of the app alone loses nothing already written).
    public func flush() throws {
        lock.lock(); defer { lock.unlock() }
        if !closed { try handle.synchronize() }
    }

    public func close() throws {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try handle.synchronize()
        try handle.close()
    }

    deinit { if !closed { try? handle.close() } }
}
