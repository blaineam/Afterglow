import Foundation

/// What Afterglow Plus holds. One case is one lock.
///
/// To put a feature behind Plus: add a case here (and to `existedBeforePlus` if people already had
/// it), its words in `PlusWords` in the app, then ask `Plus.shared.allows(.theFeature)` where the
/// feature starts and call the renderer's `showPlus(for: .theFeature)` when it says no. The
/// headset's window, the plans' screen and the tests pick the case up from `allCases`.
public enum PlusFeature: String, CaseIterable, Codable, Sendable {
    /// Full 6DoF head tracking on the ultra-wide camera (the app's own tracker).
    case ultraWideTracking
    /// More than `ExperienceAllowance.freePerWeek` different WebXR experiences a week.
    case unlimitedExperiences
    /// The browser saving passwords and filling them in.
    case savedPasswords
    /// The passcode lock over the whole app.
    case passcodeLock
    /// The Files window: playing your own files and folders.
    case filesPlayer
    /// Every bundled place, beyond the free few.
    case allPlaces
    /// Your own 360 pictures as the surroundings.
    case ownPlaces
    /// Flat games streamed from a computer onto a big screen, with a controller.
    case gameStreaming
    /// Protected video from streaming services.
    case protectedVideo

    /// The features people had before Plus existed. Someone who installed the app before then can
    /// be left with these (see `EarlyUsers`); the rest are new with Plus.
    public static let existedBeforePlus: Set<PlusFeature> = [
        .ultraWideTracking, .unlimitedExperiences, .savedPasswords, .passcodeLock, .filesPlayer, .allPlaces, .ownPlaces,
    ]

    /// What is in the app today. A feature that is still being built is not offered for sale.
    public static let notBuiltYet: Set<PlusFeature> = [.gameStreaming, .protectedVideo]
    public static var offered: [PlusFeature] { allCases.filter { !notBuiltYet.contains($0) } }
}

/// What someone who installed the app before Plus gets.
public enum EarlyUsers: Sendable {
    /// They keep everything they already had, for good. New features still need Plus.
    case keepWhatTheyHad
    /// They are treated like everyone else.
    case likeEveryoneElse
}

/// Who has what, as last confirmed. Kept between launches, so a paying person offline is not locked out.
public struct PlusStanding: Codable, Equatable, Sendable {
    /// Afterglow's own plan: monthly, yearly or lifetime.
    public var ownPlan: Bool
    /// Player Won, Miller Ultimate or Ultimate Lifetime, bought in this app or another.
    public var bundle: Bool
    /// Installed before Plus existed.
    public var early: Bool
    /// When a plan or bundle was last seen for certain; nil when none ever was.
    public var paidSeen: Date?

    /// How long a purchase that can't be checked goes on counting.
    public static let uncheckedDays = 30.0

    public static let free = PlusStanding()

    public init(ownPlan: Bool = false, bundle: Bool = false, early: Bool = false, paidSeen: Date? = nil) {
        self.ownPlan = ownPlan
        self.bundle = bundle
        self.early = early
        self.paidSeen = paidSeen
    }

    public var paid: Bool { ownPlan || bundle }

    public func allows(_ feature: PlusFeature, earlyUsers: EarlyUsers = .keepWhatTheyHad) -> Bool {
        if paid { return true }
        return early && earlyUsers == .keepWhatTheyHad && PlusFeature.existedBeforePlus.contains(feature)
    }

    /// The next standing from what each source answered. `nil` means that source could not be read
    /// (offline, the App Store unreachable): its last answer stands, so nobody who paid is locked
    /// out by a bad connection. A purchase nobody could check for a month stops counting.
    public func updated(ownPlan: Bool?, bundle: Bool?, early: Bool?, at now: Date = Date()) -> PlusStanding {
        let seen = ownPlan == true || bundle == true ? now : paidSeen
        // A clock set back does not stretch it.
        let stale = seen.map { abs(now.timeIntervalSince($0)) > Self.uncheckedDays * 86_400 } ?? false
        return PlusStanding(ownPlan: ownPlan ?? (self.ownPlan && !stale), bundle: bundle ?? (self.bundle && !stale), early: early ?? self.early, paidSeen: seen)
    }

    private static let key = "plus.standing"

    public static func load(from defaults: UserDefaults) -> PlusStanding {
        guard let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(PlusStanding.self, from: data) else { return .free }
        return saved
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// The plans' ids in App Store Connect. Prices live there and are shown from StoreKit, never here.
public enum PlusProducts {
    public static let bundleID = "com.wemiller.afterglow"
    public static let monthly = bundleID + ".plus.monthly"
    public static let yearly = bundleID + ".plus.yearly"
    public static let lifetime = bundleID + ".plus.lifetime"
    public static let subscriptions = [monthly, yearly]
    public static let all = [monthly, yearly, lifetime]
}

/// The bundled places anyone can use, by file name. The rest of the catalog is part of Plus.
public enum FreePlaces {
    public static let names: Set<String> = ["beach-bungalows-sunset", "cosy-cafe", "forest-cabin-night", "mountain-lake-dawn", "space-station"]

    /// The feature a place needs, or nil when it is free. `bundled`: it shipped in the app.
    public static func needs(fileName: String, bundled: Bool) -> PlusFeature? {
        guard bundled else { return .ownPlaces }
        let base = (fileName as NSString).deletingPathExtension
        return names.contains(base) ? nil : .allPlaces
    }
}
