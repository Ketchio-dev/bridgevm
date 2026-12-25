import XCTest
@testable import BridgeVMControl

final class HvfWindowsOwnDriversTests: XCTestCase {
    /// A plain checksum list passed Create, then failed the setup files at Start.
    func testAnOwnDriverProblemIsNamedAtCreateBeforeTheISOIsCopied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("own-drivers-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let iso = root.appendingPathComponent("windows.iso")
        try Data("iso".utf8).write(to: iso)
        let folder = HvfWindowsDriverPayloadFetch.Prepared.synthetic.payloadDirectory
        func refusal(_ manifest: String) throws -> String? {
            let file = root.appendingPathComponent("manifest.tsv")
            try Data(manifest.utf8).write(to: file)
            guard case .refused(let message)? = VMLibrary.createWindowsHVFInstall(name: "Own Drivers", isoPath: iso.path, diskGiB: 64,
                drivers: .init(payloadDirectory: folder, manifestPath: file.path),
                libraryRoot: library, persist: false) else { return nil }
            return message
        }
        XCTAssertEqual(try refusal("0123abcd  storage/driver.sys\n"), HvfWindowsOwnDrivers.notAManifest)
        XCTAssertEqual(try refusal("schema\tbridgevm-windows-guest-payload-v1\narchitecture\tamd64\n")?.contains("Windows on Arm"), true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path), [], "nothing was copied")
        XCTAssertNil(try refusal("schema\tbridgevm-windows-guest-payload-v1\r\narchitecture\tarm64\r\n"))
    }
}
