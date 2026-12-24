import XCTest
@testable import BridgeVMProductE2E

final class ProductE2ECLITests: XCTestCase {
    func testTheLaunchersCommandLinesParseAndAnExistingResultIsRefused() throws {
        let result = NSTemporaryDirectory() + "bridgevm-result-\(UUID().uuidString).json"
        for mode in [ProductE2ECLI.Mode.isoInstall, .installedDiskImport] {
            let cli = try ProductE2ECLI.parse([mode.rawValue, "--request", "/tmp/request.json", "--result", result])
            XCTAssertEqual(cli.mode, mode)
            XCTAssertEqual([cli.request.path, cli.result.path], ["/tmp/request.json", result])
        }
        XCTAssertThrowsError(try ProductE2ECLI.parse(["--windows-product-e2e", "--request", "relative", "--result", result]))
        try Data().write(to: URL(fileURLWithPath: result))
        defer { try? FileManager.default.removeItem(atPath: result) }
        XCTAssertThrowsError(try ProductE2ECLI.parse(["--windows-product-e2e", "--request", "/tmp/request.json", "--result", result]))
    }
}
