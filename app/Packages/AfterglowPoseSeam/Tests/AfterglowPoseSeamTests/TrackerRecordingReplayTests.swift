// SPDX-License-Identifier: AGPL-3.0-or-later
// A user's recording, made the way the app makes one (TrackerRecordingStore + TrackerRecordingWriter,
// then the archive a person shares), unpacked the way the Mac does (the system unzip, as
// Tools/vio_replay_recording.sh does, and the package's own reader) and replayed through the
// tracker core: the same poses as replaying the trace on the phone's side of the archive.
import XCTest
import AGVio
@testable import AfterglowPoseSeam
import VioSim

final class TrackerRecordingReplayTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("afterglow-userrec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// Records a simulated 4 s run through the app's recording path; returns the archive and the frame count.
    private func recordSimulatedRun(images: Bool) throws -> (archive: URL, frames: Int, recorded: (width: Int, height: Int)) {
        let list = Suite.scenarios(for: .vio, images: true)
        let index = try XCTUnwrap(list.firstIndex { $0.name == "img_room_standing" })
        let sim = Simulator.run(Suite.config(tracker: .vio, scenario: index, seed: 1, duration: 4, images: true))
        let renderer = try XCTUnwrap(ImageRenderer(sim))
        let c = sim.trace.header.camera
        let store = TrackerRecordingStore(root: root.appendingPathComponent("recordings", isDirectory: true), availableBytes: { 1 << 40 })
        let made = try store.create(now: Date(timeIntervalSince1970: 1_800_000_000), imagesIncluded: images,
                                    deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0.4 (7)")
        let w = TrackerRecordingWriter(folder: made.folder, images: images, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: ReportedCamera(width: c.width, height: c.height, fx: c.fx, fy: c.fy, cx: c.cx, cy: c.cy))
        var frames = 0, recorded = (width: 0, height: 0)
        for e in sim.trace.events {
            switch e {
            case .imu(let s):
                w.imu(PairedImuSample(tNs: s.t, gyro: s.gyro, accel: s.accel))
            case .frame(let f):
                w.frame(tNs: f.t, exposureNs: f.exposure)
                w.health(tNs: f.t, health: "good", features: 100, tracked: 90, shownDoF: 6)
                if images {
                    let img = renderer.render(frame: frames, stamp: f.t, exposureNs: f.exposure)
                    let small = img.luma.withUnsafeBufferPointer {
                        LumaExport.downscale($0, width: img.width, height: img.height, stride: img.stride,
                                             factor: LumaExport.factor(width: img.width, maxWidth: TrackerRecordingRules.imageMaxWidth))
                    }
                    recorded = (small.width, small.height)
                    w.luma(tNs: f.t, width: small.width, height: small.height, bytes: small.pixels)
                }
                frames += 1
            default:
                break
            }
        }
        w.finish(reason: .user)
        store.setActive(nil)
        let archive = try store.buildArchive(id: made.meta.id, note: nil, into: root.appendingPathComponent("share", isDirectory: true), suffix: "test")
        // For Tools/vio_replay_recording.sh by hand: keep a copy of the archive when asked.
        if let keep = ProcessInfo.processInfo.environment["AFTERGLOW_KEEP_RECORDING_ARCHIVE"] {
            let dest = URL(fileURLWithPath: keep).appendingPathComponent(images ? "with-images.zip" : "no-images.zip")
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: archive, to: dest)
        }
        return (archive, frames, recorded)
    }

    /// Unpacks with the Mac's unzip when there is one (as the script does), else with the package's reader.
    private func unpack(_ archive: URL, to folder: URL) throws {
        let unzip = "/usr/bin/unzip"
        if FileManager.default.isExecutableFile(atPath: unzip) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: unzip)
            p.arguments = ["-q", archive.path, "-d", folder.path]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "unzip")
        } else {
            try StoredZip.extract(Data(contentsOf: archive), to: folder)
        }
    }

    func testAnArchiveWithImagesUnpacksAndReplaysThroughTheFrontEnd() throws {
        let (archive, frames, recorded) = try recordSimulatedRun(images: true)
        let out = root.appendingPathComponent("mac", isDirectory: true)
        try unpack(archive, to: out)
        let dir = out.appendingPathComponent("afterglow-recording", isDirectory: true)
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("manifest.json"))) as? [String: Any])
        XCTAssertEqual(manifest["imagesIncluded"] as? Bool, true)
        XCTAssertEqual(manifest["frames"] as? Int, frames)
        XCTAssertLessThanOrEqual(recorded.width, TrackerRecordingRules.imageMaxWidth)

        let tracePath = dir.appendingPathComponent("trace.jsonl").path
        let trace = try VioTrace.decode(try String(contentsOfFile: tracePath, encoding: .utf8))
        let images = ImageTrace.folder(forTrace: tracePath)
        XCTAssertEqual(URL(fileURLWithPath: images).lastPathComponent, "trace-cam0", "the folder vioeval replay --images looks for")
        func replay() throws -> (ReplayResult, Int) {
            var read = 0
            let r = try XCTUnwrap(Replay.runImages(trace, tracker: .vio, image: { _, f in
                guard let img = try? ImageTrace.read(folder: images, frame: f) else { return nil }
                read += 1
                return img
            }))
            return (r, read)
        }
        let (a, read) = try replay()
        XCTAssertEqual(read, frames, "every frame found its image")
        XCTAssertEqual(a.poses.count, frames)
        XCTAssertEqual(a.encoded(), try replay().0.encoded(), "replay is deterministic")
        // The health file is there, one line per frame, and is not part of the trace format.
        let health = try String(contentsOf: dir.appendingPathComponent("health.jsonl"), encoding: .utf8)
        XCTAssertEqual(health.split(separator: "\n").count, frames)
    }

    func testAnArchiveWithoutImagesReplaysFromTheMotionDataAlone() throws {
        let (archive, frames, _) = try recordSimulatedRun(images: false)
        let out = root.appendingPathComponent("mac", isDirectory: true)
        try unpack(archive, to: out)
        let dir = out.appendingPathComponent("afterglow-recording", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("trace-cam0").path))
        let manifest = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("manifest.json"))) as? [String: Any])
        XCTAssertEqual(manifest["imagesIncluded"] as? Bool, false)
        let trace = try VioTrace.decode(try String(contentsOf: dir.appendingPathComponent("trace.jsonl"), encoding: .utf8))
        let a = try XCTUnwrap(Replay.run(trace, tracker: .vio))
        XCTAssertEqual(a.poses.count, frames)
        XCTAssertEqual(a.encoded(), try XCTUnwrap(Replay.run(trace, tracker: .vio)).encoded())
        let bytes = try Data(contentsOf: archive)
        XCTAssertFalse(bytes.range(of: Data("P5\n".utf8)) != nil, "no image data anywhere in the archive")
    }
}
