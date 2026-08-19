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

/// 256-bit key in the login Keychain.
///
/// All keychain I/O goes through /usr/bin/security rather than the SecItem
/// API, for one hard-won reason: macOS partition lists. An ad-hoc-signed
/// binary changes identity on every rebuild, so items it creates via
/// SecItemAdd become unreadable-without-a-blocking-GUI-dialog for the next
/// build — and the legacy file keychain ignores kSecUseAuthenticationUI, so
/// the dialog cannot be suppressed. Items created *and read* by the
/// security(1) tool stay within its own partition ("apple-tool:") and never
/// prompt, regardless of how often this binary is rebuilt. Every subprocess
/// carries a hard timeout; on any failure the key is rotated — the store is
/// derived data and rebuilds from the tools' logs.
public final class KeychainKeyProvider: KeyProvider, @unchecked Sendable {
    public let service: String
    public let account: String
    private let lock = NSLock()
    private var cached: SymmetricKey?

    public init(service: String = "com.promptistry.store", account: String = "store-key") {
        self.service = service
        self.account = account
    }

    public func key() throws -> SymmetricKey {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        if let hex = Self.runSecurity(["find-generic-password",
                                       "-s", service, "-a", account, "-w"]),
           let key = Self.decodeHexKey(Data(hex.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) {
            cached = key
            return key
        }
        // Missing, unreadable, or timed out: rotate.
        _ = Self.runSecurity(["delete-generic-password", "-s", service, "-a", account])
        let key = SymmetricKey(size: .bits256)
        let hex = key.withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
        guard Self.runSecurity(["add-generic-password", "-U",
                                "-s", service, "-a", account, "-w", hex, "-A"]) != nil else {
            throw PromptistryError.crypto("security add-generic-password failed")
        }
        cached = key
        return key
    }

    static func decodeHexKey(_ data: Data) -> SymmetricKey? {
        guard data.count == 64, let hex = String(data: data, encoding: .utf8) else { return nil }
        var bytes = Data(); bytes.reserveCapacity(32)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(b); idx = next
        }
        return SymmetricKey(data: bytes)
    }

    /// Run security(1) with a hard timeout. Returns stdout on exit 0, nil on
    /// failure or timeout (the process is killed — which also dismisses any
    /// permission dialog a hostile ACL might have spawned).
    static func runSecurity(_ args: [String], timeout: TimeInterval = 5) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if p.isRunning {
            p.terminate()
            usleep(200_000)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            return nil
        }
        guard p.terminationStatus == 0 else { return nil }
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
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
