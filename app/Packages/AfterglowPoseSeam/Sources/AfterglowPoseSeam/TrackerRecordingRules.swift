// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// The rules of the in-app tracker recording (the opt-in debug feature of Settings > Own tracker):
/// what is captured, what never is, the disk and time caps, when a recording expires, and when one
/// may start. Pure and host-testable: the app's views and capture code only ask these questions
/// and obey, so the policy is in one place and under test.
///
/// The promise these rules encode: nothing is recorded unless the person turned the recording
/// switch on in this run; nothing leaves the phone unless the person sends it from the system
/// share sheet; camera images are a separate, second opt-in; the files are deleted by the person
/// or by the app after `expiryDays`.
public enum TrackerRecordingRules {
    // MARK: Caps (lower than the developer-only recorder's 1 GB and 3 GB)

    /// One recording stops writing at this many bytes. With images (luma, 480 wide, about 60
    /// frames a second) that is about a minute, so the time cap below usually comes first.
    public static let maxSessionBytes: Int64 = 512 << 20
    /// Older recordings are deleted, oldest first, so that the folder (with the one being
    /// started) holds at most this much.
    public static let maxFolderBytes: Int64 = 1 << 30
    /// One recording stops after this long without images (the motion data alone is small).
    public static let maxSecondsWithoutImages = 300.0
    /// One recording stops after this long with images (they are large, and show the room).
    public static let maxSecondsWithImages = 60.0
    /// A recording is deleted this many days after it was made, or after it was last shared if
    /// that is later.
    public static let expiryDays = 14
    /// Images, when opted into, are reduced to at most this width (a whole-number reduction), in
    /// luma only: no colour. Smaller than the tracker's own working size so faces and text in the
    /// room are less readable; the tracker replays from the recorded size.
    public static let imageMaxWidth = 480
    /// The optional note the person may type, at most this many characters.
    public static let noteMaxCharacters = 500
    /// A recording starts only with room for a whole one (`maxSessionBytes`) plus this much to spare,
    /// so it can never fill the phone.
    public static let freeSpaceMargin: Int64 = 256 << 20
    /// The folder name prefix of one recording.
    public static let folderPrefix = "rec-"

    // MARK: What is captured and what is not (plain language, English; the manifest carries it)

    /// What a recording holds, one line each. The app's explanation page shows the same facts
    /// (localised); a test keeps the two in step with the manifest.
    public static let capturedItems: [String] = [
        "Motion sensor readings (gyroscope and accelerometer) with their times.",
        "For every camera frame: its time and exposure.",
        "For every camera frame: the tracker's health and how many feature tracks it had, as counts only (not where they were).",
        "Which of the phone's back cameras was used (wide or ultra-wide), its reported size and calibration numbers, and how hot the phone was.",
        "How long the tracker took per frame.",
        "The phone's model identifier (for example iPhone15,2), the iOS version and the app version.",
        "Only if you separately chose it: small grayscale copies of the camera images.",
    ]

    /// What is never in a recording.
    public static let excludedItems: [String] = [
        "Your name, Apple ID, account or any account identifier.",
        "The device serial number, UDID or advertising identifier.",
        "Location of any kind, and Wi-Fi or network information.",
        "Colour: images, if included, are grayscale only.",
        "Audio.",
        "Anything you did not type yourself: the only free text is the optional note you may add when sending.",
    ]

    /// The tracker needs a few seconds to settle before a recording shows how it follows a head, so one shorter
    /// than this is kept and may be sent, and the list says that longer helps more.
    public static let shortSeconds = 10.0

    public static func isShort(seconds: Double) -> Bool { seconds < shortSeconds }

    // MARK: Decisions

    public enum StopReason: String, Codable, Sendable, CaseIterable {
        case user, sizeCap, timeCap, appStopped, failed, interrupted
    }

    /// The longest one recording runs.
    public static func maxSeconds(images: Bool) -> Double { images ? maxSecondsWithImages : maxSecondsWithoutImages }

    /// Why a recording must stop now, if it must: it holds `bytes` and has run `seconds`.
    public static func stopReason(bytes: Int64, seconds: Double, images: Bool) -> StopReason? {
        if bytes >= maxSessionBytes { return .sizeCap }
        if seconds >= maxSeconds(images: images) { return .timeCap }
        return nil
    }

    /// Whether the phone has room to start a recording, given the free bytes it reports (nil when it
    /// cannot say: then the recording does not start, the safe answer).
    public static func hasRoom(availableBytes: Int64?) -> Bool {
        guard let availableBytes else { return false }
        return availableBytes >= maxSessionBytes + freeSpaceMargin
    }

    /// The recording switch at launch. A launch option is a developer's tool: honoured only in a
    /// developer (debug) build, so a release build never starts a recording from a launch
    /// option alone. Without it the switch always starts off, and is not saved.
    public static func initialSwitch(launchOption: Bool, developerBuild: Bool) -> Bool { launchOption && developerBuild }

    /// A recording runs only while the own tracker is the pose source and the person's switch is on.
    public static func shouldRecord(switchOn: Bool, ownTrackerRunning: Bool) -> Bool { switchOn && ownTrackerRunning }

    /// Images are recorded only when the recording is on and the separate images switch is on too.
    public static func imagesRecorded(recording: Bool, imagesSwitchOn: Bool) -> Bool { recording && imagesSwitchOn }

    /// When a recording expires, seconds since 1970: `expiryDays` after it was made or last shared.
    public static func expiry(createdAt: Double, sentAt: Double?) -> Double {
        max(createdAt, sentAt ?? 0) + Double(expiryDays) * 86_400
    }

    public static func isExpired(createdAt: Double, sentAt: Double?, now: Double) -> Bool {
        now >= expiry(createdAt: createdAt, sentAt: sentAt)
    }

    /// Which recordings to delete, oldest first, so that what is left holds at most `limit` bytes.
    /// `entries` oldest first.
    public static func planTrim(entries: [(id: String, bytes: Int64)], keepUnder limit: Int64) -> [String] {
        var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        var out: [String] = []
        for e in entries where total > limit {
            out.append(e.id)
            total -= e.bytes
        }
        return out
    }

    /// The note as it may go into a manifest: control characters removed, whitespace trimmed,
    /// cut to `noteMaxCharacters`; nil when nothing is left.
    public static func sanitizedNote(_ text: String?) -> String? {
        guard let text else { return nil }
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { s in
            s == "\n" || !(s.properties.generalCategory == .control || s.properties.generalCategory == .format
                           || s.properties.generalCategory == .lineSeparator || s.properties.generalCategory == .paragraphSeparator)
        }))
        let trimmed = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(noteMaxCharacters))
    }

    /// A phone model identifier such as "iPhone15,2", else "unknown": nothing else (a simulator's
    /// host name, a custom string) can slip into a manifest through this field.
    public static func sanitizedModel(_ s: String) -> String {
        s.range(of: #"^(iPhone|iPad)\d{1,3},\d{1,2}$"#, options: .regularExpression) != nil ? s : "unknown"
    }

    /// The camera's name as the tracker gives it ("wide", "ultra-wide"), else nil.
    public static func sanitizedCamera(_ s: String?) -> String? {
        s.flatMap { TrackerCamera(rawValue: $0) }?.rawValue
    }

    /// A dotted version such as "26.1" or "1.0.4 (7)", else "unknown".
    public static func sanitizedVersion(_ s: String) -> String {
        s.range(of: #"^[0-9A-Za-z.() _-]{1,24}$"#, options: .regularExpression) != nil ? s : "unknown"
    }
}
