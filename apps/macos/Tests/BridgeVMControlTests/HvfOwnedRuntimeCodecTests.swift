import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfOwnedRuntimeCodecTests: XCTestCase {
    static var fixtures: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/owned-runtime-v1")
    }
    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent(name + ".json"))
    }
    static func event(_ name: String) throws -> HvfOwnedRuntimeEvent {
        try HvfOwnedRuntimeCodec.decode(HvfOwnedRuntimeEvent.self, payload: data(name))
    }

    /// The frames the Rust runner's own tests read and write.
    func testSharedGoldenPayloadsMatchTheOwnersFrames() throws {
        func object(_ data: Data) throws -> NSDictionary {
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return fields.filter { !($0.value is NSNull) } as NSDictionary
        }
        let digest = String(repeating: "a", count: 64), token = "12345678-1234-4234-8234-123456789abc"
        for name in ["hello-no-key", "hello-synthetic-key"] {
            let golden = try object(Self.data(name))
            let hello = HvfOwnedRuntimeHello(runToken: token, manifestSHA256: digest, keyHex: golden["keyHex"] as? String)
            XCTAssertEqual(try object(JSONEncoder().encode(hello)), golden)
        }
        let golden = try object(Self.data("stop"))
        let stop = HvfOwnedRuntimeStop(runToken: token, operationID: try XCTUnwrap(golden["operationID"] as? String))
        XCTAssertEqual(try object(JSONEncoder().encode(stop)), golden)
    }

    func testFragmentedFramesBoundsAndTwoFrameDrain() throws {
        let payload = try Self.data("stop")
        let full = Data([0, 0, 0, UInt8(payload.count)]) + payload
        for split in 0..<full.count {
            var buffer = Data(full.prefix(split))
            XCTAssertNil(try HvfOwnedRuntimeCodec.takeFrame(from: &buffer))
            buffer.append(full.dropFirst(split))
            XCTAssertEqual(try HvfOwnedRuntimeCodec.takeFrame(from: &buffer), payload)
            XCTAssertTrue(buffer.isEmpty)
        }
        var buffer = full + full
        XCTAssertNotNil(try HvfOwnedRuntimeCodec.takeFrame(from: &buffer))
        XCTAssertNotNil(try HvfOwnedRuntimeCodec.takeFrame(from: &buffer))
        XCTAssertTrue(buffer.isEmpty)
        for bytes: [UInt8] in [[0, 0, 0, 0], [0, 0, 32, 1], [255, 255, 255, 255]] {
            var invalid = Data(bytes)
            XCTAssertThrowsError(try HvfOwnedRuntimeCodec.takeFrame(from: &invalid))
        }
    }
}
