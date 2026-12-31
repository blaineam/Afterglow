import AfterglowPlus
import MillerSuite
import Observation
import XCTest
@testable import Afterglow

/// The plans' screen: every purchase is on it, nobody is sold what they have, and what it says is
/// paid is what the app really locks.
@MainActor
final class PlusShowcaseTests: XCTestCase {
    nonisolated private static let suite = "com.wemiller.afterglow.suite."

    /// Stands in for the App Store's side: the list prices, and what a purchase answers.
    @MainActor @Observable fileprivate final class Shelf: SuiteShowcaseStore {
        var offers = PlusCapture.purchases
        var busy = false
        var message: String?
        var answer = SuiteShowcaseOutcome.bought
        var asked: [String] = []
        var restores = 0
        var onBought: ((String) -> Void)?
        func load() async {}
        func buy(_ id: String) async -> SuiteShowcaseOutcome {
            asked.append(id)
            if answer == .bought { onBought?(id) }
            return answer
        }
        func restore() async { restores += 1; onBought?("restored") }
    }

    /// What the App Store and the Suite say, changed as a test goes.
    @MainActor fileprivate final class Person {
        var standing = PlusStanding.free
        var plans: Set<String> = []
        var bundle: HeldBundle?
        var looks = 0
        var onRefresh: (() -> Void)?
        var sources: PlusShowcaseStore.Sources {
            .init(standing: { self.standing }, ownPlans: { self.plans }, bundle: { self.bundle }, refresh: { self.looks += 1; self.onRefresh?() })
        }
    }

    private func forSale(_ store: PlusShowcaseStore) -> Set<String> { Set(store.offers.filter { !$0.owned }.map(\.id)) }
    private func forSale(plans: Set<String> = [], bundle: HeldBundle? = nil, standing: PlusStanding = .free) async -> Set<String> {
        let person = Person()
        person.plans = plans
        person.bundle = bundle
        person.standing = standing
        let store = PlusShowcaseStore(plans: Shelf(), sources: person.sources)
        await store.load()
        XCTAssertEqual(store.offers.count, 8, "what is owned is marked, not hidden")
        return forSale(store)
    }

    private let own = Set(PlusProducts.all)
    private let playerWon = Set(["monthly", "yearly"].map { PlusShowcaseTests.suite + "playerwon." + $0 })
    private let ultimate = Set(["monthly2", "yearly2", "lifetime"].map { PlusShowcaseTests.suite + "ultimate." + $0 })

    // MARK: Every purchase

    func testEveryPurchaseIsOnTheScreen() async {
        let ids = PlusCapture.purchases.map(\.id)
        XCTAssertEqual(PlusProducts.all, ["com.wemiller.afterglow.plus.monthly", "com.wemiller.afterglow.plus.yearly", "com.wemiller.afterglow.plus.lifetime"])
        XCTAssertEqual(Set(ids), own.union(playerWon).union(ultimate))
        XCTAssertEqual(ids.count, 8)
        // What the App Store is asked for is the same list.
        XCTAssertEqual(Set(ids), own.union(StoreKitSuiteSource.productIDs(bundleID: PlusProducts.bundleID, family: .game)))
        let content = SuiteShowcaseContent.afterglowXr()
        XCTAssertEqual(content.featured, PlusProducts.all)
        XCTAssertEqual(content.preselected, PlusProducts.yearly)
        XCTAssertEqual(content.bundles.map(\.tier), [.playerWon, .ultimate])
        let all = await forSale()
        XCTAssertEqual(all, Set(ids))
    }

    /// Opened for each purchase, as the pictures for App Review are, that one is the one selected.
    func testTheScreenOpensOnEachPurchase() async {
        let store = PlusCapture.store(), content = SuiteShowcaseContent.afterglowXr()
        await store.load()
        for purchase in store.offers {
            var choice = SuiteShowcaseSelection()
            choice.settle(offers: store.offers, featured: content.featured, preselected: content.preselected, focus: purchase.id)
            XCTAssertEqual(choice.selected, purchase.id)
            XCTAssertTrue(choice.tiles(offers: store.offers, featured: content.featured, preselected: content.preselected).contains { $0.id == purchase.id }, purchase.id)
        }
        var choice = SuiteShowcaseSelection()
        choice.settle(offers: store.offers, featured: content.featured, preselected: content.preselected, focus: nil)
        XCTAssertEqual(choice.selected, PlusProducts.yearly, "Afterglow's own yearly plan, never a bundle")
    }

    // MARK: Nobody is sold what they have

    func testAfterglowsOwnPlans() async {
        let bundles = playerWon.union(ultimate)
        var left = await forSale(plans: [PlusProducts.monthly])
        XCTAssertEqual(left, bundles.union([PlusProducts.yearly, PlusProducts.lifetime]))
        left = await forSale(plans: [PlusProducts.yearly])
        XCTAssertEqual(left, bundles.union([PlusProducts.lifetime]))
        left = await forSale(plans: [PlusProducts.lifetime])
        XCTAssertEqual(left, bundles)
    }

