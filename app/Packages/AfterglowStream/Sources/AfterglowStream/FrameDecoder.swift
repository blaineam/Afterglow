import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Annex B frames to pictures, on the phone's video decoder. A picture is handed over as soon as
/// it is made: there are no reordered frames to wait for.
public final class FrameDecoder: @unchecked Sendable {
    public struct Picture: @unchecked Sendable {
        public let buffer: CVPixelBuffer
        public let captured: UInt64
    }
    /// Comes on the decoder's thread.
    public var onPicture: (@Sendable (Picture) -> Void)?
    /// The decoder lost its state, as it does when the app has been in the background: nothing
    /// shows until the next key frame.
    public private(set) var failures = 0
    /// The last thing VideoToolbox refused, for the log.
    public var problem: String? { lock.withLock { said } }
    private let lock = NSLock()
    private var said: String?
    private func say(_ s: String) { lock.withLock { said = s } }
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sets: [Data] = []

    public init() {}
    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    /// The units of an Annex B frame, without their start codes.
    static func units(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var starts: [(code: Int, body: Int)] = []
        var i = 0
        while i + 2 < b.count {
            if b[i + 2] > 1 { i += 3 } else if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                starts.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3))
                i += 3
            } else { i += 1 }
        }
        return starts.indices.compactMap { k in
            let end = k + 1 < starts.count ? starts[k + 1].code : b.count
            return starts[k].body < end ? Data(b[starts[k].body..<end]) : nil
        }
    }

    public func decode(_ f: EncodedFrame) {
        var body = Data(capacity: f.bytes.count + 16)
        var found: [Data] = []
        for u in Self.units(f.bytes) {
            let kind = f.hevc ? u[0] >> 1 & 63 : u[0] & 31
            if f.hevc ? (32...34).contains(kind) : (kind == 7 || kind == 8) { found.append(u); continue }
            if f.hevc ? kind == 35 : kind == 9 { continue } // a delimiter
            body.append(UInt32(u.count).bigEndianBytes)
            body.append(u)
        }
        if !found.isEmpty, found != sets || session == nil { start(found, hevc: f.hevc) }
        guard let session, let format, !body.isEmpty else { failures += 1; return }
        var block: CMBlockBuffer?, sample: CMSampleBuffer?
        let count = body.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              body.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count) }) == noErr else { return }
        var size = count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
        let captured = f.captured, onPicture = onPicture, key = f.key
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            if status == noErr, let image { onPicture?(Picture(buffer: image, captured: captured)) } else { self?.say("frame \(status), key \(key)") }
        }
        if status != noErr {
            failures += 1
            say("decode \(status)")
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    private func start(_ found: [Data], hevc: Bool) {
        if let session { VTDecompressionSessionInvalidate(session) }
        (session, format, sets) = (nil, nil, found)
        // Copied to memory that stays put while the description is made.
        let memory = found.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { memory.forEach { $0.deallocate() } }
        let pointers = memory.map { UnsafePointer($0) }, sizes = found.map(\.count)
        let status = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: found.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: found.count, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        guard status == noErr, let format else { return say("format \(status)") }
        let image: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferMetalCompatibilityKey: true]
        var made: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: image as CFDictionary,
                                                   outputCallback: nil, decompressionSessionOut: &made)
        guard created == noErr, let made else { return say("session \(created)") }
        VTSessionSetProperty(made, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = made
    }
}

extension FixedWidthInteger {
    var bigEndianBytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}
