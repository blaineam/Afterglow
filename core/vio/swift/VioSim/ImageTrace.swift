// Images beside a trace: the same layout the phone recorder writes with `vioTracePixels 1`
// (app/Afterglow/Tracking/VioTraceRecorder.swift): for `name.jsonl`, a folder `name-cam0/`
// holding one binary PGM (P5, 8-bit luma) per frame, named by the frame's stamp in nanoseconds.
// The trace's frame lines still carry the stamp and exposure; the image is found by stamp.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public enum ImageTrace {
    public struct PGMError: Error, CustomStringConvertible, Equatable {
        public var message: String
        public var description: String { "pgm: \(message)" }
    }

    /// The image folder of a trace file: `x/name.jsonl` -> `x/name-cam0`.
    public static func folder(forTrace path: String) -> String {
        let base = path.hasSuffix(".jsonl") ? String(path.dropLast(".jsonl".count)) : path
        return base + "-cam0"
    }

    public static func pgm(width: Int, height: Int, pixels: [UInt8]) -> Data {
        Data("P5\n\(width) \(height)\n255\n".utf8) + Data(pixels)
    }

    /// Binary PGM with a maximum value of 255 (comments allowed in the header). Strict: a short
    /// file or another maximum is an error.
    public static func readPGM(_ data: Data) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let b = [UInt8](data)
        var i = 0
        func skipSpace() {
            while i < b.count {
                if b[i] == UInt8(ascii: "#") { while i < b.count && b[i] != 0x0A { i += 1 } }
                else if b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 }
                else { break }
            }
        }
        func number() throws -> Int {
            skipSpace()
            let start = i
            while i < b.count, b[i] >= 0x30, b[i] <= 0x39 { i += 1 }
            guard i > start, i - start < 9, let n = Int(String(decoding: b[start..<i], as: UTF8.self)) else { throw PGMError(message: "bad header number") }
            return n
        }
        guard b.count >= 2, b[0] == UInt8(ascii: "P"), b[1] == UInt8(ascii: "5") else { throw PGMError(message: "not a binary PGM (P5)") }
        i = 2
        let w = try number(), h = try number(), maxv = try number()
        guard w > 0, h > 0, maxv == 255 else { throw PGMError(message: "want 8-bit (maximum 255), positive size") }
        guard i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 else { throw PGMError(message: "no space after the header") }
        i += 1
        guard b.count - i == w * h else { throw PGMError(message: "\(b.count - i) bytes of pixels for \(w)x\(h)") }
        return (w, h, Array(b[i...]))
    }

    public static func write(_ f: ImageFrame, toFolder folder: String) throws {
        var px = [UInt8]()
        px.reserveCapacity(f.width * f.height)
        for y in 0..<f.height { px.append(contentsOf: f.luma[(y * f.stride)..<(y * f.stride + f.width)]) }
        try pgm(width: f.width, height: f.height, pixels: px).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(f.t).pgm"))
    }

    /// The image of the frame stamped t, or nil if the folder has none.
    public static func read(folder: String, frame: FeatureFrame) throws -> ImageFrame? {
        let url = URL(fileURLWithPath: folder).appendingPathComponent("\(frame.t).pgm")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let p = try readPGM(try Data(contentsOf: url))
        return ImageFrame(t: frame.t, exposure: frame.exposure, width: p.width, height: p.height, stride: p.width, luma: p.pixels)
    }
}