    func testTheBundles() async {
        var left = await forSale(bundle: HeldBundle(tier: .playerWon))
        XCTAssertEqual(left, ultimate, "Ultimate is still more than Player Won")
        left = await forSale(bundle: HeldBundle(tier: .ultimate))
        XCTAssertEqual(left, [Self.suite + "ultimate.lifetime"])
        left = await forSale(bundle: HeldBundle(tier: .ultimate, forGood: true))
        XCTAssertEqual(left, [], "Ultimate Lifetime leaves nothing to sell")
    }

    func testPeopleFromBeforePlus() async {
        let early = PlusStanding(early: true)
        let left = await forSale(standing: early)
        XCTAssertEqual(left, playerWon.union(ultimate), "they have all that Plus holds")
        XCTAssertFalse(PlusOwned.hadItAll(early, earlyUsers: .likeEveryoneElse))
        XCTAssertFalse(PlusOwned.hadItAll(.free))
        for feature in PlusFeature.offered { XCTAssertTrue(early.allows(feature, earlyUsers: Plus.earlyUsers), "\(feature)") }
        XCTAssertEqual(Plus.earlyUsers, .keepWhatTheyHad)
        XCTAssertEqual(Plus.firstBuildWithPlus, 33)
        XCTAssertNotNil(PlusPaywall.thanks(paid: false, standing: early))
        XCTAssertNil(PlusPaywall.thanks(paid: false, standing: .free))
        XCTAssertNotEqual(PlusPaywall.thanks(paid: true, standing: early), PlusPaywall.thanks(paid: false, standing: early))
    }

    func testNothingIsOfferedBeforeItIsKnownWhatIsOwned() async {
        let store = PlusShowcaseStore(plans: Shelf(), sources: Person().sources)
        XCTAssertTrue(store.offers.isEmpty)
        await store.load()
        XCTAssertEqual(store.offers.count, 8)
    }

    /// Kept from an earlier look, and named by nobody since: it is asked for again, and counts or not as that says.
    func testWhatCannotBeReadIsNotSoldAgain() async {
        let person = Person()
        person.standing = PlusStanding(bundle: true)
        let store = PlusShowcaseStore(plans: Shelf(), sources: person.sources)
        await store.load()
        XCTAssertEqual(person.looks, 1)
        XCTAssertEqual(forSale(store), ultimate)
        person.onRefresh = { person.bundle = HeldBundle(tier: .ultimate, forGood: true) }
        await store.lookAtWhatIsOwned()
        XCTAssertEqual(forSale(store), [])
        // A plan of its own that is over by the time it is asked again is for sale again.
        person.bundle = nil
        person.standing = PlusStanding(ownPlan: true)
        person.onRefresh = nil
        await store.lookAtWhatIsOwned()
        XCTAssertEqual(forSale(store), playerWon.union(ultimate).union([PlusProducts.lifetime]))
        person.onRefresh = { person.standing = .free }
        await store.lookAtWhatIsOwned()
        XCTAssertEqual(forSale(store).count, 8)
    }

    // MARK: Buying

    func testBuyingAndRestoring() async {
        let person = Person(), shelf = Shelf()
        let store = PlusShowcaseStore(plans: shelf, sources: person.sources)
        await store.load()
        shelf.answer = .cancelled
        var outcome = await store.buy(PlusProducts.yearly)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(forSale(store).count, 8)
        shelf.answer = .bought
        shelf.onBought = { person.plans = [$0] }
        outcome = await store.buy(PlusProducts.lifetime)
        XCTAssertEqual(outcome, .bought)
        XCTAssertEqual(forSale(store), playerWon.union(ultimate))
        // Owned now: the App Store isn't asked at all.
        outcome = await store.buy(PlusProducts.monthly)
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(shelf.asked, [PlusProducts.yearly, PlusProducts.lifetime])
        // Bought in another app, found by Restore.
        shelf.onBought = { _ in person.bundle = HeldBundle(tier: .ultimate, forGood: true) }
        await store.restore()
        XCTAssertEqual(shelf.restores, 1)
        XCTAssertEqual(forSale(store), [])
    }

    // MARK: What it says

    func testThePicturesAreOfWhatPlusHolds() {
        let shown = SuiteShowcaseContent.features()
        XCTAssertEqual(shown.count, Set(shown).count)
        XCTAssertEqual(Set(shown), Set(PlusFeature.offered), "each paid feature has a picture, and nothing unbuilt has one")
        for feature in PlusFeature.offered {
            let asked = SuiteShowcaseContent.features(asked: feature)
            XCTAssertTrue(asked.prefix(2).contains(feature), "\(feature) was asked for and isn't in the first row")
            XCTAssertEqual(Set(asked), Set(shown))
        }
        XCTAssertEqual(SuiteShowcaseContent.features(asked: .gameStreaming), shown)
    }

    func testTheFreeLimitsAreAsBefore() {
        XCTAssertEqual(FreePlaces.names.count, 5)
        XCTAssertEqual(ExperienceAllowance.freePerWeek, 3)
        XCTAssertEqual(Set(PlusFeature.offered), PlusFeature.existedBeforePlus)
        for feature in PlusFeature.offered { XCTAssertFalse(PlusStanding.free.allows(feature)) }
    }

    func testTheSupportNote() {
        let note = SuiteShowcaseContent.afterglowXr().supportNote
        XCTAssertEqual(note, SuiteCopy.supportNote)
        XCTAssertTrue(note.hasSuffix("the app keeps working either way."))
    }
}
