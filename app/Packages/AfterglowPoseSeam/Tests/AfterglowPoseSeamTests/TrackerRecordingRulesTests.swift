// SPDX-License-Identifier: AGPL-3.0-or-later
import XCTest
@testable import AfterglowPoseSeam

final class TrackerRecordingRulesTests: XCTestCase {
    typealias R = TrackerRecordingRules

    func testCapsAreLowerThanTheDeveloperRecorderAndStopAtTheRightMoment() {
        XCTAssertLessThan(R.maxSessionBytes, 1 << 30, "below the developer recorder's 1 GB")
        XCTAssertLessThan(R.maxFolderBytes, 3 << 30, "below the developer recorder's 3 GB")
        XCTAssertGreaterThanOrEqual(R.maxFolderBytes, 2 * R.maxSessionBytes, "room for two recordings")
        XCTAssertNil(R.stopReason(bytes: 1_000, seconds: 10, images: false))
        XCTAssertEqual(R.stopReason(bytes: R.maxSessionBytes, seconds: 1, images: false), .sizeCap)
        XCTAssertEqual(R.stopReason(bytes: 0, seconds: R.maxSecondsWithoutImages, images: false), .timeCap)
        XCTAssertNil(R.stopReason(bytes: 0, seconds: R.maxSecondsWithImages + 1, images: false), "images shorten the limit only when on")
        XCTAssertEqual(R.stopReason(bytes: 0, seconds: R.maxSecondsWithImages, images: true), .timeCap)
        XCTAssertLessThan(R.maxSecondsWithImages, R.maxSecondsWithoutImages)
    }

    func testARecordingNeverStartsFromALaunchOptionInARelease() {
        XCTAssertFalse(R.initialSwitch(launchOption: true, developerBuild: false), "release: a launch option alone does nothing")
        XCTAssertTrue(R.initialSwitch(launchOption: true, developerBuild: true), "a developer build may use it")
        XCTAssertFalse(R.initialSwitch(launchOption: false, developerBuild: true), "and without it, off")
        XCTAssertFalse(R.initialSwitch(launchOption: false, developerBuild: false))
    }

    func testRecordsNothingWhenTheSwitchIsOffOrTheOwnTrackerIsNotRunning() {
        XCTAssertFalse(R.shouldRecord(switchOn: false, ownTrackerRunning: true))
        XCTAssertFalse(R.shouldRecord(switchOn: true, ownTrackerRunning: false))
        XCTAssertTrue(R.shouldRecord(switchOn: true, ownTrackerRunning: true))
    }

    func testImagesAreASeparateSecondOptIn() {
        XCTAssertFalse(R.imagesRecorded(recording: true, imagesSwitchOn: false), "recording alone records no images")
        XCTAssertFalse(R.imagesRecorded(recording: false, imagesSwitchOn: true), "the images switch alone records nothing")
        XCTAssertTrue(R.imagesRecorded(recording: true, imagesSwitchOn: true))
        XCTAssertLessThanOrEqual(R.imageMaxWidth, 640, "never larger than the developer recorder's reduced size")
    }

    func testExpiryIsFourteenDaysFromTheLaterOfMadeAndShared() {
        let day = 86_400.0, made = 1_000_000.0
        XCTAssertEqual(R.expiryDays, 14)
        XCTAssertFalse(R.isExpired(createdAt: made, sentAt: nil, now: made + 13.99 * day))
        XCTAssertTrue(R.isExpired(createdAt: made, sentAt: nil, now: made + 14 * day))
        XCTAssertFalse(R.isExpired(createdAt: made, sentAt: made + 10 * day, now: made + 20 * day), "shared recently: kept")
        XCTAssertTrue(R.isExpired(createdAt: made, sentAt: made + 10 * day, now: made + 24 * day))
    }

    func testTrimPlanDeletesOldestFirstUntilItFits() {
        let entries: [(id: String, bytes: Int64)] = [("a", 400), ("b", 300), ("c", 200), ("d", 100)]
        XCTAssertEqual(R.planTrim(entries: entries, keepUnder: 1_000), [])
        XCTAssertEqual(R.planTrim(entries: entries, keepUnder: 600), ["a"])
        XCTAssertEqual(R.planTrim(entries: entries, keepUnder: 250), ["a", "b", "c"])
        XCTAssertEqual(R.planTrim(entries: entries, keepUnder: 0), ["a", "b", "c", "d"])
    }

