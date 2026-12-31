import AfterglowPlus
import Foundation
import MillerSuite
import Observation

/// What someone already has, so the plans' screen never sells it again. Pure: the rules are tested.
struct PlusOwned: Equatable, Sendable {
    /// Afterglow's own plans the App Store names right now.
    var plans: Set<String> = []
    var bundle: HeldBundle?
    /// Installed before Plus, and everything Plus holds today was theirs already. A feature that
    /// comes to Plus later is not, and puts Afterglow's own plans back on sale for them.
    var hadItAll = false

    /// Whether a plan holds nothing new. `tier` is nil for Afterglow's own.
    func covers(_ id: String, tier: SuiteTier?) -> Bool {
        // Ultimate Lifetime is every app and game for good: nothing is left to sell.
        if bundle?.forGood == true { return true }
        switch tier {
        case nil:
            if bundle != nil || hadItAll || plans.contains(PlusProducts.lifetime) || plans.contains(id) { return true }
            // Someone paying by the year has what the month holds. By the month, a year or a lifetime is still a step up.
            return id == PlusProducts.monthly && plans.contains(PlusProducts.yearly)
        case .ultimate?:
            // Ultimate Lifetime stays on sale for someone who pays for Ultimate by the month or year.
            return bundle?.tier == .ultimate && SuiteProductID.parse(id)?.isLifetime != true
        case .playerWon?, .suite?:
            return bundle != nil
        }
    }

    @MainActor static func hadItAll(_ standing: PlusStanding, earlyUsers: EarlyUsers = Plus.earlyUsers) -> Bool {
        standing.early && earlyUsers == .keepWhatTheyHad && Set(PlusFeature.offered).isSubset(of: PlusFeature.existedBeforePlus)
    }
}

/// The plans as the shared showcase needs them: the products and the buying are `SuitePaywallModel`'s,
/// as before; this marks what the person already has.
@MainActor @Observable
final class PlusShowcaseStore: SuiteShowcaseStore {
    /// Where the answers about what is owned come from.
    struct Sources: Sendable {
        var standing: @MainActor @Sendable () -> PlusStanding
        var ownPlans: @MainActor @Sendable () async -> Set<String>
        var bundle: @MainActor @Sendable () async -> HeldBundle?
        /// Asks the App Store and the Suite again, and returns once `standing` has the answer.
        var refresh: @MainActor @Sendable () async -> Void

        @MainActor static var appStore: Sources {
            Sources(standing: { Plus.shared.standing }, ownPlans: { await Plus.ownPlansHeld() },
                    bundle: { await Plus.bundleHeld() }, refresh: { await Plus.shared.refresh() })
        }
    }

    private let plans: any SuiteShowcaseStore
    private let sources: Sources
    /// Nil until it is known, and nothing is offered before that.
    private(set) var owned: PlusOwned?

    init(plans: any SuiteShowcaseStore, sources: Sources) {
        self.plans = plans
        self.sources = sources
    }

    /// Afterglow's three plans, and those of Player Won and Ultimate, from the App Store.
    convenience init(sources: Sources) {
        let model = SuitePaywallModel(bundleID: PlusProducts.bundleID, family: .game, lifetimeProductID: PlusProducts.lifetime,
                                      ownSubscriptionIDs: PlusProducts.subscriptions, ownName: "Afterglow Plus")
        model.onPurchased = { await sources.refresh() }
        self.init(plans: SuiteModelShowcaseStore(model: model), sources: sources)
    }

    static func forThisRun() -> PlusShowcaseStore {
        #if DEBUG
        if PlusCapture.product != nil { return PlusCapture.store() }
        #endif
        return PlusShowcaseStore(sources: .appStore)
    }

    var offers: [SuiteShowcaseOffer] {
        guard let owned else { return [] }
        return plans.offers.map { offer in
            var offer = offer
            offer.owned = offer.owned || owned.covers(offer.id, tier: offer.bundle)
            return offer
        }
    }
    var busy: Bool { plans.busy }
    var message: String? { plans.message }

    func load() async {
        async let products: Void = plans.load()
        async let mine: Void = lookAtWhatIsOwned()
        _ = await (products, mine)
    }

    func lookAtWhatIsOwned() async {
        var next = PlusOwned()
        next.bundle = await sources.bundle()
        next.plans = await sources.ownPlans()
        // Something counts from an earlier look that nothing names now: ask again, since it may be over.
        // When it still counts but can't be read (offline), it stands for the smaller bundle or the two
        // subscriptions, so that nobody is sold those again.
        if next.bundle == nil && sources.standing().bundle || next.plans.isEmpty && sources.standing().ownPlan {
            await sources.refresh()
            next.bundle = await sources.bundle() ?? (sources.standing().bundle ? HeldBundle(tier: .playerWon) : nil)
            next.plans = await sources.ownPlans()
            if next.plans.isEmpty, sources.standing().ownPlan { next.plans = Set(PlusProducts.subscriptions) }
        }
        next.hadItAll = PlusOwned.hadItAll(sources.standing())
        if next != owned { owned = next }
    }

    func buy(_ id: String) async -> SuiteShowcaseOutcome {
        guard offers.contains(where: { $0.id == id && !$0.owned }) else { return .failed }
        let outcome = await plans.buy(id)
        if outcome == .bought { await lookAtWhatIsOwned() }
        return outcome
    }

    func restore() async {
        await plans.restore()
        await lookAtWhatIsOwned()
    }
}
