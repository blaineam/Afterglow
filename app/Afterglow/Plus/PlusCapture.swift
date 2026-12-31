#if DEBUG
import AfterglowPlus
import Foundation
import MillerSuite
import Observation

/// Pictures of the plans' screen for App Review, one for each purchase: the launch option
/// `plans <product id>` opens the screen with that one selected (Tools/capture_plans.sh). The
/// simulator has no App Store catalogue, so the list prices stand in for it. Debug builds only,
/// and nothing can be bought here.
@MainActor
enum PlusCapture {
    static let product: String? = ProcessInfo.processInfo.environment["AFTERGLOW_plans"].flatMap { $0.isEmpty ? nil : $0 }

    /// Every purchase Afterglow has in App Store Connect.
    static let purchases: [SuiteShowcaseOffer] = {
        func suite(_ tier: SuiteTier, _ period: SuitePeriod) -> String { SuiteProductID(bundleID: PlusProducts.bundleID, tier: tier, period: period).string }
        func offer(_ id: String, _ period: SuitePeriod, _ price: String, _ bundle: SuiteTier? = nil) -> SuiteShowcaseOffer {
            let (name, term): (String, SuiteShowcaseOffer.Term) = switch period {
            case .monthly: ("Monthly", .monthly(trialDays: nil))
            case .yearly: ("Yearly", .yearly(trialDays: nil))
            case .lifetime: ("Lifetime", .once)
            }
            return SuiteShowcaseOffer(id: id, name: name, displayPrice: "$" + price, price: Decimal(string: price) ?? 0, term: term, bundle: bundle)
        }
        return [
            offer(PlusProducts.monthly, .monthly, "1.00"), offer(PlusProducts.yearly, .yearly, "6.00"), offer(PlusProducts.lifetime, .lifetime, "9.00"),
            offer(suite(.playerWon, .monthly), .monthly, "7.00", .playerWon), offer(suite(.playerWon, .yearly), .yearly, "70.00", .playerWon),
            offer(suite(.ultimate, .monthly), .monthly, "8.00", .ultimate), offer(suite(.ultimate, .yearly), .yearly, "80.00", .ultimate),
            offer(suite(.ultimate, .lifetime), .lifetime, "800.00", .ultimate),
        ]
    }()

    static func store() -> PlusShowcaseStore {
        PlusShowcaseStore(plans: ListPrices(), sources: .init(standing: { .free }, ownPlans: { [] }, bundle: { nil }, refresh: {}))
    }
}

@MainActor @Observable
private final class ListPrices: SuiteShowcaseStore {
    var offers: [SuiteShowcaseOffer] { PlusCapture.purchases }
    var busy: Bool { false }
    var message: String? { nil }
    func load() async {}
    func buy(_ id: String) async -> SuiteShowcaseOutcome { .cancelled }
    func restore() async {}
}
#endif
