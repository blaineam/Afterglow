// SPDX-License-Identifier: AGPL-3.0-or-later
import XCTest
@testable import AfterglowPoseSeam

final class StoredZipTests: XCTestCase {
    private func temp() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("afterglow-zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func testCRCMatchesTheKnownValue() {
        XCTAssertEqual(StoredZip.crc32(Array("123456789".utf8)), 0xCBF43926)
        XCTAssertEqual(StoredZip.crc32([UInt8]()), 0)
        let a = Array("12345".utf8), b = Array("6789".utf8)
        XCTAssertEqual(StoredZip.crc32(b, from: StoredZip.crc32(a)), 0xCBF43926, "a CRC can be continued")
    }

    func testRoundTripAndTheSystemUnzipAgrees() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = Data((0..<(3 << 20) + 17).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        let bigFile = dir.appendingPathComponent("big.bin")
        try big.write(to: bigFile)
        let zipURL = dir.appendingPathComponent("a.zip")
        let w = try StoredZip.Writer(url: zipURL)
        try w.add(name: "top/hello.txt", data: Data("héllo".utf8))
        try w.add(name: "top/sub/big.bin", file: bigFile)
        try w.add(name: "top/empty", data: Data())
        try w.finish()

        let archive = try Data(contentsOf: zipURL)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        XCTAssertEqual(try StoredZip.extract(archive, to: out), ["top/hello.txt", "top/sub/big.bin", "top/empty"])
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("top/sub/big.bin")), big)
        XCTAssertEqual(String(decoding: try Data(contentsOf: out.appendingPathComponent("top/hello.txt")), as: UTF8.self), "héllo")

        // The Mac's own unzip reads it too (the same tool Tools/vio_replay_recording.sh uses).
        let unzip = URL(fileURLWithPath: "/usr/bin/unzip")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: unzip.path), "no system unzip on this host")
        let p = Process()
        p.executableURL = unzip
        p.arguments = ["-tq", zipURL.path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testUnsafeNamesAreRefusedOnWriteAndRead() throws {
        for bad in ["../x", "/abs", "a/../b", "a//b", "a\\b", "", "./a", "a/\u{0001}"] {
            XCTAssertFalse(StoredZip.isSafe(name: bad), bad)
        }
        XCTAssertTrue(StoredZip.isSafe(name: "afterglow-recording/trace-cam0/123.pgm"))
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try StoredZip.Writer(url: dir.appendingPathComponent("a.zip"))
        XCTAssertThrowsError(try w.add(name: "../evil", data: Data([1])))
        // An archive that carries an unsafe name (made by another tool) is not extracted.
        let z = try StoredZip.Writer(url: dir.appendingPathComponent("b.zip"))
        try z.add(name: "ok/evil", data: Data([1, 2, 3]))
        try z.finish()
        var bytes = try Data(contentsOf: dir.appendingPathComponent("b.zip"))
        // Rewrite "ok/evil" to "../evil" in both the local header and the central directory.
        let from = Data("ok/evil".utf8), to = Data("../evil".utf8)
        while let r = bytes.range(of: from) { bytes.replaceSubrange(r, with: to) }
        XCTAssertThrowsError(try StoredZip.entries(of: bytes))
    }

    func testACorruptEntryFailsItsCRC() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = try StoredZip.Writer(url: dir.appendingPathComponent("a.zip"))
        try w.add(name: "t/x.bin", data: Data(repeating: 7, count: 100))
        try w.finish()
        var bytes = try Data(contentsOf: dir.appendingPathComponent("a.zip"))
        bytes[bytes.startIndex + 30 + "t/x.bin".utf8.count + 5] ^= 0xFF
        let e = try XCTUnwrap(try StoredZip.entries(of: bytes).first)
        XCTAssertThrowsError(try StoredZip.data(of: e, in: bytes))
        XCTAssertThrowsError(try StoredZip.entries(of: Data([1, 2, 3])))
    }

    func testTheArchiveCarriesNoTimestamps() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ name: String) throws -> Data {
            let u = dir.appendingPathComponent(name)
            let w = try StoredZip.Writer(url: u)
            try w.add(name: "t/x", data: Data([1, 2, 3]))
            try w.finish()
            return try Data(contentsOf: u)
        }
        let a = try make("a.zip")
        XCTAssertEqual(a, try make("b.zip"), "built twice, byte for byte the same (no time is stored)")
    }
}
