import Foundation
import XCTest
@testable import BridgeVMControl

final class HvfWindowsDriverPayloadFetchTests: XCTestCase {
    private let payloadFiles = [
        "network/netkvm.cat", "network/netkvm.inf", "network/netkvm.sys", "network/netkvmp.exe",
        "serial/vioser.cat", "serial/vioser.inf", "serial/vioser.sys",
        "storage/viostor.cat", "storage/viostor.inf", "storage/viostor.sys",
    ]

    func testBuildsTheExactPayloadAndManifestThenReusesTheVerifiedArchive() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.source()
        var percents: [Int] = []
        let prepared = try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache) { percents.append($0) }
        XCTAssertEqual(percents.last, 100)

        let payload = URL(fileURLWithPath: prepared.payloadDirectory)
        let entries = try FileManager.default.subpathsOfDirectory(atPath: payload.path)
        // Typed pieces: one long `+` chain is too slow for the CI compiler to type-check.
        var expectedEntries: [String] = ["network"]
        expectedEntries += Array(payloadFiles[0..<4])
        expectedEntries.append("serial")
        expectedEntries += Array(payloadFiles[4..<7])
        expectedEntries.append("storage")
        expectedEntries += Array(payloadFiles[7...])
        XCTAssertEqual(entries.sorted(), expectedEntries)
        for path in payloadFiles {
            let name = (path as NSString).lastPathComponent
            XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent(path)), Data("arm64 \(name)".utf8))
        }
        var expected = """
        schema\tbridgevm-windows-guest-payload-v1
        architecture\tarm64
        driver\tstorage\tstorage/viostor.inf\tstorage/viostor.cat\tstorage/viostor.sys
        driver\tserial\tserial/vioser.inf\tserial/vioser.cat\tserial/vioser.sys
        driver\tnetwork\tnetwork/netkvm.inf\tnetwork/netkvm.cat\tnetwork/netkvm.sys,network/netkvmp.exe

        """
        for path in payloadFiles {
            let digest = try XCTUnwrap(FileSHA256.hex(payload.appendingPathComponent(path).path))
            expected += "file\t\(path)\t\(digest)\n"
        }
        XCTAssertEqual(try String(contentsOfFile: prepared.manifestPath, encoding: .utf8), expected)
        XCTAssertNil(HvfWindowsOwnDrivers.problem(prepared))

        // A second click rebuilds from the kept archive without downloading again.
        try FileManager.default.removeItem(at: fixture.archive)
        try Data().write(to: payload.appendingPathComponent(".DS_Store"))
        XCTAssertEqual(try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache), prepared)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: payload.path).sorted(), entries.sorted())
    }

    @MainActor
    func testCLICreateCopiesTheDownloadedDriversIntoTheVM() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let iso = fixture.root.appendingPathComponent("synthetic.iso")
        try Data("synthetic iso".utf8).write(to: iso)
        let library = fixture.root.appendingPathComponent("library", isDirectory: true)
        let options = NativeCLICreateWindowsOptions(name: "Fetched", isoPath: iso.path, diskGiB: 64,
            memoryMiB: 6144, cpuCount: 2, resolution: .init(width: 1280, height: 800), networkEnabled: false)
        let drivers = try HvfWindowsDriverPayloadFetch.prepare(source: fixture.source(), root: fixture.cache)
        let result = try NativeCLICreateWindows.create(options, drivers: drivers, libraryRoot: library)
        let files = HvfWindowsInstallFiles(bundlePath: try NativeLibraryReader.readConfig(rootURL: library, id: result.id).bundlePath)
        XCTAssertEqual(try Data(contentsOf: files.driverManifest), try Data(contentsOf: URL(fileURLWithPath: drivers.manifestPath)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.drivers.appendingPathComponent("network/netkvm.sys").path))
        XCTAssertTrue(result.text(libraryRoot: library).contains("bridgevm app install \(result.id)"))
    }

    func testRefusesAnArchiveThatDoesNotMatchThePinnedSHA256() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var source = try fixture.source()
        source.sha256 = String(repeating: "0", count: 64)
        // An older build's curl partial, left by a quit mid-download, goes at the next fetch.
        let folder = fixture.cache.appendingPathComponent(source.name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: folder.appendingPathComponent(".download-\(UUID().uuidString).zip"))
        XCTAssertThrowsError(try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache)) { error in
            XCTAssertTrue((error as? HvfWindowsDriverPayloadFetch.Failure)?.message.contains("SHA-256") == true)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testAnHTTPErrorAndNoConnectionGetTheirOwnSentence() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for (name, message) in [("missing.zip", HvfWindowsDriverPayloadFetch.incompleteMessage),
                                ("offline.zip", HvfWindowsDriverPayloadFetch.unreachableMessage)] {
            let source = try fixture.stubbed(name)
            XCTAssertThrowsError(try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache)) { error in
                XCTAssertEqual((error as? HvfWindowsDriverPayloadFetch.Failure)?.message, message)
            }
            let folder = fixture.cache.appendingPathComponent(source.name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        }
    }

    func testFullDriveDuringTransferExplainsRecoveryAndRetryUsesTheCache() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.stubbed("full.zip")
        let folder = fixture.cache.appendingPathComponent(source.name)
        XCTAssertThrowsError(try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache)) {
            let failure = $0 as? HvfWindowsDriverPayloadFetch.Failure
            XCTAssertTrue(failure?.message.contains("Free up space") == true, "\($0)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        try FileManager.default.copyItem(at: fixture.archive, to: folder.appendingPathComponent("archive.zip"))
        let retry = try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache) { _ in
            XCTFail("The pinned archive is already cached")
        }
        XCTAssertNil(HvfWindowsOwnDrivers.problem(retry))
    }

    /// Closing the Create sheet cancels its fetch task.
    func testCancellingStopsTheDownloadAndLeavesNoPartialFile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.stubbed("stall.zip")
        let (percents, report) = AsyncStream.makeStream(of: Int.self)
        let fetch = Task.detached {
            try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache) { report.yield($0) }
        }
        for await _ in percents { break } // the first bytes arrived; the stub sends no more
        let folder = fixture.cache.appendingPathComponent(source.name)
        let during = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(during.count, 1)
        XCTAssertTrue(during.allSatisfy { $0.hasPrefix(".download-") }, "\(during)")
        fetch.cancel()
        do {
            _ = try await fetch.value
            XCTFail("A cancelled download must not finish")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    /// `create-windows --fetch-drivers` while the Create sheet (or a second CLI run) fetches the same drivers:
    /// the second fetch's cleanup deleted the partial file the first was still writing, so the first failed its
    /// SHA-256 check after the whole download. The second now waits for the first, then goes on.
    @MainActor
    func testASecondFetchLeavesTheDownloadInProgressAlone() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (percents, report) = AsyncStream.makeStream(of: Int.self)
        // Stalls as stall.zip does, in the folder of the archive the second fetch gets.
        let stalled = try fixture.stubbed(fixture.archive.lastPathComponent)
        let first = Task.detached {
            try HvfWindowsDriverPayloadFetch.prepare(source: stalled, root: fixture.cache) { report.yield($0) }
        }
        for await _ in percents { break } // its partial file exists and is being written
        let folder = fixture.cache.appendingPathComponent(stalled.name)
        let partial = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        // The other process: a plain thread, as the first fetch holds a cooperative pool thread.
        let source = try fixture.source()
        XCTAssertEqual(source.name, stalled.name)
        let secondDone = DispatchSemaphore(value: 0), second = SecondFetch()
        Thread {
            second.result = Result { try HvfWindowsDriverPayloadFetch.prepare(source: source, root: fixture.cache) }
            secondDone.signal()
        }.start()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(partial).path),
                      "the second fetch deleted the download in progress")
        first.cancel()
        let firstResult = await first.result
        XCTAssertThrowsError(try firstResult.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        let finished = await waitOffCooperativePool(secondDone, seconds: 10)
        XCTAssertTrue(finished)
        let prepared = try XCTUnwrap(second.result).get()
        XCTAssertNil(HvfWindowsOwnDrivers.problem(prepared))
    }

    private final class SecondFetch: @unchecked Sendable {
        var result: Result<HvfWindowsDriverPayloadFetch.Prepared, Error>?
    }

    /// Answers by file name: `missing.zip` with HTTP 404, `offline.zip` with no connection, and
    /// `stall.zip` with a first chunk and then nothing.
    private final class DownloadStub: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            guard let url = request.url, let client else { return }
            if url.lastPathComponent == "offline.zip" {
                return client.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            }
            let status = url.lastPathComponent == "missing.zip" ? 404 : 200
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data(repeating: 0x3c, count: 4096))
            if url.lastPathComponent == "full.zip" {
                return client.urlProtocol(self, didFailWithError: CocoaError(.fileWriteOutOfSpace))
            }
            if status == 404 { client.urlProtocolDidFinishLoading(self) }
        }
    }

    private struct Fixture {
        let root: URL
        let archive: URL
        var cache: URL { root.appendingPathComponent("cache", isDirectory: true) }

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("driver-fetch-\(UUID().uuidString)", isDirectory: true)
            archive = root.appendingPathComponent("virtio-test.zip")
            let tree = root.appendingPathComponent("tree", isDirectory: true)
            let names = ["viostor.inf", "viostor.cat", "viostor.sys", "vioser.inf", "vioser.cat", "vioser.sys",
                         "netkvm.inf", "netkvm.cat", "netkvm.sys", "netkvmp.exe",
                         "netkvmco.exe", "viostor.pdb", "viogpudo.sys"]
            for folder in ["Win11/ARM64", "Win11/amd64", "Win10/ARM64"] {
                let directory = tree.appendingPathComponent(folder, isDirectory: true)
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let tag = folder == "Win11/ARM64" ? "arm64" : "decoy"
                for name in names { try Data("\(tag) \(name)".utf8).write(to: directory.appendingPathComponent(name)) }
            }
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = tree
            zip.arguments = ["-q", "-r", "-X", archive.path, "Win11", "Win10"]
            try zip.run()
            zip.waitUntilExit()
            XCTAssertEqual(zip.terminationStatus, 0)
        }

        func source() throws -> HvfWindowsDriverPayloadFetch.Source {
            let size = try XCTUnwrap(archive.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            let digest = try XCTUnwrap(FileSHA256.hex(archive.path))
            return .init(url: archive.absoluteString, bytes: size, sha256: digest, folder: "Win11/ARM64/")
        }

        func stubbed(_ name: String) throws -> HvfWindowsDriverPayloadFetch.Source {
            var source = try source()
            source.url = "https://downloads.invalid/\(name)"
            source.configuration = .ephemeral
            source.configuration.protocolClasses = [DownloadStub.self]
            return source
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
