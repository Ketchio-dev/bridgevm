import Foundation
import Security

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
