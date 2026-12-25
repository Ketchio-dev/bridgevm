import Darwin
import Foundation
import XCTest
@testable import BridgeVMControl

/// The socket between `bridgevm app` and the app, both ends real.
final class NativeRuntimeOwnerTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private var library: NativeRuntimeLibraryHandle!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("owner-" + UUID().uuidString)
        library = try .open(rootURL: root.appendingPathComponent("library"), create: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: NativeRuntimeSocketFolder(library: library.identity, create: true).path)
        try FileManager.default.removeItem(at: root)
    }

    private func start(_ owner: NativeRuntimeOwner) throws {
        try owner.start { call, _ in
            guard case let .stop(id, run, _) = call else { throw NativeRuntimeError.snapshotUnavailable }
            return NativeRuntimeReply<Bool>(reason: "\(id) \(run.processID)")
        }
    }
    private func ask(_ library: NativeRuntimeLibraryHandle, id: String = "개발-vm") throws -> String? {
        try NativeRuntimeClient.query(library: library, .stop(vmID: id, run: .init(token: "t", processID: 7), force: false),
                                      as: NativeRuntimeReply<Bool>.self).reason
    }

    func testOneAppOwnsALibraryAndAnswersThroughAnyPathToIt() throws {
        XCTAssertThrowsError(try ask(library)) { XCTAssertEqual($0 as? NativeRuntimeError, .ownerUnavailable) }
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("library"))
        let same = try NativeRuntimeLibraryHandle.open(rootURL: link, create: false)
        let owner = try NativeRuntimeOwner(library: library)
        try start(owner)
        XCTAssertEqual(try ask(same), "개발-vm 7")
        XCTAssertThrowsError(try NativeRuntimeOwner(library: same)) { XCTAssertEqual($0 as? NativeRuntimeError, .ownerBusy) }
        owner.close()
        XCTAssertThrowsError(try ask(library)) { XCTAssertEqual($0 as? NativeRuntimeError, .ownerUnavailable) }
        // A crashed app leaves its socket.
        let folder = try NativeRuntimeSocketFolder(library: library.identity, create: true)
        let stale = try NativeRuntimeSocket.make()
        XCTAssertEqual(folder.withAddress { Darwin.bind(stale, $0, $1) }, 0)
        Darwin.close(stale)
        XCTAssertThrowsError(try ask(library)) { XCTAssertEqual($0 as? NativeRuntimeError, .ownerUnavailable) }
        let next = try NativeRuntimeOwner(library: library)
        try start(next)
        XCTAssertEqual(try ask(library), "개발-vm 7")
        next.close()
    }

    func testABadRequestGetsNoAnswerAndTheNextOneDoes() throws {
        let owner = try NativeRuntimeOwner(library: library)
        defer { owner.close() }
        try start(owner)
        let folder = try NativeRuntimeSocketFolder(library: library.identity, create: false)
        for bytes in [Data("not json".utf8), Data("{}".utf8), Data(repeating: 0x20, count: 9_000)] {
            let fd = try NativeRuntimeSocket.make()
            defer { Darwin.close(fd) }
            let socket = try NativeRuntimeSocket.configure(fd, connecting: folder)
            try? socket.write(bytes)
            shutdown(fd, SHUT_WR)
            XCTAssertEqual((try? socket.readAll(limit: 10)) ?? Data(), Data())
        }
        for id in ["../vm", "..", ""] {
            XCTAssertThrowsError(try ask(library, id: id)) { XCTAssertEqual($0 as? NativeRuntimeError, .transportFailure) }
        }
        XCTAssertEqual(try ask(library), "개발-vm 7")
    }

    /// Another user of the Mac could have made the folder in /tmp.
    func testAFolderOthersCanOpenIsRefused() throws {
        let path = try NativeRuntimeSocketFolder(library: library.identity, create: true).path
        XCTAssertEqual(chmod(path, 0o755), 0)
        XCTAssertThrowsError(try NativeRuntimeOwner(library: library)) { XCTAssertEqual($0 as? NativeRuntimeError, .invalidEndpoint) }
        XCTAssertThrowsError(try ask(library)) { XCTAssertEqual($0 as? NativeRuntimeError, .invalidEndpoint) }
        XCTAssertEqual(chmod(path, 0o700), 0)
    }
}
