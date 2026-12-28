import AVFoundation
import Foundation

/// The computer's sound, a few packets behind the picture: enough to ride out a late packet, and
/// trimmed when it grows, so that sound never drifts away from the picture.
final class SoundQueue: @unchecked Sendable {
    /// Samples for one side, times two sides. Three packets are kept, ten at most.
    static let packet = 480, keep = 3 * 480, most = 10 * 480
    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: 48_000)
    private var read = 0, count = 0
    private var next: UInt32?
    private var playing = false
    private var taken = 0
    private var peak: Float = 0

    /// How many packets have been taken, and the loudest sample among them (0 to 1).
    var heard: (packets: Int, loudest: Float) { lock.withLock { (taken, peak) } }

    func push(_ number: UInt32, _ pcm: Data) {
        lock.lock()
        defer { lock.unlock() }
        if let next {
            let gap = Int32(bitPattern: number &- next)
            if gap < 0 { return } // too late, or twice
            for _ in 0..<min(Int(gap), 4) { append(repeatElement(0, count: Self.packet)) }
        }
        next = number &+ 1
        let samples = pcm.withUnsafeBytes { b in (0..<(b.count / 2)).map { Float(Int16(littleEndian: b.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 } }
        taken += 1
        for s in samples { peak = max(peak, abs(s)) }
        append(samples)
        if count > Self.most { read = (read + count - Self.keep) % ring.count; count = Self.keep }
    }

    private func append(_ samples: some Collection<Float>) {
        for s in samples { ring[(read + count) % ring.count] = s; count = min(count + 1, ring.count) }
    }

    /// Fills both sides, with silence until there is enough to go on.
    func pull(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        if !playing, count >= Self.keep { playing = true }
        for i in 0..<frames {
            if playing, count >= 2 {
                left[i] = ring[read]
                right[i] = ring[(read + 1) % ring.count]
                read = (read + 2) % ring.count
                count -= 2
            } else {
                playing = false
                left[i] = 0
                right[i] = 0
            }
        }
    }
}

public final class SoundPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let queue = SoundQueue()

    public init() {}

    public func push(_ number: UInt32, _ pcm: Data) { queue.push(number, pcm) }

    public var heard: (packets: Int, loudest: Float) { queue.heard }

    public func start() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let queue = queue
        let node = AVAudioSourceNode(format: format) { _, _, frames, list in
            let b = UnsafeMutableAudioBufferListPointer(list)
            guard b.count == 2, let l = b[0].mData, let r = b[1].mData else { return noErr }
            queue.pull(l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self), frames: Int(frames))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    public func stop() { engine.stop() }
}
