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

    func testEachPlanUnlocksEverything() async throws {
        for product in PlusProducts.all {
            let plus = plus()
            await plus.refresh()
            XCTAssertFalse(plus.isPaid, product)
            _ = try await session.buyProduct(identifier: product)
            await plus.refresh()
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
        await plus.refresh()
        XCTAssertTrue(plus.isPaid)
        try session.expireSubscription(productIdentifier: PlusProducts.monthly)
        await plus.refresh()
        XCTAssertFalse(plus.isPaid)
        XCTAssertFalse(plus.allows(.filesPlayer))
    }

    func testARefundLocksAgain() async throws {
        let plus = plus()
        _ = try await session.buyProduct(identifier: PlusProducts.lifetime)
        await plus.refresh()
        XCTAssertTrue(plus.isPaid)
        let bought = try XCTUnwrap(session.allTransactions().first)
        try session.refundTransaction(identifier: UInt(bought.identifier))
        await plus.refresh()
        XCTAssertFalse(plus.isPaid)
    }

    func testThePlansScreenLoadsTheThreePlans() async {
        let model = SuitePaywallModel(bundleID: PlusProducts.bundleID, family: .game, lifetimeProductID: PlusProducts.lifetime,
                                      ownSubscriptionIDs: PlusProducts.subscriptions, ownName: "Afterglow Plus")
        await model.load()
        XCTAssertEqual(Set(model.plans.map(\.id)), Set(PlusProducts.all))
        XCTAssertTrue(model.plans.allSatisfy { !$0.displayPrice.isEmpty })
        XCTAssertEqual(model.plans.first { $0.id == PlusProducts.yearly }.flatMap(model.savings(for:)), 50)
    }
}
