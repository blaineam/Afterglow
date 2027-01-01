// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// The list of what is inside a hand recording that a person chooses to send (`manifest.json`, pretty printed), and the one
/// archive that holds it. Like `RecordingManifest` it is built only from the fields below: a test lists the allowed keys. It is
/// blunt about what the files are, because landmarks are not anonymous: the shape of someone's hands and the path of their head.
public struct HandRecordingManifest: Codable, Equatable, Sendable {
    public var about: String
    public var format: String
    public var traceFormat: String
    /// The day it was recorded (yyyy-MM-dd); no time of day.
    public var recordedOn: String
    public var deviceModel: String
    public var osVersion: String
    public var appVersion: String
    /// What the person typed, if they chose to; nothing else is free text.
    public var note: String?
    public var captured: [String]
    public var notIncluded: [String]
    public var files: [RecordingManifest.File]

    public static let formatName = "afterglow-hand-recording/1"
    public static let traceFormatName = "afterglow-trace/1 (slice hands)"

    public static let allowedKeys: Set<String> = [
        "about", "format", "traceFormat", "recordedOn", "deviceModel", "osVersion", "appVersion", "note", "captured", "notIncluded",
        "files", "name", "bytes", "what",
    ]

    public static let about = "This archive is a recording of Afterglow's hand tracking, made because its owner switched recording on, "
        + "and shared only because they chose to send it. Nothing here was sent automatically. It replays on a Mac with "
        + "Tools/hand_score.sh."

    public static let capturedItems: [String] = [
        "For every detector result: where the 21 points of each hand were in the camera image, and how sure the detector was.",
        "Which hand it was taken for, how far away it was, and what the app made of it (the hands it drew and the pinches).",
        "The path your head took while recording, measured from where the session started.",
        "Which camera was used, its size and calibration numbers, how hot the phone was and how long each result took.",
        "The moments you pressed a button to say you were pinching.",
        "The phone's model identifier (for example iPhone15,2), the iOS version and the app version.",
    ]

    public static let excludedItems: [String] = [
        "Camera images, depth images and audio.",
        "Your name, Apple ID, account or any account identifier.",
        "The device serial number, UDID or advertising identifier.",
        "Where on the map you were, and Wi-Fi or network information.",
        "Anything you did not type yourself: the only free text is the optional note you may add when sending.",
    ]

    /// `day` is yyyyMMdd, as the recording's file names start; anything else becomes "unknown".
    public init(day: String, deviceModel: String, osVersion: String, appVersion: String, note: String?, files: [RecordingManifest.File]) {
        about = Self.about
        format = Self.formatName
        traceFormat = Self.traceFormatName
        recordedOn = HandRecordingArchive.isDay(day) ? "\(day.prefix(4))-\(day.dropFirst(4).prefix(2))-\(day.suffix(2))" : "unknown"
        self.deviceModel = TrackerRecordingRules.sanitizedModel(deviceModel)
        self.osVersion = TrackerRecordingRules.sanitizedVersion(osVersion)
        self.appVersion = TrackerRecordingRules.sanitizedVersion(appVersion)
        self.note = TrackerRecordingRules.sanitizedNote(note)
        captured = Self.capturedItems
        notIncluded = Self.excludedItems
        self.files = files
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }
}

/// Builds the one zip a person shares from the files of one hand recording (its parts, in order).
public enum HandRecordingArchive {
    static let top = "afterglow-hands"

    static func isDay(_ s: String) -> Bool { s.range(of: #"^[0-9]{8}$"#, options: .regularExpression) != nil }

    /// Writes `afterglow-hands-<day>-<mark>.zip` into `directory` and returns its URL. The parts are renamed (their own names
    /// carry the time of day); the mark is made from their bytes, so sending one recording again gives the same name.
    public static func build(parts: [URL], day: String, deviceModel: String, osVersion: String, appVersion: String, note: String?,
                             into directory: URL) throws -> URL {
        guard !parts.isEmpty else { throw StoredZip.Failure(message: "no such recording") }
        let fm = FileManager.default
        let named = try parts.enumerated().map { i, url -> (name: String, url: URL, bytes: Int) in
            guard let bytes = (try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue else {
                throw StoredZip.Failure(message: "a file of the recording is gone")
            }
            return (String(format: "hands-p%02d.jsonl", i + 1), url, bytes)
        }
        let manifest = HandRecordingManifest(day: day, deviceModel: deviceModel, osVersion: osVersion, appVersion: appVersion, note: note,
                                             files: named.map { .init(name: $0.name, bytes: $0.bytes, what: "Hand landmarks and head path as numbers (afterglow-trace/1).") })
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let mark = try TrackerRecordingStore.contentMark(of: parts)
        let url = directory.appendingPathComponent("afterglow-hands-\(isDay(day) ? day : "unknown")-\(mark).zip")
        try? fm.removeItem(at: url)
        let zip = try StoredZip.Writer(url: url)
        try zip.add(name: "\(top)/manifest.json", data: try manifest.encoded())
        for part in named { try zip.add(name: "\(top)/\(part.name)", file: part.url) }
        try zip.finish()
        return url
    }
}
