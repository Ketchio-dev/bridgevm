import Darwin
import Foundation
import XCTest
@testable import BridgeVMControl
@testable import BridgeVMRuntimeIO

final class HvfControlFileAppendTests: XCTestCase {
    func testAWriterThatOpenedTheFileFirstKeepsAnothersCommand() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = root.appendingPathComponent("agent.ctl")
        try Data("existing\n".utf8).write(to: control)
        try HvfControlFileAppend.append(Data("KEYINPUT fixture enter\n".utf8), to: control) { descriptor, bytes, count in
            try? HvfControlFileAppend.appendLine("shutdown.exe /s /t 0", to: control.path)
            return Darwin.write(descriptor, bytes, count)
        }
        XCTAssertEqual(try String(contentsOf: control, encoding: .utf8),
                       "existing\nshutdown.exe /s /t 0\nKEYINPUT fixture enter\n")
    }

    func testFirstWritersKeepEveryCommand() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = root.appendingPathComponent("new/agent.ctl")
        let commands = (1...8).map { "KEYINPUT test\($0) enter" }
        DispatchQueue.concurrentPerform(iterations: commands.count) { i in
            do { try HvfControlFileAppend.appendLine(commands[i], to: control.path) }
            catch { XCTFail("Append failed \(error)") }
        }
        let contents = try String(contentsOf: control, encoding: .utf8)
        XCTAssertEqual(contents.split(separator: "\n").map(String.init).sorted(), commands.sorted())
        XCTAssertTrue(contents.hasSuffix("\n"))
    }

    func testPartialOrFailedWriteIsRefusedWithoutRetry() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let control = root.appendingPathComponent("agent.ctl")
        try Data("existing\n".utf8).write(to: control)
        var calls = 0
        XCTAssertThrowsError(try HvfControlFileAppend.append(Data("KEYINPUT fixture enter\n".utf8), to: control) {
            descriptor, bytes, _ in
            calls += 1
            return Darwin.write(descriptor, bytes, 3)
        })
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try String(contentsOf: control, encoding: .utf8), "existing\nKEY")
        XCTAssertThrowsError(try HvfControlFileAppend.append(Data("must not replay\n".utf8), to: control) { _, _, _ in
            calls += 1
            errno = EIO
            return -1
        })
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(try String(contentsOf: control, encoding: .utf8), "existing\nKEY")
    }

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("control-append-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}
