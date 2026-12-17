import XCTest
import simd
@testable import AfterglowTrackingCore

/// Tiny deterministic generator for the tests (no system randomness: the same bytes every run).
struct TestRNG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Float { Float(next() >> 40) / Float(1 << 24) }
    mutating func range(_ a: Float, _ b: Float) -> Float { a + (b - a) * unit() }
}

extension TraceEntry {
    /// Not a note about a damaged line.
    var isReadable: Bool { if case .damaged = self { return false } else { return true } }
}

/// A trace built from the solver test rig.
enum TraceFixture {
    static let header = TraceHeader(device: "TestPhone1,1", cameraSource: "wide", width: Rig.width, height: Rig.height,
                                    focalLength: Rig.focal, principalPoint: Rig.principal, detectorHz: 20, appCommit: "abc1234", appBuild: "7")

    static func quantized(_ h: RawHand) -> RawHand {
        RawHand(landmarks: h.landmarks.map { TraceFixed.quantize($0, 1) }, confidences: h.confidences.map { TraceFixed.quantize($0, 2) },
                confidence: TraceFixed.quantize(h.confidence, 2), chirality: h.chirality)
    }

    /// `hands(i)` for frame i at 20 Hz from t0, arriving `delay` later.
    static func trace(frames n: Int, t0: Double = 100, delay: Double = 0.08, depth: DepthGrid? = nil, thermal: (Int) -> String = { _ in "nominal" },
                      hands: (Int) -> [RawHand]) -> HandTrace {
        var trace = HandTrace(header: header)
        for i in 0..<n {
            let t = t0 + Double(i) / 20
            let ctx = Rig.frame(t, depth: depth)
            trace.entries.append(.frame(TraceFrame.capture(hands(i).map(quantized), frame: ctx, arrivalTime: t + delay, thermalState: thermal(i))))
        }
        return trace
    }

    /// One hand, drifting a little, pinching in frames 20..<40, missing in 50..<53, gone from 70..<100 (past the grace), back after; a second hand at 85...
    static func busy(depth: DepthGrid? = nil) -> HandTrace {
        trace(frames: 140, depth: depth) { i in
            var out: [RawHand] = []
            let x = 960 + 40 * sinf(Float(i) * 0.1)
            if !(50..<53).contains(i) && !(70..<100).contains(i) {
                out.append(Rig.hand(at: SIMD2(x, 720), tipGapPx: (20..<40).contains(i) || (110..<125).contains(i) ? 12 : 200, chirality: .right))
            }
            if i >= 85 && i < 130 { out.append(Rig.hand(at: SIMD2(x - 350, 700), chirality: .left)) }
            return out
        }
    }

