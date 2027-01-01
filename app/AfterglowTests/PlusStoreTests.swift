import AfterglowPlus
import MillerSuite
import StoreKit
import StoreKitTest
import XCTest
@testable import Afterglow

/// Buying, restoring and losing Afterglow Plus against StoreKit's own test store (Plus.storekit,
/// whose prices are stand-ins). What it cannot say: anything about App Store Connect.
@MainActor
final class PlusStoreTests: XCTestCase {
    private var session: SKTestSession!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        session = try SKTestSession(configurationFileNamed: "Plus")
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        defaults = UserDefaults(suiteName: "PlusStoreTests")
        defaults.removePersistentDomain(forName: "PlusStoreTests")
        defaults.set(true, forKey: Plus.settledKey)
        // From the command line, recent simulators never get the test store, and StoreKit goes to Apple's
        // sandbox, where nobody is signed in (a known fault: developer.apple.com/forums/thread/826971).
        // PlusTests covers what the app does with each answer; these say so with StoreKit itself, from Xcode.
        let yearly = try await Product.products(for: [PlusProducts.yearly]).first
        guard yearly?.price == 6 else { throw XCTSkip("StoreKit's test store is not reachable in this run; run these from Xcode") }
    }

    override func tearDown() async throws { session.clearTransactions() }

    private func plus() -> Plus { Plus(defaults: defaults, forced: nil) }

    /// The test store names a purchase, and takes one back, a moment after the call that made it returns. Asks again
    /// until the answer is the expected one, for at most fifteen seconds; the assertion after it still has to hold.
    private func look(_ plus: Plus, until paid: Bool) async throws {
        for _ in 0..<150 {
            await plus.refresh()
            if plus.isPaid == paid { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func testEachPlanUnlocksEverything() async throws {
        for product in PlusProducts.all {
            let plus = plus()
            // The last round's purchase is taken back just as late.
            try await look(plus, until: false)
            XCTAssertFalse(plus.isPaid, product)
            _ = try await session.buyProduct(identifier: product)
            try await look(plus, until: true)
            XCTAssertTrue(plus.isPaid, product)
            for feature in PlusFeature.allCases { XCTAssertTrue(plus.allows(feature)) }
            // The next launch knows it before the App Store has said anything.
            XCTAssertTrue(self.plus().isPaid)
            session.clearTransactions()
            defaults.removePersistentDomain(forName: "PlusStoreTests")
            defaults.set(true, forKey: Plus.settledKey)
        }
    }

    func testAnEndedSubscriptionLocksAgain() async throws {
        let plus = plus()
        _ = try await session.buyProduct(identifier: PlusProducts.monthly)
        try await look(plus, until: true)
        XCTAssertTrue(plus.isPaid)
        try session.expireSubscription(productIdentifier: PlusProducts.monthly)
        try await look(plus, until: false)
        XCTAssertFalse(plus.isPaid)
        XCTAssertFalse(plus.allows(.filesPlayer))
    }

    func testARefundLocksAgain() async throws {
        let plus = plus()
        _ = try await session.buyProduct(identifier: PlusProducts.lifetime)
        try await look(plus, until: true)
        XCTAssertTrue(plus.isPaid)
        let bought = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: UInt(bought.identifier))
        try await look(plus, until: false)
        XCTAssertFalse(plus.isPaid)
    }

    func testThePlansScreenOffersEveryPurchase() async {
        let plus = plus()
        let sources = PlusShowcaseStore.Sources(standing: { plus.standing }, ownPlans: { await Plus.ownPlansHeld() }, bundle: { nil }, refresh: { await plus.refresh() })
        let store = PlusShowcaseStore(sources: sources)
        await store.load()
        XCTAssertEqual(Set(store.offers.map(\.id)), Set(PlusCapture.purchases.map(\.id)))
        XCTAssertTrue(store.offers.allSatisfy { !$0.displayPrice.isEmpty && !$0.owned })
        let yearly = store.offers.first { $0.id == PlusProducts.yearly }
        XCTAssertEqual(yearly.map { SuiteShowcaseCopy.detail($0, among: store.offers) }?.contains("50"), true, "six a year is half of one a month")
        for bundle in store.offers where bundle.bundle != nil {
            XCTAssertEqual(bundle.price, PlusCapture.purchases.first { $0.id == bundle.id }?.price, bundle.id)
        }
    }

    /// Bought on the screen itself: Plus opens, and that plan is no longer for sale.
    func testBuyingOnThePlansScreen() async {
        let plus = plus()
        let sources = PlusShowcaseStore.Sources(standing: { plus.standing }, ownPlans: { await Plus.ownPlansHeld() }, bundle: { nil }, refresh: { await plus.refresh() })
        let store = PlusShowcaseStore(sources: sources)
        await store.load()
        let outcome = await store.buy(PlusProducts.lifetime)
        XCTAssertEqual(outcome, .bought)
        XCTAssertTrue(plus.isPaid)
        XCTAssertTrue(store.offers.filter { $0.bundle == nil }.allSatisfy(\.owned))
        XCTAssertFalse(store.offers.contains { $0.bundle != nil && $0.owned })
    }
}
