// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import XCTest
@testable import AfterglowPoseSeam

final class TrackerRecordingStoreTests: XCTestCase {
    private var root: URL!
    private var store: TrackerRecordingStore!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)   // 2027-01-15

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("afterglow-store-\(UUID().uuidString)", isDirectory: true)
        store = TrackerRecordingStore(root: root, availableBytes: { 1 << 40 })
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private let camera = ReportedCamera(width: 640, height: 480, fx: 500, fy: 500, cx: 320, cy: 240)

    /// Records a tiny session the way the app does: store.create, writer, finish.
    @discardableResult
    private func record(at date: Date, images: Bool, frames: Int = 30) throws -> RecordingMeta {
        let made = try store.create(now: date, imagesIncluded: images, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0.4 (7)")
        let w = TrackerRecordingWriter(folder: made.folder, images: images, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: camera)
        for i in 0..<frames {
            let t = Int64(1_000_000_000 + i * 16_666_667)
            w.imu(PairedImuSample(tNs: t - 1_000, gyro: SIMD3(0.01, 0, 0), accel: SIMD3(0, 9.8, 0)))
            w.frame(tNs: t, exposureNs: 8_000_000)
            w.health(tNs: t, health: "good", features: 90, tracked: 80, shownDoF: 6)
            if images { w.luma(tNs: t, width: 8, height: 6, bytes: [UInt8](repeating: UInt8(i), count: 48)) }
        }
        defer { store.setActive(nil) }   // the app does this when the recording ends
        return w.finish(reason: .user)
    }

    func testARecordingWithoutImagesHasNoImageFolderAndAnAccurateMeta() throws {
        let m = try record(at: t0, images: false)
        XCTAssertFalse(m.imagesIncluded)
        XCTAssertEqual(m.frames, 30)
        XCTAssertEqual(m.imuSamples, 30)
        XCTAssertEqual(m.imageCount, 0)
        XCTAssertEqual(m.stoppedBecause, "user")
        XCTAssertEqual(m.deviceModel, "iPhone15,2")
        let folder = try XCTUnwrap(store.folder(for: m.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("trace-cam0").path))
        XCTAssertEqual(store.meta(for: m.id), m)
        XCTAssertEqual(store.list().first?.imagesIncluded, false)
    }

    func testListDeleteAndDeleteAll() throws {
        let a = try record(at: t0, images: false), b = try record(at: t0.addingTimeInterval(60), images: true)
        let list = store.list()
        XCTAssertEqual(list.map(\.id), [b.id, a.id], "newest first")
        XCTAssertEqual(list.first?.imagesIncluded, true)
        XCTAssertGreaterThan(list.first?.bytes ?? 0, list.last?.bytes ?? .max, "images make it bigger")
        XCTAssertEqual(list.first?.durationSeconds ?? 0, 29 * 0.016666667, accuracy: 0.001)
        XCTAssertTrue(store.delete(id: a.id))
        XCTAssertEqual(store.list().map(\.id), [b.id])
        XCTAssertFalse(store.delete(id: "../etc"), "an id is a folder name, never a path")
        XCTAssertFalse(store.delete(id: a.id), "already gone")
        _ = try record(at: t0.addingTimeInterval(120), images: false)
        XCTAssertEqual(store.deleteAll(), 2)
        XCTAssertTrue(store.list().isEmpty)
    }

    func testExpiryDeletesAfterFourteenDaysUnlessRecentlyShared() throws {
        let old = try record(at: t0, images: false)
        let shared = try record(at: t0.addingTimeInterval(1), images: false)
        store.markShared(id: shared.id, now: t0.addingTimeInterval(10 * 86_400))
        let early = t0.addingTimeInterval(13 * 86_400)
        XCTAssertEqual(store.purgeExpired(now: early), [])
        let later = t0.addingTimeInterval(15 * 86_400)
        XCTAssertEqual(store.purgeExpired(now: later), [old.id])
        XCTAssertEqual(store.list().map(\.id), [shared.id], "shared 5 days ago: kept")
        XCTAssertEqual(store.purgeExpired(now: t0.addingTimeInterval(25 * 86_400)), [shared.id])
    }

    func testStartingANewRecordingPurgesTheExpiredOnes() throws {
        _ = try record(at: t0, images: false)
        let fresh = try record(at: t0.addingTimeInterval(20 * 86_400), images: false)
        XCTAssertEqual(store.list().map(\.id), [fresh.id])
    }

    func testTrimDropsTheOldestFirst() throws {
        let a = try record(at: t0, images: true), b = try record(at: t0.addingTimeInterval(60), images: true), c = try record(at: t0.addingTimeInterval(120), images: true)
        let sizes = store.list().map(\.bytes)
        XCTAssertEqual(store.trim(keepUnder: sizes.reduce(0, +)), [])
        XCTAssertEqual(store.trim(keepUnder: sizes[0] + sizes[1]), [a.id])
        XCTAssertEqual(store.list().map(\.id), [c.id, b.id])
        XCTAssertEqual(store.trim(keepUnder: 0).count, 2)
    }

    func testAKilledRecordingIsStillListedAndDeletable() throws {
        let made = try store.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        try? FileManager.default.removeItem(at: made.folder.appendingPathComponent("meta.json"))
        store.setActive(nil)   // the app is gone: nothing is writing
        let s = try XCTUnwrap(store.list().first)
        XCTAssertEqual(s.createdAt, t0.timeIntervalSince1970, accuracy: 1, "dated from its name")
        XCTAssertEqual(store.purgeExpired(now: t0.addingTimeInterval(15 * 86_400)), [made.meta.id])
    }

    func testTheRecordingsFolderIsExcludedFromBackup() throws {
        _ = try record(at: t0, images: false)
        let v = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(v.isExcludedFromBackup, true)
    }

    func testTheFolderNeverGrowsPastItsCapWhenStartingOne() throws {
        // A cap check without writing a gigabyte: the plan the store follows is the rules' plan.
        let list: [(id: String, bytes: Int64)] = [("a", 400 << 20), ("b", 400 << 20), ("c", 200 << 20)]
        let cut = TrackerRecordingRules.planTrim(entries: list, keepUnder: TrackerRecordingRules.maxFolderBytes - TrackerRecordingRules.maxSessionBytes)
        XCTAssertEqual(cut, ["a", "b"], "room is made for one full-size recording")
    }

    // MARK: Manifest and archive

    func testTheManifestHasOnlyAllowedKeysAndNothingIdentifying() throws {
        let m = try record(at: t0, images: true)
        let manifest = try store.manifest(for: m.id, note: "drifts left\u{0007} when I walk")
        let data = try manifest.encoded()
        let text = String(decoding: data, as: UTF8.self)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        func keys(_ x: Any) -> Set<String> {
            if let d = x as? [String: Any] { return Set(d.keys).union(d.values.flatMap { keys($0) }) }
            if let a = x as? [Any] { return Set(a.flatMap { keys($0) }) }
            return []
        }
        XCTAssertTrue(keys(json).isSubset(of: RecordingManifest.allowedKeys), "unexpected: \(keys(json).subtracting(RecordingManifest.allowedKeys))")
        XCTAssertEqual(json["recordedOn"] as? String, "2027-01-15", "a day, no time")
        XCTAssertEqual(json["deviceModel"] as? String, "iPhone15,2")
        XCTAssertEqual(json["note"] as? String, "drifts left when I walk")
        XCTAssertEqual(json["imagesIncluded"] as? Bool, true)
        XCTAssertEqual(json["imageWidth"] as? Int, 8)
        XCTAssertEqual(json["imageCount"] as? Int, 30)
        // Nothing of this machine: no user or host name, no path, no id of a person or device.
        for needle in [NSUserName(), ProcessInfo.processInfo.hostName, NSHomeDirectory(), root.path, "@"] where !needle.isEmpty {
            XCTAssertFalse(text.contains(needle), "manifest must not contain \(needle)")
        }
        XCTAssertTrue(text.contains("\n"), "pretty printed: a person can read it")
        XCTAssertNil(try store.manifest(for: m.id, note: nil).note)
    }

    func testTheManifestListsTheRealFilesAndTheImageFolderOnlyWithImages() throws {
        let plain = try record(at: t0, images: false), withImages = try record(at: t0.addingTimeInterval(60), images: true)
        let a = try store.manifest(for: plain.id, note: nil), b = try store.manifest(for: withImages.id, note: nil)
        XCTAssertEqual(a.files.map(\.name), ["trace.jsonl", "health.jsonl"])
        XCTAssertFalse(a.imagesIncluded)
        XCTAssertNil(a.imageWidth)
        XCTAssertEqual(b.files.count, 3)
        XCTAssertTrue(b.files.last?.name.hasPrefix("trace-cam0/") ?? false)
        XCTAssertTrue(a.files.allSatisfy { $0.bytes > 0 })
    }

    func testTheArchiveHoldsTheManifestTheTraceAndImagesOnlyWhenIncluded() throws {
        let plain = try record(at: t0, images: false), withImages = try record(at: t0.addingTimeInterval(60), images: true)
        let out = root.appendingPathComponent("share", isDirectory: true)
        let zipA = try store.buildArchive(id: plain.id, note: nil, into: out)
        let zipB = try store.buildArchive(id: withImages.id, note: nil, into: out.appendingPathComponent("b"))
        XCTAssertNotNil(zipA.lastPathComponent.range(of: #"^afterglow-recording-20270115-[0-9a-f]{8}\.zip$"#, options: .regularExpression), zipA.lastPathComponent)
        let namesA = try StoredZip.entries(of: Data(contentsOf: zipA)).map(\.name)
        XCTAssertEqual(namesA, ["afterglow-recording/manifest.json", "afterglow-recording/trace.jsonl", "afterglow-recording/health.jsonl"])
        let namesB = try StoredZip.entries(of: Data(contentsOf: zipB)).map(\.name)
        XCTAssertEqual(namesB.filter { $0.contains("trace-cam0/") }.count, 30)
        XCTAssertTrue(namesB.allSatisfy { !$0.contains("meta.json") }, "the phone's own bookkeeping stays home")
        XCTAssertNil(store.thumbnail(id: plain.id))
        let thumb = try XCTUnwrap(store.thumbnail(id: withImages.id))
        XCTAssertEqual(thumb.width * thumb.height, thumb.pixels.count)
    }

    /// One recording reached the developer three times under three names, with nothing to say it was the same one.
    func testSendingOneRecordingAgainGivesTheSameNameAndTheSameBytes() throws {
        let one = try record(at: t0, images: false)
        let a = try store.buildArchive(id: one.id, note: nil, into: root.appendingPathComponent("a")), b = try store.buildArchive(id: one.id, note: nil, into: root.appendingPathComponent("b"))
        XCTAssertEqual(a.lastPathComponent, b.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: a), try Data(contentsOf: b))
        store.markShared(id: one.id, now: t0.addingTimeInterval(30))
        XCTAssertEqual(store.list().first?.sentAt, t0.addingTimeInterval(30).timeIntervalSince1970, "what the list shows as sent")
        XCTAssertEqual(try store.buildArchive(id: one.id, note: "again", into: root.appendingPathComponent("c")).lastPathComponent, a.lastPathComponent, "a note does not make it another recording")
    }

    func testTwoRecordingsGetTwoNames() throws {
        let one = try record(at: t0, images: false)
        let made = try store.create(now: t0.addingTimeInterval(60), imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        let w = TrackerRecordingWriter(folder: made.folder, images: false, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: camera)
        w.frame(tNs: 7_000_000_000, exposureNs: 1)
        w.finish(reason: .user)
        store.setActive(nil)
        XCTAssertNotEqual(try store.buildArchive(id: one.id, note: nil, into: root.appendingPathComponent("a")).lastPathComponent,
                          try store.buildArchive(id: made.meta.id, note: nil, into: root.appendingPathComponent("a")).lastPathComponent)
    }

    /// A received recording could not be told apart by lens: the calibration said one thing and the rule for choosing a camera another.
    func testTheManifestNamesTheCameraAndNothingButACamera() throws {
        for (i, (given, want)) in ([("ultra-wide", "ultra-wide"), ("wide", "wide"), ("none", nil), ("someone's phone", nil)] as [(String, String?)]).enumerated() {
            let made = try store.create(now: t0.addingTimeInterval(Double(i)), imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0", camera: given)
            store.setActive(nil)
            XCTAssertEqual(try store.manifest(for: made.meta.id, note: nil).camera, want, given)
        }
        // A recording made by a version that did not keep it still opens.
        let old = Data(#"{"id":"rec-20270115-080000","createdAt":1,"durationSeconds":1,"imagesIncluded":false,"imageCount":0,"frames":1,"imuSamples":1,"stoppedBecause":"user","deviceModel":"iPhone15,2","osVersion":"26.1","appVersion":"1.0"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(RecordingMeta.self, from: old).camera)
    }

    func testAnIdThatIsNotAFolderNameBuildsNothing() throws {
        XCTAssertThrowsError(try store.buildArchive(id: "../../x", note: nil, into: root))
        XCTAssertNil(store.folder(for: "rec-1"))
    }

    func testTheWriterStopsAtItsTimeCapAndSaysSo() throws {
        let made = try store.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        let w = TrackerRecordingWriter(folder: made.folder, images: false, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: camera)
        w.frame(tNs: 1_000_000_000, exposureNs: 1)
        XCTAssertNil(w.status.mustStop)
        w.frame(tNs: 1_000_000_000 + Int64(TrackerRecordingRules.maxSecondsWithoutImages * 1e9), exposureNs: 1)
        XCTAssertEqual(w.status.mustStop, .timeCap)
        let meta = w.finish(reason: .user)
        XCTAssertEqual(meta.stoppedBecause, "timeCap", "the cap, not the user, is the recorded reason")
    }

    func testNothingIsWrittenBeforeBeginOrAfterFinish() throws {
        let made = try store.create(now: t0, imagesIncluded: true, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        let w = TrackerRecordingWriter(folder: made.folder, images: true, meta: made.meta)
        w.imu(PairedImuSample(tNs: 1, gyro: .zero, accel: .zero))
        w.frame(tNs: 2, exposureNs: 1)
        w.luma(tNs: 2, width: 2, height: 2, bytes: [0, 0, 0, 0])
        XCTAssertEqual(w.status.frames, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.folder.appendingPathComponent("trace.jsonl").path), "no file until a frame opens it")
        w.begin(device: "iPhone15,2", camera: camera)
        w.finish(reason: .user)
        w.frame(tNs: 3, exposureNs: 1)
        XCTAssertEqual(w.status.frames, 0)
    }

    func testImagesAreNeverWrittenWhenNotOptedInEvenIfOffered() throws {
        let made = try store.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        let w = TrackerRecordingWriter(folder: made.folder, images: false, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: camera)
        w.frame(tNs: 1, exposureNs: 1)
        w.luma(tNs: 1, width: 2, height: 2, bytes: [1, 2, 3, 4])
        w.finish(reason: .user)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.folder.appendingPathComponent("trace-cam0").path))
        XCTAssertEqual(w.status.imageFiles, 0)
    }

    // MARK: Repairs after review

    func testTheRunningRecordingCannotBeDeletedTrimmedOrArchived() throws {
        let old = try record(at: t0, images: false)
        let made = try store.create(now: t0.addingTimeInterval(60), imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        XCTAssertEqual(store.activeID, made.meta.id)
        let running = try XCTUnwrap(store.list().first { $0.id == made.meta.id })
        XCTAssertTrue(running.isRecording)
        XCTAssertFalse(running.incomplete, "a running recording is not an unfinished one")
        XCTAssertFalse(store.delete(id: made.meta.id))
        XCTAssertEqual(store.deleteAll(), 1, "only the finished one goes")
        XCTAssertTrue(store.trim(keepUnder: 0).isEmpty)
        XCTAssertNotNil(store.folder(for: made.meta.id).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil })
        XCTAssertThrowsError(try store.manifest(for: made.meta.id, note: nil))
        XCTAssertNil(store.meta(for: old.id), "the finished one was deleted")
        store.setActive(nil)
        XCTAssertTrue(store.delete(id: made.meta.id), "once it ends it is an ordinary recording")
    }

    func testARecordingDoesNotStartWithoutRoomForAWholeOne() throws {
        let tight = TrackerRecordingStore(root: root, availableBytes: { TrackerRecordingRules.maxSessionBytes })
        XCTAssertThrowsError(try tight.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")) {
            XCTAssertEqual($0 as? TrackerRecordingStore.StoreError, .notEnoughSpace)
        }
        XCTAssertNil(tight.activeID)
        XCTAssertTrue(tight.list().isEmpty, "nothing was created")
        let unknown = TrackerRecordingStore(root: root, availableBytes: { nil })
        XCTAssertThrowsError(try unknown.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0"), "unknown room is not room")
        XCTAssertFalse(TrackerRecordingRules.hasRoom(availableBytes: nil))
        XCTAssertTrue(TrackerRecordingRules.hasRoom(availableBytes: TrackerRecordingRules.maxSessionBytes + TrackerRecordingRules.freeSpaceMargin))
    }

    func testARecordingTheAppNeverClosedIsListedAndArchivedHonestly() throws {
        let made = try store.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        store.setActive(nil)   // the app was killed: nothing is writing any more
        var trace = VioTraceLines.header(device: "iPhone15,2", scenario: "phone", camera: camera)
        for i in 0..<5 {
            let t = Int64(1_000_000_000 + i * 500_000_000)
            trace += VioTraceLines.imu(PairedImuSample(tNs: t - 1_000, gyro: .zero, accel: SIMD3(0, 9.8, 0)))
            trace += VioTraceLines.frame(tNs: t, exposureNs: 1, points: [])
        }
        try Data(trace.utf8).write(to: made.folder.appendingPathComponent("trace.jsonl"))
        let row = try XCTUnwrap(store.list().first)
        XCTAssertTrue(row.incomplete)
        XCTAssertFalse(row.isRecording)
        XCTAssertEqual(row.durationSeconds, 2.0, accuracy: 1e-6, "counted from the trace, not the empty meta")
        let manifest = try store.manifest(for: made.meta.id, note: nil)
        XCTAssertEqual(manifest.frames, 5)
        XCTAssertEqual(manifest.imuSamples, 5)
        XCTAssertEqual(manifest.stoppedBecause, "interrupted")
        let zip = try store.buildArchive(id: made.meta.id, note: nil, into: root.appendingPathComponent("out"))
        XCTAssertGreaterThan((try FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)?.intValue ?? 0, 0)
    }

    func testTheTimeCapAlsoEndsARecordingWhoseFramesStopped() throws {
        let made = try store.create(now: t0, imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        let w = TrackerRecordingWriter(folder: made.folder, images: false, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: camera)
        w.frame(tNs: 1_000_000_000, exposureNs: 1)
        XCTAssertNil(w.status.mustStop)
        w.imu(PairedImuSample(tNs: 1_000_000_000 + Int64(TrackerRecordingRules.maxSecondsWithoutImages * 1e9) + 1, gyro: .zero, accel: .zero))
        XCTAssertEqual(w.status.mustStop, .timeCap, "IMU lines alone are enough to notice the time")
        w.finish(reason: .user)
    }

    func testAWriteThatCannotReachTheDiskEndsTheRecordingAsFailed() throws {
        let made = try store.create(now: t0, imagesIncluded: true, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        let w = TrackerRecordingWriter(folder: made.folder, images: true, meta: made.meta)
        w.begin(device: "iPhone15,2", camera: camera)
        w.frame(tNs: 1, exposureNs: 1)
        try FileManager.default.removeItem(at: made.folder.appendingPathComponent("trace-cam0"))   // the place for images is gone
        w.luma(tNs: 1, width: 2, height: 2, bytes: [1, 2, 3, 4])
        let meta = w.finish(reason: .user)   // waits for the writer queue
        XCTAssertTrue(w.status.failed)
        XCTAssertEqual(w.status.mustStop, .failed)
        XCTAssertEqual(meta.stoppedBecause, "failed")
    }
}
