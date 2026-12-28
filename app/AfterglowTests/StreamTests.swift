import AfterglowStream
import CoreImage
import Metal
import XCTest
@testable import Afterglow

@MainActor
final class StreamTests: XCTestCase {
    private let link = "afterglow-pc:1/" + String(repeating: "ab", count: 32) + "/" + String(repeating: "cd", count: 16) + "/192.168.1.5:47811"

    func testStartAndSelectHeldForASecondHandTheControllerOverOnce() {
        var s = PadSwitch()
        var pad = PadState()
        pad.buttons = [.start, .back, .a]
        XCTAssertFalse(s.held(pad, at: 0))
        XCTAssertFalse(s.held(pad, at: 0.9))
        XCTAssertTrue(s.held(pad, at: 1.0))
        XCTAssertFalse(s.held(pad, at: 5), "once for each hold")
        pad.buttons = [.start]
        XCTAssertFalse(s.held(pad, at: 6))
        pad.buttons = [.start, .back]
        XCTAssertFalse(s.held(pad, at: 7))
        XCTAssertTrue(s.held(pad, at: 8.1))
    }

    func testSticksAndTriggersKeepTheirRange() {
        XCTAssertEqual(PadState.stick(1), 32767)
        XCTAssertEqual(PadState.stick(-1), -32767)
        XCTAssertEqual(PadState.stick(.nan), 0)
        XCTAssertEqual(PadState.trigger(2), 255)
    }

    func testComputersAreKeptNewestFirstAndOnce() {
        var s = ComputerStore(privateKey: Data(repeating: 1, count: 32))
        let a = Computer(key: Data([1]), name: "A", addresses: ["1.1.1.1:1"]), b = Computer(key: Data([2]), name: "B", addresses: [])
        s.remember(a)
        s.remember(b)
        s.remember(Computer(key: Data([1]), name: "A", addresses: ["2.2.2.2:2"]))
        XCTAssertEqual(s.computers.map(\.name), ["A", "B"])
        XCTAssertEqual(s.computers[0].addresses, ["2.2.2.2:2"])
        s.forget(a)
        XCTAssertEqual(s.computers, [b])
        XCTAssertNotNil(s.key)
    }

    /// The code as a camera sees it: drawn small in a large grey picture.
    func testTheCameraReadsAComputersCode() throws {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(link.utf8), forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        let code = try XCTUnwrap(filter.outputImage).samplingNearest().transformed(by: .init(scaleX: 7, y: 7)).transformed(by: .init(translationX: 700, y: 500))
        // With the white margin the streamer draws around it.
        let paper = CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -28, dy: -28))
        let scene = code.composited(over: paper).composited(over: CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1440)))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1920, 1440, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let picture = try XCTUnwrap(buffer)
        CIContext().render(scene, to: picture)
        let read = expectation(description: "read")
        let reader = CodeReader()
        reader.offer(picture, at: 0) // not wanted yet: not looked at
        reader.start { i in
            if i.addresses == ["192.168.1.5:47811"] { read.fulfill() }
        }
        reader.offer(picture, at: 1)
        if XCTWaiter().wait(for: [read], timeout: 20) != .completed { XCTFail("Not read; Vision said \(reader.problem ?? "nothing")") }
    }

    func testTheWindowOffersPairingAndSaysWhatWentWrong() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let app = StreamApp(device: device, controllers: Controllers())
        XCTAssertEqual(app.screen, .list)
        XCTAssertTrue(app.panel.buttons.contains { $0.id == "pair" })
        app.press("pair")
        XCTAssertEqual(app.screen, .pairing)
        app.press("back")
        XCTAssertEqual(app.screen, .list)
        XCTAssertNil(app.picture())
        XCTAssertFalse(app.padsAway)
    }

    func testAComputersScreenHangsFartherAndLookedAtTheSame() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let m = WindowManager(device: device)
        let head = matrix_identity_float4x4
        let w = m.open(.computer, head: head, aspect: 16.0 / 9.0)
        let (distance, width) = (simd_length(w.pane.centre), w.pane.widthMeters)
        m.enlarge(w, by: 3, from: head)
        XCTAssertEqual(simd_length(w.pane.centre), distance * 3, accuracy: 0.01)
        XCTAssertEqual(w.pane.widthMeters, width * 3, accuracy: 0.01)
        m.press(w, id: "larger")
        XCTAssertEqual(w.pane.widthMeters, AppWindow.widths[2] * 3, accuracy: 0.01)
        m.rearrange(head: head)
        XCTAssertGreaterThan(simd_length(w.pane.centre), 4)
    }
}
