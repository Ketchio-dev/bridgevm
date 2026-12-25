import Darwin
import Foundation

/// What hvf-runner says about its run, one JSON line each (`Event` in runners/hvf-runner/src/launch_spec.rs).
enum HvfOwnedRunEvent: Decodable, Equatable, Sendable {
    /// The media is leased and the run begins.
    case ready
    case helperStarted(pid: Int32, generation: UInt64)
    case helperReaped
    /// The last one: its children are gone and the media is free. `failure` ended the run, if not Windows or a stop.
    case complete(failure: String?)
}

/// The runner's stdin and stdout. It gets the vTPM key first and any byte after that is a stop. Closing its stdin
/// tells it the app is gone.
@MainActor
final class HvfOwnedRuntimeChannel {
    private let input = Pipe(), output = Pipe()

    /// Before the runner starts, on any thread.
    nonisolated init(attachedTo process: Process) {
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input; process.standardOutput = output
    }

    /// The runner's events, until it closes its output.
    func start(key: Data?) -> AsyncStream<HvfOwnedRunEvent> {
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        if let key { send(key) }
        let output = output.fileHandleForReading
        return AsyncStream { continuation in
            let buffer = Buffer()
            output.readabilityHandler = { handle in
                let chunk = handle.availableData
                buffer.data.append(chunk)
                while let end = buffer.data.firstIndex(of: 0x0A) {
                    if let event = try? JSONDecoder().decode(HvfOwnedRunEvent.self, from: buffer.data[..<end]) {
                        continuation.yield(event)
                    }
                    buffer.data = Data(buffer.data[(end + 1)...])
                }
                if chunk.isEmpty { handle.readabilityHandler = nil; continuation.finish() }
            }
        }
    }

    /// Only the output's serial readability handler touches it.
    private final class Buffer: @unchecked Sendable { var data = Data() }

    func sendStop() { send(Data("stop\n".utf8)) }

    /// A runner that is already gone says so on its output.
    private func send(_ data: Data) { try? input.fileHandleForWriting.write(contentsOf: data) }

    nonisolated func close() { try? input.fileHandleForWriting.close() }

    deinit { close() }
}
