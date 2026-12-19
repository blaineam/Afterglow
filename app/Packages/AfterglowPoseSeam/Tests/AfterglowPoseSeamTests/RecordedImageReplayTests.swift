// A recording made the way the phone makes one with `vioTracePixels 1` (the trace lines and the
// luma beside them as PGM, reduced by LumaExport) reads back into the simulator's image replay:
// every frame finds its image, the front-end works on the recorded size, and two replays agree.
// Hermetic: a simulated run, written to a temporary folder that is removed after.
import XCTest
import AGVio
@testable import AfterglowPoseSeam
import VioSim

final class RecordedImageReplayTests: XCTestCase {
    func testAPixelRecordingReplaysThroughTheFrontEnd() throws {
        let list = Suite.scenarios(for: .vio, images: true)
        let index = try XCTUnwrap(list.firstIndex { $0.name == "img_room_standing" })
        let sim = Simulator.run(Suite.config(tracker: .vio, scenario: index, seed: 1, duration: 4, images: true))
        let renderer = try XCTUnwrap(ImageRenderer(sim))
        let c = sim.trace.header.camera

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("afterglow-seam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let trace = folder.appendingPathComponent("vio-test.jsonl")
        let images = URL(fileURLWithPath: ImageTrace.folder(forTrace: trace.path), isDirectory: true)
        XCTAssertEqual(images.lastPathComponent, "vio-test-cam0", "the recorder's folder name")
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)

        // What VIOController and VioTraceRecorder write: the reported camera, IMU and frame
        // lines without points, and each frame's luma reduced to at most the recorder's width.
        var text = VioTraceLines.header(device: "test", scenario: "phone",
                                        camera: ReportedCamera(width: c.width, height: c.height, fx: c.fx, fy: c.fy, cx: c.cx, cy: c.cy))
        var frames = 0, recorded = (width: 0, height: 0)
        for e in sim.trace.events {
            switch e {
            case .imu(let s):
                text += VioTraceLines.imu(PairedImuSample(tNs: s.t, gyro: s.gyro, accel: s.accel))
            case .frame(let f):
                let img = renderer.render(frame: frames, stamp: f.t, exposureNs: f.exposure)
                frames += 1
                let small = img.luma.withUnsafeBufferPointer {
                    LumaExport.downscale($0, width: img.width, height: img.height, stride: img.stride,
                                         factor: LumaExport.factor(width: img.width, maxWidth: 640))
                }
                recorded = (small.width, small.height)
                try Data(LumaExport.pgm(width: small.width, height: small.height, pixels: small.pixels))
                    .write(to: images.appendingPathComponent("\(f.t).pgm"))
                text += VioTraceLines.frame(tNs: f.t, exposureNs: f.exposure, points: [])
            default:
                break
            }
        }
        try text.write(to: trace, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(frames, 60)
        XCTAssertLessThanOrEqual(recorded.width, 640)

        let decoded = try VioTrace.decode(try String(contentsOf: trace, encoding: .utf8))
        func replay() throws -> (ReplayResult, ag_frontend_stats, Int) {
            var read = 0
            var last = ag_frontend_stats()
            let r = try XCTUnwrap(Replay.runImages(decoded, tracker: .vio, image: { _, f in
                guard let img = try? ImageTrace.read(folder: images.path, frame: f) else { return nil }
                read += 1
                return img
            }, observe: { _, _, t in last = t.frontEndStats }))
            return (r, last, read)
        }
        let (a, stats, read) = try replay()
        XCTAssertEqual(read, frames, "every frame found its image")
        XCTAssertEqual(a.poses.count, frames)
        XCTAssertEqual(Int(stats.images), frames)
        XCTAssertEqual(Int(stats.image_width), recorded.width, "the front-end worked on the recorded size")
        XCTAssertGreaterThan(stats.features, 20, "and found the room in it")
        let (b, _, _) = try replay()
        XCTAssertEqual(a.encoded(), b.encoded(), "replay is deterministic")
    }
}
