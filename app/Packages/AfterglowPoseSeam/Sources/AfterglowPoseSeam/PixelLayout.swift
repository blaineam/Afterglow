// SPDX-License-Identifier: AGPL-3.0-or-later

/// How a camera's bi-planar 4:2:0 buffer is laid out, from its four-character pixel format: the
/// rule ARController and UltraWideController each had inline, in one place. Some phones deliver
/// 10-bit video-range samples (x420) even for non-HDR formats; read as 8-bit they were coloured
/// static (2026-11-06), so the planes are read as 16-bit there.
public struct PixelLayout: Sendable, Equatable {
    public var tenBit: Bool
    /// Video range (Y 16-235, C 16-240 of 255) rather than full range.
    public var videoRange: Bool

    public static let yuv420v8: UInt32 = fourCC("420v")
    public static let yuv420f8: UInt32 = fourCC("420f")
    public static let yuv420v10: UInt32 = fourCC("x420")
    public static let yuv420f10: UInt32 = fourCC("xf20")

    public init(tenBit: Bool, videoRange: Bool) {
        self.tenBit = tenBit
        self.videoRange = videoRange
    }

    public init(pixelFormat: UInt32) {
        tenBit = pixelFormat == Self.yuv420v10 || pixelFormat == Self.yuv420f10
        videoRange = pixelFormat == Self.yuv420v8 || pixelFormat == Self.yuv420v10
    }

    public static func fourCC(_ s: StaticString) -> UInt32 {
        precondition(s.utf8CodeUnitCount == 4)
        let p = s.utf8Start
        return UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
    }

    /// The four characters of a pixel format, for the log ("?" when not printable).
    public static func name(_ format: UInt32) -> String {
        let bytes = [UInt8(format >> 24 & 0xff), UInt8(format >> 16 & 0xff), UInt8(format >> 8 & 0xff), UInt8(format & 0xff)]
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return "?" }
        return String(decoding: bytes, as: UTF8.self)
    }
}
