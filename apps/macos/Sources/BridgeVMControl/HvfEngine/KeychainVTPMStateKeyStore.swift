import Foundation
import Security

/// Only data-protection items implement the ThisDeviceOnly accessibility class.
final class KeychainVTPMStateKeyStore: VTPMStateKeyManaging, @unchecked Sendable {
    static let service = "com.bridgevm.vtpm-state-key.v1"
    static let keyLength = 32
    private let access: VTPMKeychainAccess
    // Accessed only under the shared operation gate.
    private var resolvedBackend: VTPMKeychainBackend?

    init(access: VTPMKeychainAccess = .shared) { self.access = access }

    func stateKey(for stableVMID: String, allowCreation: Bool) throws -> Data {
        let account = try VTPMExistingKeyLookup.account(stableVMID)
        return try access.exclusively { try interactiveKey(account: account, allowCreation: allowCreation) }
    }

    private func interactiveKey(account: String, allowCreation: Bool) throws -> Data {
        for form in VTPMExistingKeyLookup.forms(account) {
            let existing = read(account: form)
            if existing.status == errSecSuccess, let key = existing.data {
                guard key.count == Self.keyLength else { throw VTPMStateSecurityError.invalidKeyLength(key.count) }
                return key
            }
            guard existing.status == errSecItemNotFound else { throw VTPMStateSecurityError.keychainRead(existing.status) }
        }
        guard allowCreation else { throw VTPMStateSecurityError.missingKeyForExistingState }
        var generated = Data(count: Self.keyLength)
        let randomStatus = access.api.random(&generated)
        guard randomStatus == errSecSuccess else {
            generated.resetBytes(in: generated.indices)
            throw VTPMStateSecurityError.randomGeneration(randomStatus)
        }
        let addStatus = access.api.add(addAttributes(account: account, key: generated))
        if addStatus == errSecSuccess { return generated }
        generated.resetBytes(in: generated.indices)
        if addStatus == errSecDuplicateItem {
            let winner = read(account: account)
            guard winner.status == errSecSuccess, let key = winner.data else {
                throw VTPMStateSecurityError.keychainRead(winner.status)
            }
            guard key.count == Self.keyLength else { throw VTPMStateSecurityError.invalidKeyLength(key.count) }
            return key
        }
        throw VTPMStateSecurityError.keychainWrite(addStatus)
    }

    func replaceStateKey(_ key: Data, for stableVMID: String) throws {
        guard key.count == Self.keyLength else { throw VTPMStateSecurityError.invalidKeyLength(key.count) }
        let account = try VTPMExistingKeyLookup.account(stableVMID)
        try access.exclusively {
            for form in VTPMExistingKeyLookup.forms(account) {
                let updateStatus = access.api.update(queryAttributes(account: form) as CFDictionary, [kSecValueData: key] as CFDictionary)
                if updateStatus == errSecSuccess { return }
                guard updateStatus == errSecItemNotFound else { throw VTPMStateSecurityError.keychainWrite(updateStatus) }
            }
            let addStatus = access.api.add(addAttributes(account: account, key: key))
            guard addStatus == errSecSuccess else { throw VTPMStateSecurityError.keychainWrite(addStatus) }
        }
    }

    func deleteStateKey(for stableVMID: String) throws {
        let account = try VTPMExistingKeyLookup.account(stableVMID)
        try access.exclusively {
            for form in VTPMExistingKeyLookup.forms(account) {
                let status = access.api.delete(queryAttributes(account: form) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else { throw VTPMStateSecurityError.keychainWrite(status) }
            }
        }
    }

    private func queryAttributes(account: String) -> [CFString: Any] {
        VTPMExistingKeyLookup.query(account: account, backend: interactiveBackend())
    }

    private func addAttributes(account: String, key: Data) -> CFDictionary {
        var attributes = queryAttributes(account: account)
        attributes[kSecValueData] = key
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return attributes as CFDictionary
    }

    /// Only an app with the entitlement can add to the data-protection keychain, so adding is the test.
    private func interactiveBackend() -> VTPMKeychainBackend {
        if let resolvedBackend { return resolvedBackend }
        let account = "bridgevm-entitlement-probe"
        var attributes = VTPMExistingKeyLookup.query(account: account, backend: .dataProtection)
        attributes[kSecValueData] = Data(count: 1)
        attributes[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = access.api.add(attributes as CFDictionary)
        let backend: VTPMKeychainBackend
        if status == errSecSuccess {
            _ = access.api.delete(VTPMExistingKeyLookup.query(account: account, backend: .dataProtection) as CFDictionary)
            backend = .dataProtection
        } else if status == errSecDuplicateItem {
            // The item is not this probe's: a VM may be named like the probe account, and that is its key.
            backend = .dataProtection
        } else { backend = .legacySearchList }
        resolvedBackend = backend
        return backend
    }

    private func read(account: String) -> VTPMKeychainAPI.Read {
        var query = queryAttributes(account: account)
        query[kSecReturnData] = true; query[kSecMatchLimit] = kSecMatchLimitOne
        let result = access.api.copy(query as CFDictionary)
        if result.status == errSecSuccess && result.data == nil { return (nil, errSecDecode) }
        return result
    }
}

struct VTPMKeychainAPI {
    typealias Read = (data: Data?, status: OSStatus)
    var copy: (CFDictionary) -> Read
    var add: (CFDictionary) -> OSStatus
    var update: (CFDictionary, CFDictionary) -> OSStatus
    var delete: (CFDictionary) -> OSStatus
    var random: (inout Data) -> OSStatus

    static let live = Self(
        copy: { query in
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query, &item)
            guard status == errSecSuccess else { return (nil, status) }
            guard let data = item as? Data else { return (nil, errSecDecode) }
            return (data, status)
        },
        add: { SecItemAdd($0, nil) }, update: { SecItemUpdate($0, $1) }, delete: { SecItemDelete($0) },
        random: { data in data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) } })
}

/// All BridgeVM Keychain operations share this gate. Busy callers never wait on MainActor.
/// Security calls remain synchronous and owned until return; this is not a cancellation API.
final class VTPMKeychainAccess: @unchecked Sendable {
    static let shared = VTPMKeychainAccess(api: .live)
    let api: VTPMKeychainAPI
    private let lock = NSLock()

    init(api: VTPMKeychainAPI) { self.api = api }

    func exclusively<T>(_ body: () throws -> T) throws -> T {
        guard lock.try() else { throw VTPMKeychainBusy() }
        defer { lock.unlock() }
        return try body()
    }
}

struct VTPMKeychainBusy: LocalizedError {
    var errorDescription: String? { "Another Keychain operation is in progress. Try again in a moment." }
}
