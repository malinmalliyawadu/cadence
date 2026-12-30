import Foundation
import Security

/// The key for the athlete's own server, in the Keychain. Readable once the phone has been unlocked
/// since it started, so a session can be sent with the screen locked, and never copied to another device.
struct ServerKey: Sendable {
    struct Failure: Error {}

    var service = "nz.malin.cadence.fitness.server"

    private var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "key"]
    }

    func read() -> String? {
        var query = query
        query[kSecReturnData] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ key: String) throws {
        let values: [CFString: Any] = [kSecValueData: Data(key.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure() }
    }

    func delete() { SecItemDelete(query as CFDictionary) }

    /// A key goes in a header, so it is plain characters with no spaces.
    static func isUsable(_ key: String) -> Bool {
        !key.isEmpty && key.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7f }
    }
}
