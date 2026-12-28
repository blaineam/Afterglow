import Foundation

/// Reed-Solomon over GF(256) with the streamer's Cauchy matrix (`streamer/src/fec.rs`): any
/// `m` lost shards of a block are rebuilt from `m` parity shards.
enum FEC {
    private static let tables: (exp: [UInt8], log: [UInt8]) = {
        var exp = [UInt8](repeating: 0, count: 512), log = [UInt8](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            log[x] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= 0x11d }
        }
        for i in 255..<512 { exp[i] = exp[i - 255] }
        return (exp, log)
    }()

    static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        a == 0 || b == 0 ? 0 : tables.exp[Int(tables.log[Int(a)]) + Int(tables.log[Int(b)])]
    }
    private static func inverse(_ a: UInt8) -> UInt8 { tables.exp[255 - Int(tables.log[Int(a)])] }
    private static func coefficient(_ k: Int, _ parity: Int, _ data: Int) -> UInt8 { inverse(UInt8(k + parity) ^ UInt8(data)) }

    private static func add(_ out: inout [UInt8], _ input: [UInt8], times c: UInt8) {
        if c == 0 { return }
        let row = (0..<256).map { mul(UInt8($0), c) }
        let n = min(out.count, input.count)
        out.withUnsafeMutableBufferPointer { o in
            input.withUnsafeBufferPointer { i in
                row.withUnsafeBufferPointer { r in for j in 0..<n { o[j] ^= r[Int(i[j])] } }
            }
        }
    }

    static func encode(_ data: [[UInt8]], parity m: Int) -> [[UInt8]] {
        (0..<m).map { i in
            var p = [UInt8](repeating: 0, count: data[0].count)
            for (j, d) in data.enumerated() { add(&p, d, times: coefficient(data.count, i, j)) }
            return p
        }
    }

    /// Rebuilds the missing data shards in place (data, then parity). False when too few are left.
    static func rebuild(_ shards: inout [[UInt8]?], data k: Int) -> Bool {
        let missing = (0..<k).filter { shards[$0] == nil }
        if missing.isEmpty { return true }
        let rows = (k..<shards.count).filter { shards[$0] != nil }.prefix(missing.count)
        guard rows.count == missing.count else { return false }
        var values = rows.map { r -> [UInt8] in
            var v = shards[r]!
            for j in 0..<k { if let d = shards[j] { add(&v, d, times: coefficient(k, r - k, j)) } }
            return v
        }
        var a = rows.map { r in missing.map { coefficient(k, r - k, $0) } }
        for c in missing.indices {
            guard let p = (c..<missing.count).first(where: { a[$0][c] != 0 }) else { return false }
            a.swapAt(c, p)
            values.swapAt(c, p)
            let f = inverse(a[c][c])
            a[c] = a[c].map { mul($0, f) }
            var scaled = [UInt8](repeating: 0, count: values[c].count)
            add(&scaled, values[c], times: f)
            values[c] = scaled
            for r in missing.indices where r != c && a[r][c] != 0 {
                let f = a[r][c]
                add(&a[r], a[c], times: f)
                add(&values[r], values[c], times: f)
            }
        }
        for (j, v) in zip(missing, values) { shards[j] = v }
        return true
    }
}

public struct EncodedFrame: Sendable {
    public var number: UInt32
    public var key: Bool
    public var hevc: Bool
    /// The computer's clock, in µs, when its screen held this picture.
    public var captured: UInt64
    /// Annex B.
    public var bytes: Data
}

struct Missing: Equatable {
    var frame: UInt32, block: UInt8, shards: [UInt8]
    func pack() -> Data { Data([Wire.missing]) + frame.littleEndianBytes + Data([block, UInt8(shards.count)] + shards) }
}

/// Puts frames together from packets in any order, as `streamer/src/assemble.rs` does: rebuilds
/// from parity, asks again for the rest, waits briefly, then asks for a new key frame.
struct Assembler {
    private struct Block { var shards: [[UInt8]?]; var data: Int; var have = 0; var size: Int }
    private struct Partial { var about: Shard; var blocks: [Block?]; var first: UInt64; var done: Data? }

    static let waiting: UInt32 = 64
    static let largest = 100 * 64 * Wire.shard
    private var frames: [UInt32: Partial] = [:]
    private var next: UInt32 = 0
    private var started = false
    private(set) var needKey = true
    private var asked: [UInt32: (at: UInt64, times: Int)] = [:]
    private var late: (frame: UInt32, since: UInt64)?
    private var sent: UInt32 = 0
    private(set) var rebuilt = 0
    private(set) var lostFrames = 0
    var held: Int { frames.count }

