// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation

/// Lines of `afterglow-trace/1`, slice "vio" (core/vio/swift/VioSim/Trace.swift has the format
/// and the reader), written from a phone: the same header and line types the simulator writes,
/// so replay and the scorer cannot tell them apart. The header carries what the platform
/// REPORTED (camera, mounting guess) and no rates and no time offset; there is no ground truth.
/// No pixels: a frame line holds the front-end's feature tracks (none until a front-end exists).
/// Numbers are written in their shortest exact form, so a trace reads back bit for bit.
public enum VioTraceLines {
    public static let format = "afterglow-trace/1"
    public static let slice = "vio"

    public static func header(device: String, scenario: String, camera: ReportedCamera,
                              imuFromCamera: ag_transform = Frames.reportedImuFromCamera) -> String {
        let q = imuFromCamera.q, p = imuFromCamera.p
        return "{\"type\":\"header\",\"format\":\(string(format)),\"slice\":\(string(slice)),\"device\":\(string(device)),"
            + "\"synthetic\":false,\"scenario\":\(string(scenario)),\"seed\":0,"
            + "\"camera\":{\"model\":\"radtan\",\"w\":\(camera.width),\"h\":\(camera.height),\"fx\":\(num(camera.fx)),\"fy\":\(num(camera.fy)),"
            + "\"cx\":\(num(camera.cx)),\"cy\":\(num(camera.cy)),\"dist\":[]},"
            + "\"imuFromCamera\":{\"q\":[\(num(q.0)),\(num(q.1)),\(num(q.2)),\(num(q.3))],\"p\":[\(num(p.0)),\(num(p.1)),\(num(p.2))]}}\n"
    }

    public static func imu(_ s: PairedImuSample) -> String {
        "{\"type\":\"imu\",\"t\":\(s.tNs),\"g\":[\(num(s.gyro.x)),\(num(s.gyro.y)),\(num(s.gyro.z))],\"a\":[\(num(s.accel.x)),\(num(s.accel.y)),\(num(s.accel.z))]}\n"
    }

    public static func frame(tNs: Int64, exposureNs: Int64, points: [TrackedPoint]) -> String {
        var out = "{\"type\":\"frame\",\"t\":\(tNs),\"exp\":\(exposureNs),\"f\":["
        var first = true
        for x in points {
            if !first { out += "," }
            first = false
            out += "\(x.id),\(num(x.u)),\(num(x.v))"
        }
        return out + "]}\n"
    }

    public static func thermal(tNs: Int64, level: Int) -> String { "{\"type\":\"thermal\",\"t\":\(tNs),\"level\":\(level)}\n" }
    public static func cost(tNs: Int64, ns: Int64) -> String { "{\"type\":\"cost\",\"t\":\(tNs),\"ns\":\(ns)}\n" }

    /// The simulator's number form: integers without a point, else Swift's shortest round-trip
    /// form. Non-finite values have no JSON form; they are written as 0 and the caller should not
    /// pass them (the recorder drops such samples before they get here).
    public static func num(_ x: Double) -> String {
        guard x.isFinite else { return "0" }
        if x == 0 { return x.sign == .minus ? "-0.0" : "0" }
        return x == x.rounded() && abs(x) < 1e15 ? String(Int64(x)) : "\(x)"
    }

    public static func string(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            default:
                if u.value < 0x20 {
                    let hex = String(u.value, radix: 16)
                    o += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else { o.unicodeScalars.append(u) }
            }
        }
        return o + "\""
    }
}

/// Debug-only pixels next to a trace, only when separately and explicitly asked for: 8-bit luma
/// at the tracker's working size as binary PGM (P5), one file per frame.
public enum LumaExport {
    /// The integer reduction that brings `width` to at most `maxWidth` (1 when it already fits).
    public static func factor(width: Int, maxWidth: Int) -> Int {
        guard maxWidth > 0, width > maxWidth else { return 1 }
        return (width + maxWidth - 1) / maxWidth
    }

    /// Box-averages an 8-bit plane by `factor` in both directions (edges that do not fill a box
    /// are dropped). Returns the new width, height and bytes.
    public static func downscale(_ src: UnsafeBufferPointer<UInt8>, width: Int, height: Int, stride: Int,
                                 factor k: Int) -> (width: Int, height: Int, pixels: [UInt8]) {
        let k = max(k, 1)
        let w = width / k, h = height / k
        var out = [UInt8](repeating: 0, count: w * h)
        let area = k * k
        for y in 0..<h {
            for x in 0..<w {
                var sum = 0
                for dy in 0..<k {
                    let row = (y * k + dy) * stride + x * k
                    for dx in 0..<k { sum += Int(src[row + dx]) }
                }
                out[y * w + x] = UInt8((sum + area / 2) / area)
            }
        }
        return (w, h, out)
    }

    public static func pgm(width: Int, height: Int, pixels: [UInt8]) -> [UInt8] {
        Array("P5\n\(width) \(height)\n255\n".utf8) + pixels
    }

    /// Reads back what `pgm` writes (binary P5, 8-bit, no comments): width, height, pixels; nil
    /// for anything else, including a short file.
    public static func readPGM(_ data: Data) -> (width: Int, height: Int, pixels: [UInt8])? {
        let b = [UInt8](data.prefix(64))
        var i = 0, numbers: [Int] = []
        guard b.count > 2, b[0] == UInt8(ascii: "P"), b[1] == UInt8(ascii: "5") else { return nil }
        i = 2
        while numbers.count < 3 {
            while i < b.count, b[i] == 0x20 || b[i] == 0x0A { i += 1 }
            let start = i
            while i < b.count, b[i] >= 0x30, b[i] <= 0x39 { i += 1 }
            guard i > start, i - start < 8, let n = Int(String(decoding: b[start..<i], as: UTF8.self)) else { return nil }
            numbers.append(n)
        }
        guard i < b.count, b[i] == 0x0A || b[i] == 0x20, numbers[2] == 255, numbers[0] > 0, numbers[1] > 0 else { return nil }
        let offset = i + 1
        guard data.count - offset == numbers[0] * numbers[1] else { return nil }
        return (numbers[0], numbers[1], [UInt8](data.dropFirst(offset)))
    }
}
