import XCTest
@testable import AfterglowPlus

final class PlusStandingTests: XCTestCase {
    func testFreeHasNothingBehindTheLock() {
        for feature in PlusFeature.allCases { XCTAssertFalse(PlusStanding.free.allows(feature), "\(feature)") }
    }

    func testAPlanOrABundleOpensEverything() {
        for standing in [PlusStanding(ownPlan: true), PlusStanding(bundle: true), PlusStanding(ownPlan: true, bundle: true)] {
            XCTAssertTrue(standing.paid)
            for feature in PlusFeature.allCases { XCTAssertTrue(standing.allows(feature), "\(feature)") }
        }
    }

    func testEarlyUsersKeepWhatTheyHadAndNoMore() {
        let early = PlusStanding(early: true)
        XCTAssertFalse(early.paid)
        XCTAssertTrue(early.allows(.passcodeLock))
        XCTAssertTrue(early.allows(.filesPlayer))
        XCTAssertFalse(early.allows(.gameStreaming))
        XCTAssertFalse(early.allows(.protectedVideo))
        XCTAssertFalse(early.allows(.passcodeLock, earlyUsers: .likeEveryoneElse))
    }

    /// An unreadable source keeps its last answer; a clear no takes it away.
    func testAnUnreadableSourceChangesNothing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let paid = PlusStanding(ownPlan: true, bundle: false, early: true, paidSeen: now)
        XCTAssertEqual(paid.updated(ownPlan: nil, bundle: nil, early: nil, at: now + 86_400), paid)
        XCTAssertEqual(paid.updated(ownPlan: false, bundle: true, early: nil, at: now + 60), PlusStanding(bundle: true, early: true, paidSeen: now + 60))
        XCTAssertFalse(paid.updated(ownPlan: false, bundle: nil, early: nil, at: now).paid)
    }

    /// A purchase nobody could check for a month stops counting, and a clock set back does not keep it.
    func testAnUncheckedPurchaseLastsAMonth() {
        let now = Date(timeIntervalSince1970: 1_800_000_000), month = PlusStanding.uncheckedDays * 86_400
        let paid = PlusStanding(bundle: true, paidSeen: now)
        XCTAssertTrue(paid.updated(ownPlan: false, bundle: nil, early: nil, at: now + month - 60).paid)
        XCTAssertFalse(paid.updated(ownPlan: false, bundle: nil, early: nil, at: now + month + 60).paid)
        XCTAssertFalse(paid.updated(ownPlan: false, bundle: nil, early: nil, at: now - month - 60).paid)
    }

    func testStandingSurvivesALaunch() {
        let defaults = UserDefaults(suiteName: "plus-standing-tests")!
        defaults.removePersistentDomain(forName: "plus-standing-tests")
        XCTAssertEqual(PlusStanding.load(from: defaults), .free)
        let standing = PlusStanding(ownPlan: true, early: true)
        standing.save(to: defaults)
        XCTAssertEqual(PlusStanding.load(from: defaults), standing)
        defaults.set(Data("nonsense".utf8), forKey: "plus.standing")
        XCTAssertEqual(PlusStanding.load(from: defaults), .free)
    }

    func testNothingUnbuiltIsOffered() {
        XCTAssertTrue(PlusFeature.notBuiltYet.isDisjoint(with: PlusFeature.offered))
        XCTAssertEqual(Set(PlusFeature.offered).union(PlusFeature.notBuiltYet), Set(PlusFeature.allCases))
        XCTAssertTrue(PlusFeature.existedBeforePlus.isDisjoint(with: PlusFeature.notBuiltYet))
    }

    func testProducts() {
        XCTAssertEqual(PlusProducts.all, ["com.wemiller.afterglow.plus.monthly", "com.wemiller.afterglow.plus.yearly", "com.wemiller.afterglow.plus.lifetime"])
        XCTAssertFalse(PlusProducts.subscriptions.contains(PlusProducts.lifetime))
    }

    func testPlaces() {
        XCTAssertNil(FreePlaces.needs(fileName: "cosy-cafe.jpg", bundled: true))
        XCTAssertEqual(FreePlaces.needs(fileName: "grand-library.jpg", bundled: true), .allPlaces)
        // A file of one's own is one's own, whatever it is called.
        XCTAssertEqual(FreePlaces.needs(fileName: "cosy-cafe.jpg", bundled: false), .ownPlaces)
    }
}
