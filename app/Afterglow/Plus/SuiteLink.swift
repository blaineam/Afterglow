import CryptoKit
import Foundation
import MillerSuite
import Security

/// Player Won, Miller Ultimate and Ultimate Lifetime: bought in this app or any other of the
/// Suite's, and shared between them through the Keychain and the person's own iCloud. Afterglow is
/// one of the games, so all three include Plus.
///
/// Which apps may sell those plans is a private list (`MillerSuiteRegistry.json`, put into the app
/// by Tools/embed_suite_registry.sh). A build without it only knows Afterglow's own plans.
final class SuiteLink: Sendable {
    private let access: SuiteAccess
    static let bundleID = "com.wemiller.afterglow"
    static let cloudContainer = "iCloud.com.blainemiller.suite"
    /// The Suite's apps keep the shared purchase in one of two places; both are read, and what is found is written to both.
    static let keychains = [(group: "com.blainemiller.suite", service: "com.blainemiller.suite.entitlement"),
                            (group: "com.blainemiller.suite.entitlement", service: "suite")]

    init(bundle: Bundle = .main) {
        let trust: any SuiteTrust
        if let url = bundle.url(forResource: "AppleRootCA-G3", withExtension: "cer"), let der = try? Data(contentsOf: url) {
            trust = AppleChainTrust(rootCertificateDER: der)
        } else {
            log("[Plus] Apple's root certificate is missing from the bundle: bundles bought elsewhere are not recognised")
            trust = NoTrust()
        }
        let catalog = Self.catalog(registry: bundle.url(forResource: "MillerSuiteRegistry", withExtension: "json").flatMap { try? Data(contentsOf: $0) })
        let verifier = SuiteVerifier.forThisBuild(trust: trust, allowedBundleIDs: catalog.sellingBundleIDs.union([Self.bundleID]))
        var stores: [any SuiteEntitlementStore] = []
        if let team = Self.teamPrefix() {
            stores = Self.keychains.map { KeychainEntitlementStore(accessGroup: "\(team).\($0.group)", service: $0.service) }
        }
        #if !targetEnvironment(simulator)
        stores.append(CloudKitEntitlementStore(containerID: Self.cloudContainer))
        #endif
        access = SuiteAccess(verifier: verifier, stores: stores, own: StoreKitSuiteSource(bundleID: Self.bundleID), catalog: catalog)
    }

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

    /// Whether any of a refresh's errors is a store that could not be read, rather than a purchase
    /// that was read and is over or not valid (`verify: ...`) or one that could not be passed on.
    static func unread(_ errors: [String]) -> Bool { errors.contains { !$0.hasPrefix("verify:") && !$0.contains(" save: ") } }

    /// The team's prefix, which the shared groups start with: read off an item of the app's own. Nil
    /// when the build has none (an unsigned build), and then there is no shared Keychain either.
    private static func teamPrefix() -> String? {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: "com.wemiller.afterglow.prefix", kSecAttrAccount as String: "probe"]
        var query = base
        query[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound {
            var add = base
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &found)
        }
        guard status == errSecSuccess, let attributes = found as? [String: Any], let group = attributes[kSecAttrAccessGroup as String] as? String,
              let team = group.split(separator: ".").first, team.count == 10 else { return nil }
        return String(team)
    }
}

private struct NoTrust: SuiteTrust {
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { throw SuiteError.untrustedChain }
}
