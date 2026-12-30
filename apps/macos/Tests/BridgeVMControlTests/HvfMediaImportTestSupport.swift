import Foundation
import XCTest

enum HvfMediaImportTestSupport {
    static let legacySession: Data = {
        // A small version 1 session with no CPUs or devices and a 32-byte
        // firmware digest. It has no block checksums, but is still readable.
        func word(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var state = Data(count: 8 + 4 + 8)  // shape, disks, optical drive
        state += word(32) + Data(count: 32)
        state += Data(count: 8 + 4)  // guest counter and CPU count
        state += word(4) + Data(count: 4)  // empty register array
        state += word(0) + word(0)  // interrupt controller and devices
        let header = Data("BVMSUSP1".utf8) + word(6) + word(UInt64(state.count))
        return header + Data(count: 16384 - header.count) + Data("memory".utf8) + state
    }()

    /// The real helper, provided the way CI provides it: the harness exports the path that
    /// scripts/prepare-hvf-import-test-helper.sh built, and a plain `swift test` runs that
    /// script here once (cargo rebuilds a stale helper). Missing native coverage is a failure.
    static var helper: URL {
        if let url = prepared.url { return url }
        XCTFail(prepared.failure)
        return URL(fileURLWithPath: "/dev/null/snapshot_pair_cli")
    }

    private static let prepared: (url: URL?, failure: String) = {
        if let path = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_SNAPSHOT_HELPER"] {
            return (URL(fileURLWithPath: path).resolvingSymlinksInPath(), "")
        }
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = repository.appendingPathComponent("scripts/prepare-hvf-import-test-helper.sh")
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        process.standardOutput = output  // the helper's path; cargo reports on stderr
        guard (try? process.run()) != nil else { return (nil, "could not run \(script.path)") }
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0, !path.isEmpty else {
            return (nil, "snapshot_pair_cli was not built: \(script.path) exited \(process.terminationStatus)"
                + " (its cargo output is above); fix the build or set BRIDGEVM_TEST_SNAPSHOT_HELPER")
        }
        return (URL(fileURLWithPath: path).resolvingSymlinksInPath(), "")
    }()
}