    static func random(seed: UInt64, frames n: Int) -> HandTrace {
        var rng = TestRNG(state: seed)
        var trace = HandTrace(header: header)
        for i in 0..<n {
            let t = 5000 + Double(i) / 20
            var hands: [TraceHand] = []
            for _ in 0..<Int(rng.range(0, 3)) {
                hands.append(TraceHand(chirality: [.left, .right, .unknown][Int(rng.range(0, 2.99))], confidence: TraceFixed.quantize(rng.unit(), 2),
                                       landmarks: (0..<21).map { _ in TraceFixed.quantize(SIMD2(rng.range(-50, 1970), rng.range(-50, 1490)), 1) },
                                       confidences: (0..<21).map { _ in TraceFixed.quantize(rng.unit(), 2) }))
            }
            let depth: [TraceHandDepth?] = hands.map { _ in rng.unit() < 0.2 ? nil : TraceHandDepth(
                palmMedian: TraceFixed.quantize(rng.range(0.2, 1), 3), thumbTip: rng.unit() < 0.5 ? nil : TraceFixed.quantize(rng.range(0.2, 1), 3),
                indexTip: TraceFixed.quantize(rng.range(0.2, 1), 3), thumbJoint: nil, indexJoint: TraceFixed.quantize(rng.range(0.2, 1), 3)) }
            let fused = rng.unit() < 0.5 ? nil : hands.indices.map { s in
                TraceFused(slot: s, joints: (0..<21).map { _ in TraceFixed.quantize(SIMD3(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 0)), 4) },
                           pinched: rng.unit() < 0.5, pinchPoint: TraceFixed.quantize(SIMD3(rng.unit(), rng.unit(), -rng.unit()), 4),
                           handedness: TraceFixed.quantize(rng.unit(), 3), confidence: TraceFixed.quantize(rng.unit(), 2), distance: TraceFixed.quantize(rng.range(0.1, 1), 4))
            }
            let truth = rng.unit() < 0.5 ? nil : hands.indices.map { s in
                TraceTruth(id: s, isRight: s % 2 == 0, inView: rng.unit() < 0.5, pinched: rng.unit() < 0.5, depth: rng.range(0.2, 1),
                           joints: (0..<21).map { _ in SIMD3(rng.range(-1, 1), rng.range(-1, 1), rng.range(-1, 0)) })
            }
            trace.entries.append(.frame(TraceFrame(
                captureMicros: TraceFixed.micros(t), arrivalMicros: TraceFixed.micros(t + Double(rng.range(0, 0.2))),
                cameraToWorld: (0..<16).map { _ in TraceFixed.quantize(rng.range(-1, 1), 4) },
                trackingState: ["normal", "limited", "notAvailable"][i / 7 % 3], thermalState: ["nominal", "fair", "serious"][i / 11 % 3],
                depthSummary: depth.isEmpty || i % 5 == 0 ? nil : (i % 2 == 0 ? "256x192, confidence" : "192x256 \"quoted\" \\ n\u{e9}"),
                hands: hands, handDepth: depth, fused: fused, truth: truth)))
            if i % 9 == 4 {
                trace.entries.append(.label(TraceLabel(micros: TraceFixed.micros(t + 0.01), event: i % 2 == 0 ? .pinchStart : .pinchEnd, side: [.left, .right, .unknown][i % 3])))
            }
        }
        return trace
    }
}

final class TraceFormatTests: XCTestCase {
    // MARK: fixed point

    func testFixedPointText() {
        XCTAssertEqual(TraceFixed.text(Int64(5_000_016_667), 6), "5000.016667")
        XCTAssertEqual(TraceFixed.text(Int64(5_000_000_000), 6), "5000")
        XCTAssertEqual(TraceFixed.text(Int64(-5), 1), "-0.5")
        XCTAssertEqual(TraceFixed.text(Int64(120), 1), "12")
        XCTAssertEqual(TraceFixed.text(Int64(7), 4), "0.0007")
        XCTAssertEqual(TraceFixed.text(Float(0.45126), 4), "0.4513")
        XCTAssertEqual(TraceFixed.quantize(Float(2.5), 0), 3)   // half away from zero
        XCTAssertEqual(TraceFixed.quantize(Float(-2.5), 0), -3)
        XCTAssertEqual(TraceFixed.text(Float.nan, 2), "null")
        XCTAssertEqual(TraceFixed.text(Int64(0), 4), "0")
    }

    func testQuantizeIsIdempotentAndMatchesTheTextRoundTrip() {
        var rng = TestRNG(state: 9)
        for _ in 0..<2000 {
            let v = rng.range(-3000, 3000)
            for d in [1, 2, 3, 4] {
                let q = TraceFixed.quantize(v, d)
                XCTAssertEqual(TraceFixed.quantize(q, d), q)
                XCTAssertEqual(Float(Double(TraceFixed.text(q, d))!), q, "the stored text parses back to the quantized value")
            }
        }
    }

    // MARK: round trip

    func testRandomTracesRoundTripExactly() throws {
        for seed in 1...6 {
            let trace = TraceFixture.random(seed: UInt64(seed), frames: 60)
            let data = TraceEncoder.encode(trace)
            let read = try TraceReader.read(data: data)
            XCTAssertEqual(read.malformedLines, 0)
            XCTAssertEqual(read.unknownLines, 0)
            XCTAssertFalse(read.truncatedTail)
            XCTAssertEqual(read.trace, trace, "seed \(seed)")
            XCTAssertEqual(TraceEncoder.encode(read.trace), data, "re-encoding is byte-identical")
        }
    }

