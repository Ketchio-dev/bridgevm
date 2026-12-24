import Foundation

/// JSON behind a big-endian length. The runner is our own binary: unknown fields, key order and spacing are not errors.
enum HvfOwnedRuntimeCodec {
    static let maximumPayload = 8192

    static func decode<T: Decodable>(_ type: T.Type, payload data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw HvfOwnedRuntimeProtocolError.invalidEvent }
    }

    static func frame<T: Encodable>(_ value: T) throws -> Data {
        let body = try JSONEncoder().encode(value)
        return withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    }

    static func takeFrame(from buffer: inout Data) throws -> Data? {
        guard buffer.count >= 4 else { return nil }
        let length = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= maximumPayload else { throw HvfOwnedRuntimeProtocolError.invalidFrame }
        guard buffer.count >= 4 + length else { return nil }
        let body = Data(buffer.dropFirst(4).prefix(length))
        buffer.removeFirst(4 + length)
        return body
    }
}
