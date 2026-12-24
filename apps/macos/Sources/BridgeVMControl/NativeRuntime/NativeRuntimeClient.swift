import Darwin
import Foundation

/// A request to the running app, one per connection, and the answer it gets.
protocol NativeRuntimeCall: Codable, Sendable {
    associatedtype Reply: Codable
    var library: NativeRuntimeLibraryIdentity { get }
}
extension NativeRuntimeRequest: NativeRuntimeCall { typealias Reply = NativeRuntimeResponse }
extension NativeRuntimeControlRequest: NativeRuntimeCall { typealias Reply = NativeRuntimeControlResponse }
extension NativeRuntimeStartRequest: NativeRuntimeCall { typealias Reply = NativeRuntimeStartResponse }
extension NativeInstallControlRequest: NativeRuntimeCall { typealias Reply = NativeInstallControlResponse }
extension NativeRuntimeSettingsRequest: NativeRuntimeCall { typealias Reply = NativeRuntimeSettingsResponse }

enum NativeRuntimeClient {
    static func query<Call: NativeRuntimeCall>(rootURL: URL, request: Call) throws -> Call.Reply {
        let deadline = NativeRuntimeTransport.now + NativeRuntimeTransport.timeout
        let library = try NativeRuntimeLibraryHandle.open(rootURL: rootURL, create: false)
        guard request.library == library.identity else { throw NativeRuntimeError.libraryChanged }
        let endpoint = try NativeRuntimeEndpoint(library: library.identity, create: false)
        guard let identity = try endpoint.socketIdentity() else { throw NativeRuntimeError.ownerUnavailable }
        let fd = try NativeRuntimeTransport.socket()
        defer { Darwin.close(fd) }
        try NativeRuntimeTransport.connect(fd, path: endpoint.socketPath, deadline: deadline)
        try NativeRuntimeTransport.verifyPeer(fd)
        guard try endpoint.socketIdentity() == identity else { throw NativeRuntimeError.invalidEndpoint }
        try NativeRuntimeTransport.writeFrame(NativeRuntimeCodec.encode(request), to: fd,
            limit: NativeRuntimeCodec.maximumRequestBytes, deadline: deadline)
        let data = try NativeRuntimeTransport.readFrame(fd, limit: NativeRuntimeCodec.maximumResponseBytes,
                                                       deadline: deadline)
        return try NativeRuntimeCodec.decode(Call.Reply.self, from: data, limit: NativeRuntimeCodec.maximumResponseBytes)
    }
}
