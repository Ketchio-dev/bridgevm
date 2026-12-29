import Darwin
import XCTest
@testable import BridgeVMControl

final class LibraryVMUsageTests: XCTestCase {
    func testCPUCountsWholeMacCoresWithoutMixingHelperLifetimes() throws {
        let first = LibraryVMUsage(processStart: 2, time: 10, cpuTime: 3, footprint: 1000)
        let twoCores = LibraryVMUsage(processStart: 2, time: 110, cpuTime: 203, footprint: 1024)
        XCTAssertEqual(twoCores.cpuPercent(since: first), 200)
        let replacement = LibraryVMUsage(processStart: 12, time: 110, cpuTime: 100, footprint: 1024)
        XCTAssertNil(replacement.cpuPercent(since: first))
        let sample = try XCTUnwrap(LibraryVMUsage.read(getpid()))
        XCTAssertGreaterThan(sample.footprint, 0)
        XCTAssertGreaterThan(sample.cpuTime, 0)
        XCTAssertGreaterThan(sample.time, sample.processStart)
    }
}
