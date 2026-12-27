import XCTest
@testable import BridgeVMControl

final class NativeCLIBackupVerificationTests: XCTestCase {
    func testExportCanBeCheckedWithoutItsOriginalVMAndDoesNotRewriteDamagedData() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let folder = root.appendingPathComponent("복사본 1", isDirectory: true)
        let helper = root.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        let disk = root.appendingPathComponent("disk"), vars = root.appendingPathComponent("vars")
        try Data([2, 4, 6]).write(to: disk)
        try Data([1, 3]).write(to: vars)
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["export", disk.path, vars.path, folder.path, "private-vm"])
        try files.removeItem(at: disk)
        try files.removeItem(at: vars)
        let args = ["backup-verify", folder.path, "--json"]
        XCTAssertEqual(try NativeCLIOptions.parse(arguments: args).command, .backupVerify(folder))
        for bad in [["backup-verify"], ["backup-verify", "my-vm"], args + ["--snapshot", "other"], args + ["extra"]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: bad))
        }
        let valid = NativeCLIBackupVerification.check(folder, repoRoot: root)
        XCTAssertTrue(valid.complete, valid.text)
        XCTAssertEqual(valid.exitStatus, 0)
        let json = String(decoding: try JSONEncoder().encode(valid), as: UTF8.self)
        XCTAssertFalse(json.contains("private-vm") || json.contains(root.lastPathComponent))
        let alias = root.appendingPathComponent("link")
        try files.createSymbolicLink(at: alias, withDestinationURL: folder)
        XCTAssertFalse(NativeCLIBackupVerification.check(alias, repoRoot: root).complete)
        let member = folder.appendingPathComponent("vars.fd")
        let original = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
        try Data([3, 1]).write(to: member)
        let bad = NativeCLIBackupVerification.check(folder, repoRoot: root)
        XCTAssertFalse(bad.complete)
        XCTAssertEqual(bad.exitStatus, 1)
        XCTAssertTrue(bad.text.contains("doesn’t match"), bad.text)
        XCTAssertEqual(try Data(contentsOf: member), Data([3, 1]))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("manifest.json")), original)
        try files.removeItem(at: member)
        XCTAssertFalse(NativeCLIBackupVerification.check(folder, repoRoot: root).complete)
        XCTAssertFalse(files.fileExists(atPath: member.path))
    }
}
