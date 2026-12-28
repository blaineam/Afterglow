import CryptoKit
import XCTest
@testable import AfterglowStream

final class PartsTests: XCTestCase {
    func testParityIsTheStreamers() {
        // `streamer/src/fec.rs` has the same numbers.
        let data = (0..<5).map { i in (0..<8).map { j in UInt8(i * 40 + j * 3) } }
        let p = FEC.encode(data, parity: 3)
        XCTAssertEqual(p, [[112, 19, 182, 104, 205, 174, 29, 250], [59, 212, 248, 211, 255, 16, 210, 191], [98, 3, 160, 151, 52, 85, 119, 97]])
        var shards: [[UInt8]?] = data + p
        for i in [0, 3, 4] { shards[i] = nil }
        XCTAssertTrue(FEC.rebuild(&shards, data: 5))
        XCTAssertEqual(shards[..<5].map { $0! }, data)
        for i in [0, 1, 2, 5] { shards[i] = nil }
        XCTAssertFalse(FEC.rebuild(&shards, data: 5))
    }

    private func packets(_ frame: UInt32, key: Bool, _ count: Int) -> [(Shard, Data)] {
        let data = (0..<count).map { i in (0..<20).map { UInt8(truncatingIfNeeded: Int(frame) * 7 + i * 20 + $0) } }
        let all = data + FEC.encode(data, parity: 1)
        return all.enumerated().map { i, d in
            (Shard(frame: frame, key: key, hevc: true, block: 0, blocks: 1, index: UInt8(i), data: UInt8(count), parity: 1, length: UInt32(count * 20 - 3), captured: 9, sent: 0), Data(d))
        }
    }

    func testFramesAreRepairedAskedForAndGivenUp() {
        var a = Assembler()
        for (s, d) in packets(0, key: true, 4).dropFirst() { a.push(s, d, now: 0) }
        let first = a.ready(now: 0, patience: 40_000)
        XCTAssertEqual(first.map(\.number), [0])
        XCTAssertEqual(first[0].bytes.count, 77)
        XCTAssertEqual(first[0].bytes[0], 0)
        XCTAssertEqual(a.rebuilt, 1)
        for (s, d) in packets(1, key: false, 4).dropFirst(3) { a.push(s, d, now: 1000) }
        for (s, d) in packets(2, key: false, 1) { a.push(s, d, now: 2000) }
        XCTAssertTrue(a.ready(now: 2000, patience: 40_000).isEmpty)
        XCTAssertEqual(a.missing(now: 2000, roundTrip: 5000), [Missing(frame: 1, block: 0, shards: [0, 1])])
        XCTAssertTrue(a.missing(now: 3000, roundTrip: 5000).isEmpty)
        for (s, d) in packets(1, key: false, 4).prefix(2) { a.push(s, d, now: 9000) }
        XCTAssertEqual(a.ready(now: 9000, patience: 40_000).map(\.number), [1, 2])
        a.sentUpTo(4)
        XCTAssertEqual(a.missing(now: 9500, roundTrip: 5000), [Missing(frame: 3, block: 0, shards: [])])
        for (s, d) in packets(4, key: false, 1) { a.push(s, d, now: 10_000) }
        XCTAssertTrue(a.ready(now: 10_000, patience: 40_000).isEmpty)
        XCTAssertTrue(a.ready(now: 60_000, patience: 40_000).isEmpty)
        XCTAssertTrue(a.needKey)
        for (s, d) in packets(6, key: true, 1) { a.push(s, d, now: 61_000) }
        XCTAssertEqual(a.ready(now: 61_000, patience: 40_000).map(\.number), [6])
        XCTAssertFalse(a.needKey)
    }

    func testAChannelRefusesRepeatsAndChanges() {
        let k = Data((0..<32).map { UInt8($0) }), l = Data(repeating: 7, count: 32)
        let a = Channel(send: k, receive: l, remote: 5), b = Channel(send: l, receive: k, remote: 6)
        let p = a.seal(Data("one".utf8))!
        XCTAssertEqual(b.open(p)?.message, Data("one".utf8))
        XCTAssertNil(b.open(p))
        XCTAssertNil(a.open(p))
        let good = a.seal(Data("two".utf8))!
        for i in 5..<good.count { var c = good; c[i] ^= 0x80; XCTAssertNil(b.open(c), "byte \(i)") }
        XCTAssertNotNil(b.open(good))
        XCTAssertNil(b.open(Data()))
        XCTAssertNil(b.open(Data([4, 1, 2])))
    }

    func testCodes() {
        let key = String(repeating: "ab", count: 32), secret = String(repeating: "cd", count: 16)
        let i = Invitation("afterglow-pc:1/\(key)/\(secret)/192.168.1.5:47811,[fd7a::1]:47811,evil.example:1")
        XCTAssertEqual(i?.addresses, ["192.168.1.5:47811", "[fd7a::1]:47811"])
        XCTAssertEqual(i?.secret, Data(repeating: 0xcd, count: 16))
        for bad in ["", "https://example.com", "afterglow-pc:1/\(key)/\(secret)/evil.example:1", "afterglow-pc:1/é/\(secret)/1.1.1.1:1", "afterglow-pc:1/\(key)/\(secret)"] {
            XCTAssertNil(Invitation(bad))
        }
    }

    func testAnnexBUnits() {
        let d = Data([0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 0, 0, 3, 1])
        XCTAssertEqual(FrameDecoder.units(d), [Data([0x67, 1, 2]), Data([0x68, 3]), Data([0x65, 0, 0, 3, 1])])
        XCTAssertEqual(FrameDecoder.units(Data([1, 2, 3])), [])
    }

    func testSoundWaitsThenPlaysAndStaysClose() {
        let q = SoundQueue()
        var l = [Float](repeating: 9, count: 240), r = l
        let loud = Data((0..<480).flatMap { _ in [UInt8(0), 0x40] })
        q.push(0, loud)
        q.pull(&l, &r, frames: 240)
        XCTAssertEqual(l[0], 0, "one packet is not enough to start on")
        for n in 1..<4 { q.push(UInt32(n), loud) }
        q.pull(&l, &r, frames: 240)
        XCTAssertEqual(l[0], 0.5)
        XCTAssertEqual(r[239], 0.5)
        // A burst after a stall is cut back rather than played late.
        for n in 4..<60 { q.push(UInt32(n), loud) }
        var heard = 0
        for _ in 0..<60 { q.pull(&l, &r, frames: 240); if l[239] != 0 { heard += 1 } }
        XCTAssertLessThanOrEqual(heard, 10)
    }

    func testNoiseIsHarmless() {
        var a = Assembler()
        for i in 0..<20_000 {
            var d = Data((0..<(i % 60)).map { _ in UInt8.random(in: 0...255) })
            if !d.isEmpty { d[0] = Wire.video }
            if d.count > 4 { d[3] = 0; d[4] = 0 }
            if let (s, b) = Shard.unpack(d) { a.push(s, b, now: UInt64(i)) }
            _ = a.ready(now: UInt64(i), patience: 100)
            XCTAssertLessThanOrEqual(a.held, 70)
        }
    }
}
