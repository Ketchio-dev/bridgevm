import Foundation

enum NativeRuntimeCodec {
    static let requestSchema = "bridgevm.app-runtime-request.v1"
    static let responseSchema = "bridgevm.app-runtime.v1"
    static let scope = "app-observation"
    static let maximumRequestBytes = 8_192
    static let maximumResponseBytes = 65_536

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Both ends are our own binary: unknown fields, key order and spacing are not errors.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, limit: Int) throws -> T {
        guard !data.isEmpty, data.count <= limit else { throw NativeRuntimeError.invalidMessage }
        do { return try JSONDecoder().decode(type, from: data) } catch { throw NativeRuntimeError.invalidMessage }
    }
}
