import Foundation
import Security

enum VTPMKeychainBackend { case dataProtection, legacySearchList }

enum VTPMExistingKeyLookup {
    static func account(_ stableVMID: String) throws -> String {
        let account = try lengthCheckedAccount(stableVMID)
        guard !account.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw VTPMStateSecurityError.invalidVMIdentifier
        }
        return account
    }

    static func lengthCheckedAccount(_ stableVMID: String) throws -> String {
        let trimmed = stableVMID.trimmingCharacters(in: .whitespacesAndNewlines)
        let maximumBytes = 255
        // Preserve the existing byte spelling when it fits. A directory scan can expand a valid
        // Korean ID beyond the limit even though its composed Keychain account still fits.
        let account = trimmed.utf8.count <= maximumBytes ? trimmed : trimmed.precomposedStringWithCanonicalMapping
        guard !account.isEmpty, account.utf8.count <= maximumBytes else {
            throw VTPMStateSecurityError.invalidVMIdentifier
        }
        return account
    }

    /// The account first, then its other Unicode normalization forms. The keychain matches accounts
    /// byte for byte, and a Korean VM ID taken from a directory name can be decomposed (NFD) where
    /// vm.json and a copied library hold it composed (NFC), or the other way round. Swift `==`
    /// treats the forms as equal, so they are told apart by their UTF-8 bytes.
    static func forms(_ account: String) -> [String] {
        var forms = [account]
        for form in [account.precomposedStringWithCanonicalMapping, account.decomposedStringWithCanonicalMapping]
            where !forms.contains(where: { Array($0.utf8) == Array(form.utf8) }) { forms.append(form) }
        return forms
    }

    static func query(account: String, backend: VTPMKeychainBackend) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
            kSecAttrService: KeychainVTPMStateKeyStore.service, kSecAttrAccount: account]
        if backend == .dataProtection { query[kSecUseDataProtectionKeychain] = true }
        return query
    }
}
