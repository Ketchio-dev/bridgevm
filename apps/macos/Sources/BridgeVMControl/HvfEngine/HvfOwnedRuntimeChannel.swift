import Darwin
import Foundation

enum HvfOwnedRuntimeChannelEvent: Sendable {
    case message(HvfOwnedRuntimeEvent)
    case eof
    case failed(HvfOwnedRuntimeProtocolError)
}

/// The runner's stdin and stdout. Closing its stdin is what tells it the app is gone.
final class HvfOwnedRuntimeChannel: @unchecked Sendable {
    let input = Pipe()
    let output = Pipe()
    let events: AsyncStream<HvfOwnedRuntimeChannelEvent>
    private let continuation: AsyncStream<HvfOwnedRuntimeChannelEvent>.Continuation
    private let lock = NSLock()
    private var closed = false
    private var stopSent = false

    init() throws {
        (events, continuation) = AsyncStream<HvfOwnedRuntimeChannelEvent>.makeStream()
        for handle in [input.fileHandleForWriting, output.fileHandleForReading] {
            guard fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw HvfOwnedRuntimeProtocolError.ioFailure }
        }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw HvfOwnedRuntimeProtocolError.ioFailure
        }
    }

    func attach(to process: Process) { process.standardInput = input; process.standardOutput = output }

    func start(helloFrame: Data) {
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let buffer = Buffer(), continuation = continuation
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            buffer.data.append(chunk)
            do {
                while let body = try HvfOwnedRuntimeCodec.takeFrame(from: &buffer.data) {
                    continuation.yield(.message(try HvfOwnedRuntimeCodec.decode(HvfOwnedRuntimeEvent.self, payload: body)))
                }
                guard chunk.isEmpty else { return }
                continuation.yield(buffer.data.isEmpty ? .eof : .failed(.invalidFrame))
            } catch { continuation.yield(.failed(error as? HvfOwnedRuntimeProtocolError ?? .ioFailure)) }
            handle.readabilityHandler = nil
            continuation.finish()
        }
        lock.lock(); defer { lock.unlock() }
        if !closed { write(helloFrame) }
    }

    func sendStop(_ message: HvfOwnedRuntimeStop) throws {
        let frame = try HvfOwnedRuntimeCodec.frame(message)
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw HvfOwnedRuntimeProtocolError.channelClosed }
        guard !stopSent else { return }
        stopSent = true
        write(frame)
    }

    /// Frames are far smaller than the pipe, so this never waits. A runner that is already gone
    /// says so on its output, where its COMPLETE may still be waiting to be read.
    private func write(_ frame: Data) { try? input.fileHandleForWriting.write(contentsOf: frame) }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        output.fileHandleForReading.readabilityHandler = nil
        continuation.finish()
    }

    /// Only the output's serial readability handler touches it.
    private final class Buffer: @unchecked Sendable { var data = Data() }

    deinit { close() }
}