    func testHeaderRoundTripsWithSeedAndScenario() throws {
        var h = TraceFixture.header
        h.seed = 18_446_744_073_709_551_615
        h.synthetic = true
        h.scenario = "pinch \"hold\""
        h.pinchStartResults = 4
        h.cameraSource = "ultrawide"
        let read = try TraceReader.read(data: TraceEncoder.encode(HandTrace(header: h)))
        XCTAssertEqual(read.trace.header, h)
    }

    func testTheHeaderAndFrameLinesHaveTheDocumentedShape() {
        XCTAssertEqual(TraceEncoder.line(TraceFixture.header),
                       "{\"type\":\"header\",\"format\":\"afterglow-trace/1\",\"slice\":\"hands\",\"device\":\"TestPhone1,1\",\"camera\":{\"model\":\"pinhole\",\"source\":\"wide\",\"w\":1920,\"h\":1440,\"fx\":1384,\"fy\":1384,\"cx\":960,\"cy\":720},\"hz\":20,\"app\":{\"commit\":\"abc1234\",\"build\":\"7\"},\"solver\":{\"pinchStartResults\":3,\"minHandConfidence\":0.3},\"synthetic\":false}")
        var lm = [SIMD2<Float>](repeating: .zero, count: 21)
        lm[0] = SIMD2(1114.1, 887.64)
        let hand = TraceHand(chirality: .right, confidence: 0.9, landmarks: lm.map { TraceFixed.quantize($0, 1) }, confidences: [Float](repeating: 0.875, count: 21).map { TraceFixed.quantize($0, 2) })
        let frame = TraceFrame(captureMicros: 5_000_016_667, arrivalMicros: 5_000_100_000, cameraToWorld: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0.1235, -0.5, 0, 1],
                               hands: [hand])
        let line = TraceEncoder.line(frame)
        XCTAssertTrue(line.hasPrefix("{\"type\":\"frame\",\"t\":5000.016667,\"dl\":83333,\"pose\":[1,0,0,0,1,0,0,0,1,0.1235,-0.5,0],\"track\":\"normal\",\"thermal\":\"nominal\",\"hands\":[{\"c\":\"R\",\"hc\":90,\"lm\":[11141,8876,-11141,-8876,"), line)
        XCTAssertTrue(line.hasSuffix(",\"lc\":[88,88,88,88,88,88,88,88,88,88,88,88,88,88,88,88,88,88,88,88,88]}]}"), line)
        XCTAssertFalse(line.contains("depth"))
    }

    func testStateFieldsAreOmittedWhenUnchangedAndCarriedByTheReader() throws {
        var trace = TraceFixture.random(seed: 3, frames: 40)
        for i in trace.entries.indices { if case .frame(var f) = trace.entries[i] { f.trackingState = "limited"; f.thermalState = i < 20 ? "fair" : "serious"; trace.entries[i] = .frame(f) } }
        let text = String(decoding: TraceEncoder.encode(trace), as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "\"track\":").count - 1, 1, "stated once")
        XCTAssertEqual(text.components(separatedBy: "\"thermal\":").count - 1, 2, "stated at each change")
        XCTAssertEqual(try TraceReader.read(data: Data(text.utf8)).trace, trace)
    }

    func testNonFiniteNumbersAreWrittenAsNull() throws {
        var trace = TraceFixture.random(seed: 4, frames: 3)
        guard case .frame(var f) = trace.entries[0] else { return XCTFail() }
        f.hands = [TraceHand(chirality: .left, confidence: .nan, landmarks: [SIMD2<Float>](repeating: SIMD2(.nan, .infinity), count: 21), confidences: [Float](repeating: .nan, count: 21))]
        f.handDepth = [nil]; f.fused = nil; f.truth = nil
        trace.entries[0] = .frame(f)
        let data = TraceEncoder.encode(trace)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).lowercased().contains("nan"))
        let read = try TraceReader.read(data: data)
        guard case .frame(let g) = read.trace.entries[0] else { return XCTFail() }
        XCTAssertTrue(g.hands[0].landmarks[3].x.isNaN)
        XCTAssertEqual(read.malformedLines, 0)
    }

    // MARK: reader tolerance

    func testRejectsAnotherMajorVersionWithAClearError() {
        let line = TraceEncoder.line(TraceFixture.header).replacingOccurrences(of: "afterglow-trace/1", with: "afterglow-trace/2")
        XCTAssertThrowsError(try TraceReader.read(data: Data((line + "\n").utf8))) { error in
            XCTAssertEqual(error as? TraceError, .unsupportedVersion("afterglow-trace/2"))
            XCTAssertTrue("\(error)".contains("afterglow-trace/2") && "\(error)".contains("reads afterglow-trace/1"))
        }
        let minor = TraceEncoder.line(TraceFixture.header).replacingOccurrences(of: "afterglow-trace/1", with: "afterglow-trace/1.7")
        XCTAssertNoThrow(try TraceReader.read(data: Data((minor + "\n").utf8)), "a newer minor version of the same major reads")
    }

    func testRejectsFilesThatAreNotTraces() {
        XCTAssertThrowsError(try TraceReader.read(data: Data())) { XCTAssertEqual($0 as? TraceError, .empty) }
        XCTAssertThrowsError(try TraceReader.read(data: Data("  \n\n".utf8))) { XCTAssertEqual($0 as? TraceError, .empty) }
        XCTAssertThrowsError(try TraceReader.read(data: Data("hello\n".utf8))) { XCTAssertEqual($0 as? TraceError, .notATrace) }
        XCTAssertThrowsError(try TraceReader.read(data: Data("{\"type\":\"frame\"}\n".utf8))) { XCTAssertEqual($0 as? TraceError, .notATrace) }
        XCTAssertThrowsError(try TraceReader.read(data: Data("{\"type\":\"header\",\"format\":\"afterglow-trace/1\"}\n".utf8))) {
            guard case .malformedHeader = $0 as? TraceError else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try TraceReader.read(data: Data([0xFF, 0xFE, 0x00, 0x7B, 0x0A])))
    }

    func testIgnoresUnknownLineTypesAndKeys() throws {
        let trace = TraceFixture.random(seed: 5, frames: 10)
        var lines = String(decoding: TraceEncoder.encode(trace), as: UTF8.self).split(separator: "\n").map(String.init)
        lines.insert("{\"type\":\"imu\",\"t\":1,\"a\":[1,2,3]}", at: 3)
        lines.insert("{\"type\":\"note\",\"text\":\"hi\"}", at: 5)
        lines[2] = lines[2].replacingOccurrences(of: "\"type\":\"frame\",", with: "\"type\":\"frame\",\"future\":{\"x\":[1,2]},")
        lines[0] = lines[0].replacingOccurrences(of: "\"slice\"", with: "\"extra\":1,\"slice\"")
        let read = try TraceReader.read(data: Data((lines.joined(separator: "\n") + "\n").utf8))
        XCTAssertEqual(read.unknownLines, 2)
        XCTAssertEqual(read.malformedLines, 0)
        XCTAssertEqual(read.trace, trace)
    }

    func testCountsDamagedLinesAndKeepsReading() throws {
        let trace = TraceFixture.random(seed: 6, frames: 12)
        var lines = String(decoding: TraceEncoder.encode(trace), as: UTF8.self).split(separator: "\n").map(String.init)
        let frameLines = lines.indices.filter { lines[$0].contains("\"type\":\"frame\"") && lines[$0].contains("\"lm\":[") }
        XCTAssertGreaterThanOrEqual(frameLines.count, 6)
        lines[frameLines[1]] = String(lines[frameLines[1]].prefix(lines[frameLines[1]].count / 2))                          // cut in the middle of the file
        lines[frameLines[3]] = lines[frameLines[3]].replacingOccurrences(of: "\"lm\":[", with: "\"lm\":[1,")    // wrong landmark count
        lines[frameLines[5]] = "{\"type\":\"frame\",\"t\":\"soon\"}"
        let read = try TraceReader.read(data: Data((lines.joined(separator: "\n") + "\n").utf8))
        XCTAssertEqual(read.malformedLines, 3)
        XCTAssertFalse(read.truncatedTail)
        XCTAssertEqual(read.trace.entries.filter(\.isReadable).count, trace.entries.count - 3)
        // Each damaged line is kept as a gap, at its 1-based line number (the header is line 1, frame lines follow in order).
        XCTAssertEqual(read.trace.damagedLines, [frameLines[1], frameLines[3], frameLines[5]].map { $0 + 1 })
    }

    func testATruncatedLastLineAtEveryByteIsToleratedAndNeverThrows() throws {
        let trace = TraceFixture.trace(frames: 4) { _ in [Rig.hand()] }
        let full = TraceEncoder.encode(trace)
        let lastStart = full.dropLast().lastIndex(of: 0x0A)! + 1
        let kept = trace.entries.count - 1
        for cut in lastStart..<full.count - 1 {
            let read = try TraceReader.read(data: full.prefix(cut))
            XCTAssertEqual(read.trace.entries.count, kept, "cut at \(cut - lastStart)")
            XCTAssertEqual(read.truncatedTail, cut > lastStart, "cut at \(cut - lastStart)")
            XCTAssertEqual(read.malformedLines, 0)
        }
        // A last line complete but for its newline is kept.
        let noNewline = try TraceReader.read(data: full.dropLast())
        XCTAssertEqual(noNewline.trace.entries.count, trace.entries.count)
        XCTAssertFalse(noNewline.truncatedTail)
        // A file cut inside the header.
        XCTAssertThrowsError(try TraceReader.read(data: full.prefix(40)))
    }

    func testFuzzedBytesNeverCrashTheReader() throws {
        let base = TraceEncoder.encode(TraceFixture.random(seed: 7, frames: 25))
        var rng = TestRNG(state: 1234)
        var parsed = 0, rejected = 0
        let n = UInt64(base.count)
        let specials: [UInt8] = [0x7B, 0x7D, 0x5B, 0x22, 0x0A, 0x00, 0xFF]
        for round in 0..<400 {
            var bytes = [UInt8](base)
            switch round % 5 {
            case 0:
                for _ in 0..<5 { bytes[Int(rng.next() % n)] = UInt8(truncatingIfNeeded: rng.next()) }
            case 1:
                let from = Int(rng.next() % (n / 2))
                let to = Int(n / 2) + Int(rng.next() % (n / 2))
                bytes.removeSubrange(from..<to)
            case 2:
                bytes = Array(bytes.prefix(Int(rng.next() % n)))
            case 3:
                for _ in 0..<20 {
                    let at = Int(rng.next() % UInt64(bytes.count))
                    bytes.insert(specials[Int(rng.next() % 7)], at: at)
                }
            default:
                let a = Int(rng.next() % n), b = Int(rng.next() % n)
                let lo = min(a, b), hi = max(a, b)
                bytes.replaceSubrange(lo..<hi, with: Array(bytes[lo..<hi].reversed()))
            }
            do { _ = try TraceReader.read(data: Data(bytes)); parsed += 1 } catch is TraceError { rejected += 1 }
        }
        XCTAssertEqual(parsed + rejected, 400)
        XCTAssertGreaterThan(parsed, 100, "most damaged files still give their good lines")
        // Hostile but well-formed JSON.
        let hostile = [
            "{\"type\":\"frame\",\"t\":1e999,\"pose\":[]}", "{\"type\":\"frame\",\"t\":1,\"hands\":\"x\"}", "{\"type\":\"frame\",\"t\":1,\"dl\":1e300,\"pose\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16],\"hands\":[]}",
            "{\"type\":\"label\",\"t\":-1e30,\"ev\":\"pinchStart\"}", String(repeating: "[", count: 5000), "{\"type\":null}", "{}", "[]",
        ]
        let header = TraceEncoder.line(TraceFixture.header)
        for h in hostile {
            let read = try TraceReader.read(data: Data((header + "\n" + h + "\n").utf8))
            XCTAssertEqual(read.trace.entries.filter(\.isReadable).count + read.malformedLines + read.unknownLines, 1, h)
        }
    }

    // MARK: writer

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trace-test-\(UUID().uuidString).jsonl")
    }

    func testWriterStreamsAndEveryLineIsReadableWithoutClosing() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = TraceFixture.random(seed: 8, frames: 30)
        let writer = try TraceWriter(url: url, header: trace.header)
        var count = 0
        for e in trace.entries {
            try writer.append(e)
            count += 1
            // "A crash here": the file is read as it stands, the writer never closed.
            let read = try TraceReader.read(url: url)
            XCTAssertEqual(read.trace.entries.count, count)
            XCTAssertFalse(read.truncatedTail)
        }
        XCTAssertEqual(try TraceReader.read(url: url).trace, trace, "the stream (with its carried fields) reads back as the model")
        XCTAssertEqual(writer.bytesWritten, Int64(try Data(contentsOf: url).count))
        try writer.close()
        try writer.append(trace.frames[0])   // after close: ignored, no crash
        XCTAssertEqual(try TraceReader.read(url: url).trace.entries.count, trace.entries.count)
    }

    func testResumingAfterACrashMidLine() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = TraceFixture.random(seed: 9, frames: 10)
        let writer = try TraceWriter(url: url, header: trace.header)
        for e in trace.entries.prefix(6) { try writer.append(e) }
        try writer.close()
        // The app died halfway through writing the next line.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"frame\",\"t\":50".utf8))
        try handle.close()
        XCTAssertTrue(try TraceReader.read(url: url).truncatedTail)
        let again = try TraceWriter(resuming: url)
        for e in trace.entries.dropFirst(6) { try again.append(e) }
        try again.close()
        let read = try TraceReader.read(url: url)
        XCTAssertEqual(read.malformedLines, 1, "the cut-short line is one bad line, not the end of the file")
        XCTAssertEqual(read.trace.entries.filter(\.isReadable).count, trace.entries.count)
    }

    func testBytesPerMinuteStaysUnderOneMegabyteAtTwentyHertzWithTwoHands() {
        // Two hands every result, a moving camera (a worst-case pose), LiDAR depth; the recorder's lines (no fused, no truth).
        var rng = TestRNG(state: 77)
        var trace = HandTrace(header: TraceFixture.header)
        for i in 0..<1200 {   // one minute at 20 Hz
            let pose = (0..<16).map { _ in TraceFixed.quantize(rng.range(-1, 1), 4) }
            var hands: [TraceHand] = []
            for h in 0..<2 {
                // A real-sized hand (the rig's, about 400 px across) wandering in the image, with detector jitter.
                let centre = SIMD2<Float>(500 + Float(h) * 900 + rng.range(-100, 100), 700 + rng.range(-200, 200))
                let shape = TraceFixture.quantized(Rig.hand(at: centre))
                var lc: [Float] = []
                var lm: [SIMD2<Float>] = []
                for p in shape.landmarks {
                    lm.append(TraceFixed.quantize(p + SIMD2<Float>(rng.range(-2, 2), rng.range(-2, 2)), 1))
                    lc.append(TraceFixed.quantize(rng.range(0.5, 1), 2))
                }
                hands.append(TraceHand(chirality: h == 0 ? .left : .right, confidence: 0.9, landmarks: lm, confidences: lc))
            }
            let depth: [TraceHandDepth?] = hands.map { _ in TraceHandDepth(palmMedian: 0.432, thumbTip: 0.412, indexTip: 0.423) }
            trace.entries.append(.frame(TraceFrame(captureMicros: 5_000_000_000 + Int64(i) * 50_000, arrivalMicros: 5_000_000_000 + Int64(i) * 50_000 + 83_333,
                                                   cameraToWorld: pose, depthSummary: "256x192 with confidence", hands: hands, handDepth: depth)))
        }
        let bytes = TraceEncoder.encode(trace).count
        print("trace size, two hands, 20 Hz, one minute, random pose and full depth: \(bytes) bytes")
        XCTAssertLessThan(bytes, 1_000_000)
    }
}
