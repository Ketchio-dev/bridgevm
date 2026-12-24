import CryptoKit
import Foundation

enum HvfWindowsInstallCacheIdentity {
    private static let recipeVersion = "bridgevm-winpe-source-v5"
    private static let recipePaths = [
        "scripts/build-hvf-windows-scripted-source.sh",
        "scripts/stage-hvf-windows-guest-payload.sh",
        "scripts/hvf-disk-image-utils.sh",
        "scripts/win-assets/winpeshl.ini",
        "scripts/win-assets/bvinstall.cmd",
        "scripts/win-assets/bvdiskpart.txt",
        "scripts/win-assets/unattend.xml",
        "helpers/bv-file-compare.exe",
    ] + HvfWindowsAgentAssets.requiredPaths

    static func key(
        isoSHA256: String,
        guestPayloadIdentity: String = "absent",
        unattendedIdentity: String = "default",
        repoRoot: URL
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(
            (recipeVersion + "\n" + isoSHA256 + "\n" + guestPayloadIdentity
                + "\n" + unattendedIdentity + "\n").utf8))
        for relative in recipePaths {
            hasher.update(data: Data((relative + "\n").utf8))
            update(&hasher, withFile: repoRoot.appendingPathComponent(relative).path)
        }
        hasher.update(data: Data("wimlib\n".utf8))
        update(&hasher, withFile: HvfWindowsWimlib.resolve(repoRoot: repoRoot))
        hasher.update(data: Data("catalog-verifier\n".utf8))
        update(&hasher, withFile: HvfWindowsCatalogVerifier.resolve(repoRoot: repoRoot))
        return "win11-" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func update(_ hasher: inout SHA256, withFile path: String?) {
        if path.flatMap({ try? hash($0, into: &hasher) }) == nil { hasher.update(data: Data("absent\n".utf8)) }
    }

    static func sha256File(_ path: String) -> String? {
        var hasher = SHA256()
        guard (try? hash(path, into: &hasher)) != nil else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The path can be the user's choice: never follow a link or wait on a FIFO.
    private static func hash(_ path: String, into hasher: inout SHA256) throws {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw DurableFile.posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 8 << 20) }), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
    }
}
