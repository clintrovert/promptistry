import Foundation
import CryptoKit
import Security

/// Supplies the store's AES-256 key. Production uses the Keychain; tests use
/// an ephemeral in-memory key so they never touch the user's Keychain.
public protocol KeyProvider: Sendable {
    func key() throws -> SymmetricKey
}

public struct EphemeralKeyProvider: KeyProvider {
    private let stored: SymmetricKey
    public init() { stored = SymmetricKey(size: .bits256) }
    public init(key: SymmetricKey) { stored = key }
    public func key() throws -> SymmetricKey { stored }
}

/// 256-bit key in the login Keychain (generic password, accessible when unlocked).
/// Created on first use.
public struct KeychainKeyProvider: KeyProvider {
    public let service: String
    public let account: String

    public init(service: String = "com.promptistry.store", account: String = "store-key") {
        self.service = service
        self.account = account
    }

    public func key() throws -> SymmetricKey {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        if status != errSecItemNotFound && status != errSecSuccess {
            throw PromptistryError.keychain(status)
        }
        // First run: generate and persist.
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        query.removeValue(forKey: kSecReturnData as String)
        query.removeValue(forKey: kSecMatchLimit as String)
        query[kSecValueData as String] = keyData
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let addStatus = SecItemAdd(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw PromptistryError.keychain(addStatus) }
        return key
    }
}

public enum PromptistryError: Error, CustomStringConvertible {
    case keychain(OSStatus)
    case crypto(String)
    case sqlite(String)
    case locked(pid: Int32)

    public var description: String {
        switch self {
        case .keychain(let s): return "keychain error (OSStatus \(s))"
        case .crypto(let m): return "crypto error: \(m)"
        case .sqlite(let m): return "sqlite error: \(m)"
        case .locked(let pid): return "store is locked by pid \(pid)"
        }
    }
}

public enum StoreCrypto {
    static let magic = Data("PMST1\0".utf8)

    /// AES-GCM seal with a format header so future versions can migrate.
    public static func seal(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else { throw PromptistryError.crypto("no combined form") }
        return magic + combined
    }

    public static func open(_ blob: Data, key: SymmetricKey) throws -> Data {
        guard blob.count > magic.count, blob.prefix(magic.count) == magic else {
            throw PromptistryError.crypto("bad header — not a Promptistry store")
        }
        let box = try AES.GCM.SealedBox(combined: blob.dropFirst(magic.count))
        return try AES.GCM.open(box, using: key)
    }
}
