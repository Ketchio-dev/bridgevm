import XCTest
@testable import BridgeVMControl

final class HvfCloneLeaseFailureTests: XCTestCase {
    private final class Fixture {
        let root = LibraryDeletionTestDirectory.temporary
            .appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        var library: URL { root.appendingPathComponent("library") }
        var source: URL { root.appendingPathComponent("source.bundle") }
        var copied: URL { library.appendingPathComponent("copy/bundle.vmbridge") }
        var config: VMConfig {
            VMConfig(id: "source", name: "Source", displayName: "Source",
                backendKind: "hvf-engine", bootMode: nil, bundlePath: source.path,
                runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "",
                sshUser: "", leasesPath: "", guestName: "source", displayWidth: 800, displayHeight: 600)
        }
        init() throws {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: source.appendingPathComponent("disks"), withIntermediateDirectories: true)
                try fm.createDirectory(at: source.appendingPathComponent("metadata"), withIntermediateDirectories: true)
                try fm.createDirectory(at: library, withIntermediateDirectories: true)
                try Data("source-disk".utf8).write(to: source.appendingPathComponent("disks/hvf-target.raw"))
                try Data("source-vars".utf8).write(to: source.appendingPathComponent("metadata/hvf-vars.fd"))
            } catch { try? fm.removeItem(at: root); throw error }
        }
        deinit { try? FileManager.default.removeItem(at: root) }
        func session(exitStatus: Int) throws -> HvfMediaLeaseSession {
            let executable = root.appendingPathComponent("helper")
            let script = "#!/bin/sh\nprintf 'bridgevm-media-lease-v1\\n'\nread command\nexit \(exitStatus)\n"
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            return try HvfMediaLeaseSession(executable: executable,
                disk: source.appendingPathComponent("disks/hvf-target.raw").path,
                vars: source.appendingPathComponent("metadata/hvf-vars.fd").path)
        }
        func assertOnlySourceRemains() throws {
            XCTAssertTrue(VMLibrary.list(rootURL: library).isEmpty)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: library.path).isEmpty)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("disks/hvf-target.raw")), Data("source-disk".utf8))
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("metadata/hvf-vars.fd")), Data("source-vars".utf8))
        }
    }

    func testCustomFolderGetsAnIndependentCopyAndOnlyThatCopyIsRemovedOnFailure() throws {
        let f = try Fixture()
        let storage = f.root.appendingPathComponent("VM copies")
        let occupied = storage.appendingPathComponent("copy")
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        let copied = storage.appendingPathComponent("copy-2/bundle.vmbridge")
        var reachedCopy = false
        let result = VMLibrary.cloneWindowsHVF(name: "Copy", template: f.config, storageDir: storage,
                                               libraryRoot: f.library, afterCopy: {
            reachedCopy = true
            let disk = copied.appendingPathComponent("disks/hvf-target.raw")
            XCTAssertEqual(try? Data(contentsOf: disk), Data("source-disk".utf8))
            XCTAssertEqual(try? Data(contentsOf: copied.appendingPathComponent("metadata/hvf-vars.fd")), Data("source-vars".utf8))
            try? Data("independent".utf8).write(to: disk)
            return false // stop before key custody
        })
        XCTAssertTrue(reachedCopy)
        XCTAssertNil(result)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.path), ["copy"])
        try f.assertOnlySourceRemains()
    }

    func testCancelAfterCopyDiscardsTheReservationBeforePreparingANewIdentity() throws {
        let f = try Fixture(), keys = VTPMDeletionTestKeyStore(), job = VMCloneJob()
        let result = VMLibrary.cloneWindowsHVF(name: "Copy", template: f.config, libraryRoot: f.library,
                                               keyStore: keys, job: job, afterCopy: {
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.copied.appendingPathComponent("disks/hvf-target.raw").path))
            job.cancel()
            return true
        })
        XCTAssertTrue(job.isCancelled)
        XCTAssertNil(result)
        XCTAssertTrue(keys.calls.isEmpty)
        try f.assertOnlySourceRemains()
    }

    func testReleaseFailureRemovesCopiedCloneBeforePublication() throws {
        try assertFailedSessionCleansCopy(abortBeforeValidation: false)
    }

    func testAbortedOwnerRemovesCopiedCloneBeforePublication() throws {
        try assertFailedSessionCleansCopy(abortBeforeValidation: true)
    }

    private func assertFailedSessionCleansCopy(abortBeforeValidation: Bool) throws {
        let fixture = try Fixture()
        let session = try fixture.session(exitStatus: 7)
        var validated = false
        let result: VMConfig? = HvfMediaLeaseSession.copyWhileOwned(session: session) { validate in
            VMLibrary.cloneWindowsHVF(name: "Copy", template: fixture.config, libraryRoot: fixture.library, afterCopy: {
                validated = true
                XCTAssertEqual(try? Data(contentsOf: fixture.copied.appendingPathComponent("disks/hvf-target.raw")), Data("source-disk".utf8))
                XCTAssertTrue(VMLibrary.list(rootURL: fixture.library).isEmpty)
                if abortBeforeValidation { session.abort() }
                return validate()
            })
        }
        XCTAssertTrue(validated)
        XCTAssertNil(result)
        try fixture.assertOnlySourceRemains()
        XCTAssertThrowsError(try session.finish())
    }

    func testCoreRefusalDoesNotSkipOwnershipCleanup() throws {
        let fixture = try Fixture()
        let session = try fixture.session(exitStatus: 0)
        var invalid = fixture.config
        invalid.installPending = true
        var validated = false
        let result: VMConfig? = HvfMediaLeaseSession.copyWhileOwned(session: session) { validate in
            VMLibrary.cloneWindowsHVF(name: "Copy", template: invalid, libraryRoot: fixture.library, afterCopy: {
                validated = true
                return validate()
            })
        }
        XCTAssertFalse(validated)
        XCTAssertNil(result)
        try fixture.assertOnlySourceRemains()
        XCTAssertThrowsError(try session.finish())
    }
}
