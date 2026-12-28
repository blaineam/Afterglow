import CryptoKit
import VideoToolbox
import XCTest
@testable import AfterglowStream

/// The player against the real streamer, over a real socket: `STREAMER` is the path of a build
/// with the test picture (`cargo build --release --features software-encoder`).
final class StreamerTests: XCTestCase {
    private var process: Process?
    private var output: Pipe?
    private var folder = URL.temporaryDirectory

    /// Starts the streamer and reads its pairing code.
    private func streamer(_ options: [String]) throws -> Invitation {
        guard let path = ProcessInfo.processInfo.environment["STREAMER"] else { throw XCTSkip("STREAMER is not set") }
        folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let p = Process(), out = Pipe()
        p.executableURL = URL(filePath: path)
        p.arguments = ["--text", "--view-only", "--port", String(Int.random(in: 40_000...60_000)), "--folder", folder.path()] + options
        p.standardOutput = out
        p.standardInput = Pipe()
        try p.run()
        process = p
        output = out
        var text = ""
        while true {
            let d = out.fileHandleForReading.availableData
            if d.isEmpty { throw StreamError.noAnswer }
            text += String(decoding: d, as: UTF8.self)
            if let line = text.split(separator: "\n", omittingEmptySubsequences: true).first(where: { $0.hasPrefix("afterglow-pc:") }), text.hasSuffix("\n") {
                // Drained from here on, so that the streamer never blocks on a full pipe.
                out.fileHandleForReading.readabilityHandler = { h in if !h.availableData.isEmpty {} }
                return try XCTUnwrap(Invitation(String(line)))
            }
        }
    }

    override func tearDown() {
        process?.terminate()
        try? FileManager.default.removeItem(at: folder)
    }

    private final class Seen: @unchecked Sendable {
        let lock = NSLock()
        var pictures: [(number: UInt32, age: Double)] = []
        var size = CGSize.zero
        var states: [StreamState] = []
        var sound = 0
        var numbers = StreamNumbers()
        var frames = 0
        var problem = ""
        func with<T>(_ f: (Seen) -> T) -> T { lock.withLock { f(self) } }
    }

    /// The number the test picture carries in its top row of blocks.
    private static func number(_ b: CVPixelBuffer) -> UInt32 {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let cell = CVPixelBufferGetWidth(b) / 32, row = CVPixelBufferGetBytesPerRow(b)
        let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        return (0..<32).reduce(0) { $0 | (p[cell / 2 * row + ($1 * cell + cell / 2) * 4 + 1] > 128 ? 1 << UInt32($1) : 0) }
    }

    private func watch(_ i: Invitation, key: Curve25519.KeyAgreement.PrivateKey, secret: Data?, wish: StreamWish = .init(), seconds: Double) -> Seen {
        let seen = Seen(), decoder = FrameDecoder()
        let c = StreamClient(computer: Computer(key: i.host, name: "", addresses: i.addresses.map { "127.0.0.1:" + $0.split(separator: ":").last! }), key: key, secret: secret, wish: wish, phoneName: "Test")
        decoder.onPicture = { p in
            // Not on the client's queue: a picture must not hold up the next packet.
            let now = c.hostNow() ?? 0
            let n = Self.number(p.buffer)
            seen.with { $0.pictures.append((n, Double(now - min(now, p.captured)) / 1000)); $0.size = CGSize(width: CVPixelBufferGetWidth(p.buffer), height: CVPixelBufferGetHeight(p.buffer)) }
        }
        c.onFrame = { f in seen.with { $0.frames += 1 }; decoder.decode(f) }
        c.onSound = { _, d in seen.with { $0.sound += d.count } }
        c.onState = { s in seen.with { $0.states.append(s) } }
        c.onNumbers = { n in seen.with { $0.numbers = n } }
        c.start()
        Thread.sleep(forTimeInterval: seconds)
        c.stop()
        seen.with { $0.problem = "\($0.frames) frames came, \(decoder.failures) refused, \(decoder.problem ?? "no complaint")" }
        Thread.sleep(forTimeInterval: 0.3)
        return seen
    }

    func testPairsShowsThePictureAndComesBackWithoutTheCode() throws {
        let i = try streamer(["--pattern"])
        let phone = Curve25519.KeyAgreement.PrivateKey()
        XCTAssertEqual(watch(i, key: phone, secret: nil, seconds: 0.5).pictures.count, 0, "not before pairing")
        var wish = StreamWish()
        wish.hevc = false
        for secret in [i.secret, nil] {
            let s = watch(i, key: phone, secret: secret, wish: wish, seconds: 5)
            let ages = s.pictures.dropFirst(60).map(\.age).sorted()
            XCTAssertGreaterThan(ages.count, 180, "\(s.states), \(s.problem), \(s.numbers)")
            guard !ages.isEmpty else { return }
            XCTAssertEqual(s.size, CGSize(width: 1920, height: 1080))
            XCTAssertEqual(s.states.last, .ended(.byPhone))
            XCTAssertGreaterThan(s.sound, 4 * 48_000 * 4 * 8 / 10)
            let order = s.pictures.map(\.number)
            XCTAssertEqual(order, order.sorted(), "pictures out of order")
            XCTAssertGreaterThan(Set(order).count, order.count * 95 / 100)
            print(String(format: "MEASURED test picture, 1080p, captured to decoded: %d pictures, middle %.1f ms, 95%% %.1f ms", ages.count, ages[ages.count / 2], ages[ages.count * 95 / 100]), s.numbers)
        }
        XCTAssertEqual(watch(i, key: .init(), secret: i.secret, seconds: 0.5).pictures.count, 0, "the code works once")
    }

    /// The Mac's own screen, when this Mac lets the streamer see it (`SCREEN=1`).
    func testTheRealScreen() throws {
        guard ProcessInfo.processInfo.environment["SCREEN"] != nil else { throw XCTSkip("SCREEN is not set") }
        let i = try streamer([])
        let s = watch(i, key: .init(), secret: i.secret, seconds: 8)
        let ages = s.pictures.map(\.age).sorted()
        XCTAssertGreaterThan(ages.count, 0, "\(s.states)")
        guard !ages.isEmpty else { return }
        print(String(format: "MEASURED this Mac's screen, %.0f x %.0f, on screen to decoded: %d pictures, middle %.1f ms, 95%% %.1f ms", s.size.width, s.size.height, ages.count, ages[ages.count / 2], ages[ages.count * 95 / 100]), s.numbers)
    }
}