    func testNoteIsCleanedAndCut() {
        XCTAssertNil(R.sanitizedNote(nil))
        XCTAssertNil(R.sanitizedNote("  \n\t "))
        XCTAssertEqual(R.sanitizedNote("  drifts when I turn \u{0007}left \u{200B}"), "drifts when I turn left")
        XCTAssertEqual(R.sanitizedNote(String(repeating: "x", count: 900))?.count, R.noteMaxCharacters)
    }

    func testOnlyAPhoneModelOrAVersionGetsThrough() {
        XCTAssertEqual(R.sanitizedModel("iPhone15,2"), "iPhone15,2")
        XCTAssertEqual(R.sanitizedModel("Blaines-MacBook.local"), "unknown")
        XCTAssertEqual(R.sanitizedModel("arm64"), "unknown")
        XCTAssertEqual(R.sanitizedVersion("26.1"), "26.1")
        XCTAssertEqual(R.sanitizedVersion("1.0.4 (7)"), "1.0.4 (7)")
        XCTAssertEqual(R.sanitizedVersion("a@b.com\nx"), "unknown")
    }

    func testTheStatedExclusionsCoverWhatThePrivacyPromiseSays() {
        let text = R.excludedItems.joined(separator: " ").lowercased()
        for word in ["name", "apple id", "serial", "udid", "advertising", "location", "wi-fi", "audio", "grayscale"] {
            XCTAssertTrue(text.contains(word), "excluded list mentions \(word)")
        }
        let captured = R.capturedItems.joined(separator: " ").lowercased()
        for word in ["gyroscope", "health", "model", "ios version", "app version", "grayscale"] {
            XCTAssertTrue(captured.contains(word), "captured list mentions \(word)")
        }
    }

    func testAShortRecordingIsAllowedAndSaidToBeShort() {
        XCTAssertTrue(R.isShort(seconds: 2.7))
        XCTAssertTrue(R.isShort(seconds: 9.9))
        XCTAssertFalse(R.isShort(seconds: 10))
        XCTAssertLessThan(R.shortSeconds, R.maxSecondsWithImages)
    }

    func testDeveloperAddressIsConfiguredAndThePlainShareSheetIsTheFallbackWithoutOne() {
        XCTAssertEqual(DeveloperContact.address, "apps@wemiller.com", "the one place the address is set")
        XCTAssertNotNil(DeveloperContact.resolved(), "the configured address has the shape of one")
        XCTAssertTrue(DeveloperContact.offer(archiveBytes: 1_000).sendToDeveloper)
        let none = DeveloperContact.offer(archiveBytes: 1_000, address: nil)
        XCTAssertFalse(none.sendToDeveloper)
        XCTAssertFalse(none.composeWithAttachment)
        XCTAssertNil(DeveloperContact.resolved(nil))
        XCTAssertNil(DeveloperContact.resolved("not an address"))
        XCTAssertNil(DeveloperContact.resolved("a@b"))
        XCTAssertNil(DeveloperContact.resolved("@example.org"))
        XCTAssertEqual(DeveloperContact.resolved("dev@example.org"), "dev@example.org")
        let some = DeveloperContact.offer(archiveBytes: 1_000, address: "dev@example.org")
        XCTAssertTrue(some.sendToDeveloper)
        XCTAssertTrue(some.composeWithAttachment)
        let big = DeveloperContact.offer(archiveBytes: DeveloperContact.mailAttachmentLimitBytes + 1, address: "dev@example.org")
        XCTAssertTrue(big.sendToDeveloper)
        XCTAssertFalse(big.composeWithAttachment, "too big to attach: the share sheet carries it")
    }

    func testTheTrackerStatusPillIsHiddenUnlessAskedForWhileTheOwnTrackerRuns() {
        XCTAssertFalse(TrackerStatusSetting.visible(ownTrackerRunning: true, showStatus: false), "hidden by default")
        XCTAssertFalse(TrackerStatusSetting.visible(ownTrackerRunning: false, showStatus: true), "never for ARKit")
        XCTAssertTrue(TrackerStatusSetting.visible(ownTrackerRunning: true, showStatus: true))
        XCTAssertTrue(TrackerStatusSetting.rowVisible(ownTrackerOn: true))
        XCTAssertFalse(TrackerStatusSetting.rowVisible(ownTrackerOn: false), "the row exists only while the own tracker is on")
        let suite = "seam-status-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        XCTAssertFalse(TrackerStatusSetting.read(defaults: d), "off by default")
        TrackerStatusSetting.write(true, defaults: d)
        XCTAssertTrue(TrackerStatusSetting.read(defaults: d))
        XCTAssertEqual(TrackerStatusSetting.key, "setting.showTrackerStatus")
    }
}
