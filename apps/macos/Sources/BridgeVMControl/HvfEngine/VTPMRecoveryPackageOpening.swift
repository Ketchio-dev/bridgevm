import CryptoKit
import Foundation

extension VTPMIdentityLifecycle {
    func importedRecoveryKey(stateDirectory: URL, packageURL: URL, recoveryCode: String,
                             acceptingNewerState: Bool = true) throws -> Data {
        var secret = try Self.decodeRecoveryCode(recoveryCode)
        defer { secret.resetBytes(in: secret.indices) }
        let package: VTPMRecoveryPackage
        do { package = try JSONDecoder().decode(VTPMRecoveryPackage.self,
            from: Data(contentsOf: packageURL, options: [.mappedIfSafe])) }
        catch { throw VTPMIdentityLifecycleError.invalidRecoveryPackage }
        guard let key = try packagedKey(package, secret: secret, stateDirectory: stateDirectory,
                                        acceptingNewerState: acceptingNewerState)
        else { throw VTPMIdentityLifecycleError.invalidRecoveryPackage }
        return key
    }

    /// The key in the package, or nil when it doesn't belong to the state: that is neither the state
    /// the package was made from nor, with `acceptingNewerState`, one this key authenticates.
    func packagedKey(_ package: VTPMRecoveryPackage, secret: Data, stateDirectory: URL,
                     acceptingNewerState: Bool = true) throws -> Data? {
        guard package.format == Self.recoveryFormat,
              let nonceData = Data(base64Encoded: package.nonce),
              let ciphertext = Data(base64Encoded: package.ciphertext),
              let tag = Data(base64Encoded: package.tag),
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        else { throw VTPMIdentityLifecycleError.invalidRecoveryPackage }
        let aad = Self.associatedData(stableVMID: package.stableVMID,
            createdAt: package.createdAt, stateFingerprint: package.stateFingerprint)
        guard var key = try? AES.GCM.open(box, using: SymmetricKey(data: secret), authenticating: aad),
              key.count == KeychainVTPMStateKeyStore.keyLength
        else { throw VTPMIdentityLifecycleError.invalidRecoveryPackage }
        var belongs = false
        defer { if !belongs { key.resetBytes(in: key.indices) } }
        // Also refuses links and special files, so it runs before the state is read.
        belongs = try stateFingerprint(at: stateDirectory) == package.stateFingerprint
        // Each boot seals the state again under the same key, which changes the fingerprint.
        if !belongs, acceptingNewerState,
           let state = try? Data(contentsOf: stateDirectory.appendingPathComponent("tpm2-00.permall"),
                                 options: [.mappedIfSafe]) {
            belongs = Self.authenticates(state, key: key)
        }
        return belongs ? key : nil
    }

    /// Whether `key` sealed this state file. The format, and the checks up to the HMAC, are those of
    /// `open` in crates/bridgevm-hvf/src/tpm_state.rs.
    static func authenticates(_ state: Data, key: Data) -> Bool {
        let header = 10, block = 32
        func number(_ bytes: Data) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
        guard state.count >= header, state.startIndex == 0, state[0] == 2, state[1] <= 2,
              number(state[2..<4]) == header, number(state[6..<10]) == state.count else { return false }
        var records: [Int: Data] = [:], offset = header
        while state.count - offset >= 6 {
            let tag = number(state[offset..<offset + 2]), length = number(state[offset + 2..<offset + 6])
            offset += 6
            guard length <= state.count - offset else { break }
            if records[tag] == nil { records[tag] = state[offset..<offset + length] }
            offset += length
        }
        guard let encrypted = records[2], let mac = records[3], let iv = records[6],
              iv.count == block, !encrypted.isEmpty, encrypted.count % block == 0 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: encrypted + iv, using: SymmetricKey(data: key))
    }
}
