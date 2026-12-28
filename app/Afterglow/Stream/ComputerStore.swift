import AfterglowStream
import CryptoKit
import Foundation
import Security

/// This phone's own key, and the computers it is paired with, in the Keychain of this phone alone:
/// whoever has them can see and use those computers. Never logged.
struct ComputerStore: Codable {
    private(set) var privateKey: Data
    private(set) var computers: [Computer] = []

    var key: Curve25519.KeyAgreement.PrivateKey? { try? .init(rawRepresentation: privateKey) }

    private static var item: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.wemiller.afterglow.computers",
        kSecAttrAccount as String: "computers",
    ] }

    static func load() -> ComputerStore {
        var query = item
        query[kSecReturnData as String] = true
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
           let store = try? JSONDecoder().decode(ComputerStore.self, from: data) { return store }
        return ComputerStore(privateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
    }

    /// False, and why in the log, when the Keychain refused.
    @discardableResult
    func save() -> Bool {
        let status = write()
        if status != errSecSuccess { log("[Stream] The computers can't be kept for next time: Keychain error \(status)") }
        return status == errSecSuccess
    }

    private func write() -> OSStatus {
        guard let data = try? JSONEncoder().encode(self) else { return errSecParam }
        let status = SecItemUpdate(Self.item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        var new = Self.item
        new[kSecValueData as String] = data
        new[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(new as CFDictionary, nil)
    }

    /// The most recently used first. A new code for a known computer brings its new addresses.
    mutating func remember(_ c: Computer) {
        computers.removeAll { $0.key == c.key }
        computers.insert(c, at: 0)
    }

    mutating func forget(_ c: Computer) { computers.removeAll { $0.key == c.key } }
}
