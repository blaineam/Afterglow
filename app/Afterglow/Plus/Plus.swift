import AfterglowPlus
import Combine
import CryptoKit
import Foundation
import MillerSuite
import QuartzCore
import StoreKit

/// Afterglow Plus: who has it, and the one question the rest of the app asks (`allows`).
///
/// The rules are in the AfterglowPlus package; this asks the App Store and the shared Miller Suite
/// purchase, keeps the answer between launches, and holds the week's WebXR experiences and the
/// plans waiting for the wearer to leave the viewer. Logs [Plus].
@MainActor
final class Plus: ObservableObject {
    static let shared = Plus()

    /// What people who installed Afterglow before Plus get.
    static let earlyUsers = EarlyUsers.keepWhatTheyHad
    /// The first build with Plus in it: an install whose first build is lower came before it.
    static let firstBuildWithPlus = 33

    @Published private(set) var standing: PlusStanding
    /// The plans' screen is up on the phone.
    @Published var plansShown = false
    @Published private(set) var handoff = PlansHandoff()
    private(set) var allowance: ExperienceAllowance

    private let defaults: UserDefaults
    /// Forces Plus on or off, for the test scripts and tests (`plus 1` or `plus 0`); nil asks the App Store.
    private var forced: Bool?
    private let sources: Sources
    private var updates: Task<Void, Never>?
    private let clock: () -> Date

    init(defaults: UserDefaults = .standard, forced: Bool? = Plus.launchOption, sources: Sources = .appStore, clock: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.forced = forced
        self.sources = sources
        self.clock = clock
        standing = PlusStanding.load(from: defaults)
        settled = defaults.bool(forKey: Self.settledKey)
        allowance = ExperienceAllowance.load(from: defaults)
    }

