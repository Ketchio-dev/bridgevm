import Foundation
import XCTest
@testable import BridgeVMControl

final class NativeRuntimeCodecTests: XCTestCase {
    private func request(saved: NativeRuntimeSavedConfiguration = .init(state: .missing, digest: nil)) -> NativeRuntimeRequest {
        NativeRuntimeRequest(schema: NativeRuntimeCodec.requestSchema, operation: "status",
            requestID: UUID().uuidString,
            library: .init(canonicalPath: "/private/tmp/library", device: 1, inode: 2, uid: 501),
            vmID: "개발-vm", savedConfiguration: saved)
    }

    func testRoundTripToleratesFormattingAndUnknownFieldsWithinTheSizeLimit() throws {
        let input = request()
        let bytes = try NativeRuntimeCodec.encode(input)
        XCTAssertEqual(try NativeRuntimeCodec.decode(NativeRuntimeRequest.self, from: bytes, limit: 8192), input)
        let text = String(decoding: bytes, as: UTF8.self)
        let variants = [" " + text, text.replacingOccurrences(of: "{", with: "{\"unknown\":0,", range: text.startIndex..<text.index(after: text.startIndex)),
            text.replacingOccurrences(of: "\"state\":\"missing\"", with: "\"digest\":null,\"state\":\"missing\"")]
        for value in variants {
            XCTAssertEqual(try NativeRuntimeCodec.decode(NativeRuntimeRequest.self, from: Data(value.utf8), limit: 8192), input)
        }
        XCTAssertThrowsError(try NativeRuntimeCodec.decode(NativeRuntimeRequest.self, from: bytes, limit: bytes.count - 1))
    }
}
