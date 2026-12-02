#if canImport(AppKit)
import Darwin
import Dispatch
import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfFramebufferWriterTakeoverTests: XCTestCase {
    func testQueuedRequestIsDroppedAfterSameInodeTakeoverAndRequestsResume() async throws {
        let root = LibraryDeletionTestDirectory.temporary.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("display.fb")
        let marker = HvfFramebufferFrameRequester.marker
        var frame = Data(count: 68)
        let words: [(Int, UInt32)] = [(0, 0x4256_4642), (4, 1), (8, 1), (12, 1), (16, 4), (24, 2), (40, marker)]
        for (offset, value) in words {
            var word = value.littleEndian
            withUnsafeBytes(of: &word) { frame.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        try frame.write(to: path)
        let mapping = try XCTUnwrap(HvfFramebufferMapping(path: path.path))
        let writer = try FileHandle(forWritingTo: path)
        defer { try? writer.close() }
        let sender = DispatchQueue(label: "test.bridgevm.frame-request-takeover")
        let writes = Writes()
        let requester = HvfFramebufferFrameRequester(queue: sender) { descriptor, time in
            var word = time.littleEndian
            _ = withUnsafeBytes(of: &word) { Darwin.pwrite(descriptor, $0.baseAddress, $0.count, 32) }
            writes.append(time)
        }

        func setMarker(_ value: UInt32) throws {
            var word = value.littleEndian
            try writer.seek(toOffset: 40)
            try writer.write(contentsOf: withUnsafeBytes(of: &word) { Data($0) })
        }
        func offer(_ timestamp: UInt64) {
            requester.clock = { timestamp }
            requester.post(mapping, path: path.path)
        }
        func requestWord() throws -> UInt64 {
            try Data(contentsOf: path)[32..<40].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        func waitForRequest(_ expected: UInt64) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while try requestWord() != expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(try requestWord(), expected)
        }
        func drainSender() async {
            let drained = DispatchSemaphore(value: 0)
            sender.async { drained.signal() }
            let finished = await waitOffCooperativePool(drained, seconds: 2)
            XCTAssertTrue(finished, "the serial sender did not drain")
        }

        // Let the source start and the sender acquire its lease before testing a same-inode takeover.
        offer(1)
        try await waitForRequest(1)
        await drainSender()

        do {
            sender.suspend()
            defer { sender.resume() }
            offer(2)
            try setMarker(0)
            XCTAssertFalse(requester.answers(mapping))
        }
        await drainSender()
        XCTAssertEqual(try requestWord(), 1, "do not send the queued request to virtio on the same inode")

        try setMarker(marker)
        do {
            sender.suspend()
            defer { sender.resume() }
            offer(3)
            offer(4)
        }
        try await waitForRequest(4)
        await drainSender()

        do {
            sender.suspend()
            defer { sender.resume() }
            offer(5)
            try writer.truncate(atOffset: 44)  // The marker survives, but the framebuffer header does not.
        }
        await drainSender()
        XCTAssertEqual(try requestWord(), 4, "a truncated framebuffer must not receive a queued request")
        XCTAssertEqual(writes.timestamps, [1, 4], "drop invalid requests and coalesce to the latest tick")
    }

    private final class Writes: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [UInt64] = []
        var timestamps: [UInt64] { lock.withLock { stored } }
        func append(_ timestamp: UInt64) { lock.withLock { stored.append(timestamp) } }
    }
}
#endif