    static let launchOption: Bool? = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["AFTERGLOW_plus"].map { $0 != "0" }
        #else
        return nil
        #endif
    }()

    /// Whether the App Store has ever said when this copy was first installed. Until it has (the first
    /// moments after an update, or longer offline), what the app could already do stays open, so
    /// nobody who had it before Plus meets a lock by mistake.
    private(set) var settled: Bool
    static let settledKey = "plus.settled"

    var isPaid: Bool { forced ?? standing.paid }

    #if DEBUG
    /// For the tests that drive the running app: Plus on, off, or as the App Store says, with an empty week.
    func pretend(_ paid: Bool?) {
        objectWillChange.send()
        forced = paid
        allowance = ExperienceAllowance()
        allowance.save(to: defaults)
        waitingExperience = nil
        handoff.cancel()
        plansShown = false
    }
    #endif

    /// Whether the wearer has a feature. Cheap: ask it where the feature starts.
    func allows(_ feature: PlusFeature) -> Bool {
        if let forced { return forced }
        if !settled, Self.earlyUsers == .keepWhatTheyHad, PlusFeature.existedBeforePlus.contains(feature) { return true }
        return standing.allows(feature, earlyUsers: Self.earlyUsers)
    }

    // MARK: The App Store

    /// Call once at launch: watches for purchases, and asks who has what.
    func start() {
        guard updates == nil, forced == nil else { return }
        updates = Task { [weak self] in
            for await update in Transaction.updates {
                if case .verified(let transaction) = update { await transaction.finish() }
                await self?.refresh()
            }
        }
        Task { await refresh() }
    }

    /// Where the three answers come from; each is nil when its source could not be read.
    struct Sources: Sendable {
        var ownPlan: @MainActor @Sendable () async -> Bool?
        var bundle: @MainActor @Sendable () async -> Bool?
        var early: @MainActor @Sendable () async -> Bool?

        /// The App Store, and the Suite's shared purchase.
        @MainActor static var appStore: Sources {
            Sources(ownPlan: { await Plus.hasOwnPlan() },
                    bundle: { await Plus.suite.covers() },
                    early: { await Plus.installedBeforePlus() })
        }
    }

    private static let suite = SuiteLink()
    private var refreshing: Task<Void, Never>?
    /// Asks again who has what, and returns once the answer is in. One at a time: a look that began
    /// before a purchase never overwrites the one that saw it.
    func refresh() async {
        guard forced == nil else { return }
        let before = refreshing
        let mine = Task { @MainActor [weak self] in
            await before?.value
            await self?.look()
        }
        refreshing = mine
        await mine.value
    }

    private func look() async {
        let own = await sources.ownPlan()
        let bundle = await sources.bundle()
        let early = await sources.early()
        guard forced == nil else { return }
        if early != nil, !settled {
            objectWillChange.send()
            settled = true
            defaults.set(true, forKey: Self.settledKey)
        }
        let next = standing.updated(ownPlan: own, bundle: bundle, early: early, at: clock())
        if next.paid != standing.paid || next.early != standing.early {
            log("[Plus] Now: own plan \(next.ownPlan), bundle \(next.bundle), before Plus \(next.early)")
        }
        if next != standing { standing = next; next.save(to: defaults) }
    }

    /// Nil when the App Store named one of the plans but its word could not be verified.
    private static func hasOwnPlan() async -> Bool? {
        var unverified = false
        for await result in Transaction.currentEntitlements {
            if case .unverified(let claimed, _) = result, PlusProducts.all.contains(claimed.productID) { unverified = true }
            if case .verified(let bought) = result, PlusProducts.all.contains(bought.productID), bought.revocationDate == nil { return true }
        }
        return unverified ? nil : false
    }

    /// Nil when the App Store's record could not be read. TestFlight and App Review have no record of
    /// a first install, so there everyone is new and meets the locks.
    private static func installedBeforePlus() async -> Bool? {
        switch await SuiteGrandfather.answer(cutoff: .init(firstFreeBuild: firstBuildWithPlus)) {
        case .yes: return true
        case .no: return false
        case .unknown: return nil
        }
    }

    /// Which of Afterglow's own plans the App Store names right now, for the plans' screen.
    static func ownPlansHeld() async -> Set<String> {
        var held: Set<String> = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let bought) = result, PlusProducts.all.contains(bought.productID), bought.revocationDate == nil { held.insert(bought.productID) }
        }
        return held
    }

    /// Which bundle was found the last time everything was asked, for the plans' screen.
    static func bundleHeld() async -> HeldBundle? { await suite.held() }

    // MARK: The week's WebXR experiences

    /// Whether a page's WebXR session may start. False when the week's three are others: the page is
    /// then the one the headset's window offers to swap in.
    func mayStartExperience(at page: URL?, title: String, isPrivate: Bool) -> Bool {
        guard !allows(.unlimitedExperiences), let experience = experience(at: page, title: title, isPrivate: isPrivate) else { return true }
        let may = allowance.decide(experience.id, at: clock()) != .full
        waitingExperience = may ? nil : experience
        if !may { log("[Plus] A WebXR experience over the week's \(ExperienceAllowance.freePerWeek)") }
        return may
    }

    /// Counts an experience whose session started.
    func countExperience(at page: URL?, title: String, isPrivate: Bool) {
        guard !allows(.unlimitedExperiences), let experience = experience(at: page, title: title, isPrivate: isPrivate) else { return }
        allowance.use(experience, at: clock())
        allowance.save(to: defaults)
        log("[Plus] WebXR experiences this week: \(heldExperiences.count) of \(ExperienceAllowance.freePerWeek)")
    }

    /// The experience that found the week full, for the headset's window to swap in.
    private(set) var waitingExperience: ExperienceAllowance.Held?

    private func experience(at page: URL?, title: String, isPrivate: Bool) -> ExperienceAllowance.Held? {
        let catalog = ExperienceCatalogStore.shared.catalog
        guard let page, let key = ExperienceKey.of(page, in: catalog) else { return nil }
        if isPrivate, !heldExperiences.contains(where: { $0.id == key }) {
            // A private tab leaves no trace of where it was: it counts, without its name.
            let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            return .init(id: "private:" + digest, title: String(localized: "A private page"))
        }
        let name = catalog?.entry(for: page)?.title ?? title
        return .init(id: key, title: String((name.isEmpty ? page.host ?? key : name).prefix(60)))
    }

    var heldExperiences: [ExperienceAllowance.Held] { allowance.held(at: clock()) }
    var allowanceRenews: Date? { allowance.renews(at: clock()) }

    /// Gives one of the week's places to the experience that is waiting. True when it may start now.
    @discardableResult
    func swapExperience(out id: String) -> Bool {
        guard let waiting = waitingExperience, allowance.swap(out: id, for: waiting, at: clock()) else { return false }
        allowance.save(to: defaults)
        waitingExperience = nil
        log("[Plus] WebXR experience swapped")
        return true
    }

    // MARK: The plans, outside the viewer

    /// Pressed inside the viewer: the plans open once it is off.
    func askForPlans(about feature: PlusFeature?) {
        handoff.ask(about: feature)
        log("[Plus] Plans asked for (\(feature?.rawValue ?? "all")): they open outside the viewer")
    }

    /// Opened from the phone's own controls, or when the wearer has left the viewer.
    func openPlans(about feature: PlusFeature? = nil) {
        handoff.cancel()
        asked = feature
        plansShown = true
        log("[Plus] Plans opened")
    }

    /// What the plans' screen puts first.
    private(set) var asked: PlusFeature?

    /// Really left (the background), not covered for a moment by a call or a notification.
    private var left = false
    func leftApp() { left = true }
    func returnedToApp() {
        if left { handoff.returnedToApp() }
        left = false
        // A plan bought or renewed elsewhere meanwhile, or one that ended.
        Task { await refresh() }
    }

    /// Every frame, cheaply: opens the plans that were asked for, when the phone is out of the viewer.
    func tick(_ moment: PlansHandoff.Moment, now: Double) {
        guard handoff.waiting, !plansShown else { return }
        // On a copy, kept only when something changed: every write redraws the phone's controls.
        var next = handoff
        let feature = next.wanted
        if next.shouldOpen(moment, now: now) { openPlans(about: feature) } else if next != handoff { handoff = next }
    }
}
