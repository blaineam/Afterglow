// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// What the app remembers about one recording on the phone (`meta.json` in its folder). It never
/// goes into the shared archive as it is: the manifest below is built from it, field by field.
public struct RecordingMeta: Codable, Equatable, Sendable {
    public var id: String
    /// Seconds since 1970 when the recording started.
    public var createdAt: Double
    public var durationSeconds: Double
    public var imagesIncluded: Bool
    public var imageCount: Int
    public var frames: Int
    public var imuSamples: Int
    public var stoppedBecause: String
    public var deviceModel: String
    public var osVersion: String
    public var appVersion: String
    /// "wide" or "ultra-wide"; nil in recordings made before this was kept.
    public var camera: String?
    /// Seconds since 1970 when the person last shared it (the share sheet completed), if ever.
    public var sentAt: Double?

    public init(id: String, createdAt: Double, durationSeconds: Double = 0, imagesIncluded: Bool, imageCount: Int = 0, frames: Int = 0,
                imuSamples: Int = 0, stoppedBecause: String = TrackerRecordingRules.StopReason.interrupted.rawValue,
                deviceModel: String, osVersion: String, appVersion: String, camera: String? = nil, sentAt: Double? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.durationSeconds = durationSeconds
        self.imagesIncluded = imagesIncluded
        self.imageCount = imageCount
        self.frames = frames
        self.imuSamples = imuSamples
        self.stoppedBecause = stoppedBecause
        self.deviceModel = TrackerRecordingRules.sanitizedModel(deviceModel)
        self.osVersion = TrackerRecordingRules.sanitizedVersion(osVersion)
        self.appVersion = TrackerRecordingRules.sanitizedVersion(appVersion)
        self.camera = TrackerRecordingRules.sanitizedCamera(camera)
        self.sentAt = sentAt
    }
}

/// The small, human-readable list of what is inside a shared archive (`manifest.json`, pretty
/// printed). The person can open it before sending. It is built only from the fields below:
/// no account, name, serial, advertising id, location or network information has a field here
/// (a test lists the allowed keys), and the day of recording is a date, not a time.
public struct RecordingManifest: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public var name: String
        public var bytes: Int
        public var what: String
    }

    public var about: String
    public var format: String
    public var traceFormat: String
    /// The day it was recorded (yyyy-MM-dd, UTC); no time of day.
    public var recordedOn: String
    public var durationSeconds: Double
    public var stoppedBecause: String
    public var imagesIncluded: Bool
    public var imageCount: Int
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var frames: Int
    public var imuSamples: Int
    public var deviceModel: String
    public var osVersion: String
    public var appVersion: String
    /// Which back camera the tracker used: "wide" or "ultra-wide".
    public var camera: String?
    /// What the person typed, if they chose to; nothing else is free text.
    public var note: String?
    public var captured: [String]
    public var notIncluded: [String]
    public var files: [File]

    public static let formatName = "afterglow-tracker-recording/1"
    public static let traceFormatName = "afterglow-trace/1 (slice vio)"

    /// Every key the manifest may ever have. A test fails if the encoded manifest has another.
    public static let allowedKeys: Set<String> = [
        "about", "format", "traceFormat", "recordedOn", "durationSeconds", "stoppedBecause", "imagesIncluded", "imageCount",
        "imageWidth", "imageHeight", "frames", "imuSamples", "deviceModel", "osVersion", "appVersion", "camera", "note", "captured",
        "notIncluded", "files", "name", "bytes", "what",
    ]

    public static let about = "This archive is a recording of Afterglow's own head tracker, made because its owner switched recording on, "
        + "and shared only because they chose to send it. Nothing here was sent automatically. It replays on a Mac with the "
        + "afterglow-trace/1 tools (vioeval replay)."

    public init(meta: RecordingMeta, files: [File], imageSize: (width: Int, height: Int)?, note: String?) {
        about = Self.about
        format = Self.formatName
        traceFormat = Self.traceFormatName
        recordedOn = Self.day(meta.createdAt)
        durationSeconds = (meta.durationSeconds * 10).rounded() / 10
        stoppedBecause = meta.stoppedBecause
        imagesIncluded = meta.imagesIncluded
        imageCount = meta.imagesIncluded ? meta.imageCount : 0
        imageWidth = meta.imagesIncluded ? imageSize?.width : nil
        imageHeight = meta.imagesIncluded ? imageSize?.height : nil
        frames = meta.frames
        imuSamples = meta.imuSamples
        deviceModel = meta.deviceModel
        osVersion = meta.osVersion
        appVersion = meta.appVersion
        camera = TrackerRecordingRules.sanitizedCamera(meta.camera)
        self.note = TrackerRecordingRules.sanitizedNote(note)
        captured = TrackerRecordingRules.capturedItems
        notIncluded = TrackerRecordingRules.excludedItems
        self.files = files
    }

    static func day(_ epoch: Double) -> String {
        let days = Int((epoch / 86_400).rounded(.down))
        // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm): no calendar or locale.
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let y = yoe + era * 400 + (m <= 2 ? 1 : 0)
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}
