import CryptoKit
import Foundation

enum NativeRuntimeConfigurationIdentity {
    static func digest(config: VMConfig) throws -> String {
        var accepted = config
        // One spelling: the app holds the folder's (decomposed when the name was), `status <ID>` the composed
        // ID the CLI gives out. The same VM, and the file system takes either.
        accepted.id = config.slug.precomposedStringWithCanonicalMapping
        return SHA256.hash(data: try NativeRuntimeSocket.encode(accepted))
            .map { String(format: "%02x", $0) }.joined()
    }
}