    mutating func push(_ s: Shard, _ bytes: Data, now: UInt64) {
        if started && s.frame < next || s.length > Self.largest { return }
        if started, s.frame - next > Self.waiting {
            frames.removeAll()
            next = s.frame
            needKey = true
        }
        if frames.count > Self.waiting, frames[s.frame] == nil, let oldest = frames.keys.min() { frames[oldest] = nil }
        var p = frames[s.frame] ?? Partial(about: s, blocks: Array(repeating: nil, count: Int(s.blocks)), first: now, done: nil)
        let a = p.about
        guard p.done == nil, a.blocks == s.blocks, a.length == s.length, a.key == s.key, a.hevc == s.hevc, a.captured == s.captured else { return }
        let total = Int(s.data) + Int(s.parity)
        // Taken out while it is changed, so that the shards are not copied each time.
        frames[s.frame] = nil
        defer { frames[s.frame] = p }
        var b = p.blocks[Int(s.block)] ?? Block(shards: Array(repeating: nil, count: total), data: Int(s.data), size: bytes.count)
        p.blocks[Int(s.block)] = nil
        if b.shards.count == total, b.data == Int(s.data), b.size == bytes.count, b.shards[Int(s.index)] == nil {
            b.shards[Int(s.index)] = [UInt8](bytes)
            b.have += 1
        }
        p.blocks[Int(s.block)] = b
        guard p.blocks.allSatisfy({ $0.map { $0.have >= $0.data } ?? false }) else { return }
        var out = Data(capacity: Int(s.length) + Wire.shard)
        for i in p.blocks.indices {
            guard var b = p.blocks[i] else { return }
            if b.shards[..<b.data].contains(where: { $0 == nil }) {
                rebuilt += 1
                guard FEC.rebuild(&b.shards, data: b.data) else { return }
            }
            for d in b.shards[..<b.data] { out.append(contentsOf: d!) }
        }
        guard out.count >= Int(s.length) else { return }
        p.blocks = []
        p.done = out.prefix(Int(s.length))
    }

    mutating func sentUpTo(_ count: UInt32) {
        if count > sent, count <= next + Self.waiting { sent = count }
    }

    /// The frames that can be decoded now, in order. `patience` is how long a missing piece is
    /// worth waiting for, in µs.
    mutating func ready(now: UInt64, patience: UInt64) -> [EncodedFrame] {
        var out: [EncodedFrame] = []
        while true {
            // A complete key frame later on beats waiting for anything before it.
            if needKey || frames[next]?.done == nil {
                guard let k = frames.filter({ $0.value.about.key && $0.value.done != nil }).keys.min() else { break }
                if started && !needKey { lostFrames += Int(k - next) }
                frames = frames.filter { $0.key >= k }
                next = k
                started = true
                needKey = false
            }
            guard let p = frames.removeValue(forKey: next), let bytes = p.done else { break }
            out.append(EncodedFrame(number: next, key: p.about.key, hevc: p.about.hevc, captured: p.about.captured, bytes: bytes))
            next += 1
            late = nil
        }
        if !asked.isEmpty { asked = asked.filter { $0.key >= next } }
        if started, !needKey, let first = frames[next]?.first ?? frames.values.map(\.first).min() {
            if late?.frame != next { late = (next, first) }
            if let late, now > late.since, now - late.since > patience {
                needKey = true
                lostFrames += 1
            }
        }
        if needKey, started, let newest = frames.keys.max() {
            frames = frames.filter { $0.value.about.key || $0.key + 2 > newest }
        }
        return out
    }

    /// What to ask for again: at most three times each, and no more often than a round trip.
    mutating func missing(now: UInt64, roundTrip: UInt64) -> [Missing] {
        var out: [Missing] = []
        if !started || needKey {
            if let k = frames.filter({ $0.value.about.key && $0.value.done == nil }).keys.max() { ask(k, now, roundTrip, &out) }
            return out
        }
        guard let newest = [frames.keys.max(), sent > 0 ? sent - 1 : nil].compactMap({ $0 }).max(), newest >= next else { return out }
        for n in next...newest where frames[n]?.done == nil { ask(n, now, roundTrip, &out) }
        return out
    }

    private mutating func ask(_ n: UInt32, _ now: UInt64, _ roundTrip: UInt64, _ out: inout [Missing]) {
        let overtaken = frames.keys.contains { $0 > n } || n + 1 < sent || (n + 1 == sent && frames[n] == nil)
        guard let p = frames[n] else {
            if overtaken, mayAsk(n, now, roundTrip) { out.append(Missing(frame: n, block: 0, shards: [])) }
            return
        }
        // Nothing newer yet: give the rest of the frame time to arrive.
        if !overtaken, now < p.first + 12_000 { return }
        var wanted: [Missing] = []
        for (i, b) in p.blocks.enumerated() {
            guard let b else { wanted.append(Missing(frame: n, block: UInt8(i), shards: [])); continue }
            if b.have < b.data {
                let shards = (0..<b.data).filter { b.shards[$0] == nil }.prefix(b.data - b.have).map { UInt8($0) }
                wanted.append(Missing(frame: n, block: UInt8(i), shards: shards))
            }
        }
        if !wanted.isEmpty, mayAsk(n, now, roundTrip) { out += wanted }
    }

    private mutating func mayAsk(_ n: UInt32, _ now: UInt64, _ roundTrip: UInt64) -> Bool {
        let a = asked[n] ?? (0, 0)
        if a.times >= 3 || (a.times > 0 && now - a.at < max(roundTrip, 4_000) * 3 / 2) { return false }
        asked[n] = (now, a.times + 1)
        return true
    }
}
