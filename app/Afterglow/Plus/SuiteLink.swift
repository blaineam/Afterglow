import CryptoKit
import Foundation
import MillerSuite

/// Player Won, Miller Ultimate and Ultimate Lifetime: bought in this app or any other of the
/// Suite's, and shared between them through the Keychain and the person's own iCloud. Afterglow is
/// one of the games, so all three include Plus.
///
/// Where the purchase is kept is the shared code's choice (`SuiteSharing`), worked out from
/// `MillerSuiteIdentifier` in Info.plist, so every app looks in the same places. iCloud is asked
/// only when `MillerSuiteCloudKit` says so, which only builds signed with its entitlement do.
///
/// Which apps may sell those plans is a private list (`MillerSuiteRegistry.json`, put into the app
/// by Tools/embed_suite_registry.sh). A build without it only knows Afterglow's own plans.
final class SuiteLink: Sendable {
    private let access: SuiteAccess
    static let bundleID = "com.wemiller.afterglow"

    init(bundle: Bundle = .main) {
        let trust: any SuiteTrust
        if let url = bundle.url(forResource: "AppleRootCA-G3", withExtension: "cer"), let der = try? Data(contentsOf: url) {
            trust = AppleChainTrust(rootCertificateDER: der)
        } else {
            log("[Plus] Apple's root certificate is missing from the bundle: bundles bought elsewhere are not recognised")
            trust = NoTrust()
        }
        let catalog = Self.catalog(registry: Self.registryURL(in: bundle).flatMap { try? Data(contentsOf: $0) })
        access = .standard(bundleID: Self.bundleID, catalog: catalog, trust: trust)
        #if DEBUG
        for problem in SuiteSharing.configurationProblems() { log("[Plus] Sharing with the other apps: \(problem)") }
        #endif
    }

    static func registryURL(in bundle: Bundle = .main) -> URL? { bundle.url(forResource: "MillerSuiteRegistry", withExtension: "json") }

    /// The Suite's apps, with Afterglow among the games whether or not the list has caught up.
    static func catalog(registry: Data?) -> SuiteCatalog {
        var catalog = registry.flatMap { try? SuiteCatalog(registryJSON: $0) } ?? SuiteCatalog()
        catalog.families[bundleID] = .game
        return catalog
    }

    /// Whether a bundle covers Afterglow; nil when none was found but something that may hold one
    /// could not be read (a locked Keychain, iCloud unreachable), which is not the same as none.
    func covers() async -> Bool? {
        _ = await access.refresh()
        if await access.covers(bundleID: Self.bundleID) { return true }
        return Self.unread(await access.lastErrors) ? nil : false
    }

    /// The bundle that covers Afterglow, as the last `covers()` found it.
    func held() async -> HeldBundle? {
        guard await access.covers(bundleID: Self.bundleID), let found = await access.current else { return nil }
        return HeldBundle(tier: found.tier, forGood: found.isLifetime)
    }

    /// Whether any of a refresh's errors is a store that could not be read, rather than a purchase
    /// that was read and is over or not valid (`verify: ...`) or one that could not be passed on.
    /// Nobody signed in to iCloud is an answer too: there is no copy there.
    static func unread(_ errors: [String]) -> Bool {
        errors.contains { !$0.hasPrefix("verify:") && !$0.contains(" save: ") && !($0.hasPrefix("cloudkit:") && $0.contains("Not Authenticated")) }
    }
}

/// A bundle someone has: Player Won or Ultimate, and whether it is Ultimate Lifetime.
struct HeldBundle: Equatable, Sendable {
    var tier: SuiteTier
    var forGood = false
}

private struct NoTrust: SuiteTrust {
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { throw SuiteError.untrustedChain }
}
