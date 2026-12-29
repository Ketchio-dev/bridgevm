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

    func testInterruptedExternalDuplicateRevealsItsCopyNotAnEmptyLibraryEntry() throws {
        let f = try Fixture(), fm = FileManager.default
        let storage = f.root.appendingPathComponent("VM copies")
        let destination = storage.appendingPathComponent("copy")
        let entry = f.library.appendingPathComponent("copy")
        let parked = f.root.appendingPathComponent("parked")
        // Set aside the reservation as it stands before publication, so the scan sees
        // what would survive a Force Quit rather than the result of cancellation.
        XCTAssertNil(VMLibrary.cloneWindowsHVF(name: "Copy", template: f.config, storageDir: storage,
            libraryRoot: f.library, keyStore: VTPMDeletionTestKeyStore(), afterCopy: {
                do { try fm.moveItem(at: entry, to: parked) } catch { XCTFail("\(error)") }
                return false
            }))
        try fm.moveItem(at: parked, to: entry)
        let scan = VMLibrary.scan(rootURL: f.library)
        XCTAssertTrue(scan.configs.isEmpty)
        let issue = try XCTUnwrap(scan.issues.first)
        XCTAssertEqual(issue.entry.resolvingSymlinksInPath().path, entry.resolvingSymlinksInPath().path)
        XCTAssertEqual(issue.revealURL.path, destination.path)
        XCTAssertEqual(issue.displayPath, destination.path)
        XCTAssertFalse(issue.message.contains("Trash"))

        // The same mount point and name may now belong to someone else's folder.
        try fm.moveItem(at: destination, to: parked)
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let replaced = try XCTUnwrap(VMLibrary.scan(rootURL: f.library).issues.first)
        XCTAssertEqual(replaced.revealURL, issue.entry)
        XCTAssertFalse(replaced.message.contains("Trash"))
        XCTAssertEqual(try Data(contentsOf: parked.appendingPathComponent("bundle.vmbridge/disks/hvf-target.raw")),
                       Data("source-disk".utf8))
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

    /// The memory's TPM state is sealed with the original's key: restored in the duplicate, it could not start.
    func testAWindowsDuplicateStartsAfterRestoringACopiedLiveSnapshot() throws {
        for linux in [false, true] {
            let f = try Fixture(), keys = VTPMDeletionTestKeyStore()
            var config = f.config
            config.bootMode = linux ? HvfLinuxGuest.bootMode : "windows-hvf"
            func snapshot(_ bundle: URL) -> URL { HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("20261224-120000.snapshot") }
            let source = snapshot(f.source)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: source.appendingPathComponent("manifest.json"))
            XCTAssertNil(CloneWindowsHVFSheet.snapshotNote(for: config))
            try Data("memory".utf8).write(to: HvfLiveSnapshot.stateFile(source))
            if !linux { try Data("pcrs".utf8).write(to: HvfLiveSnapshot.tpmFile(source)) }
            XCTAssertEqual(CloneWindowsHVFSheet.snapshotNote(for: config) == nil, linux)

            let copy = try XCTUnwrap(VMLibrary.cloneWindowsHVF(name: "Copy", template: config, libraryRoot: f.library, keyStore: keys))
            XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: f.source).map(\.live), [true], "the original keeps its memory")
            XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: f.copied).map(\.live), [linux])
            XCTAssertFalse(FileManager.default.fileExists(atPath: HvfLiveSnapshot.tpmFile(snapshot(f.copied)).path))
            let notice = HvfLiveSnapshot.restoreMemory(snapshot: snapshot(f.copied), bundle: f.copied, rollback: false, hasDataDisks: false)
            XCTAssertEqual(notice, linux ? nil : HvfLiveSnapshot.memoryLost)
            XCTAssertEqual(HvfSuspend.isSuspended(bundlePath: f.copied.path), linux)
            let engine = try XCTUnwrap(HvfEngineConfig.libraryVM(copy, rootURL: f.library))
            XCTAssertNoThrow(try VTPMRuntimeKey.withKey(for: engine, provider: keys) { _ in })
        }
    }

    /// A drive pulled after the duplicate was shown as finished could hold only part of its disk.
    func testADuplicateIsOnItsDriveBeforeItIsListedAndAFailureOrCancelLeavesNothing() throws {
        let f = try Fixture(), storage = f.root.appendingPathComponent("drive")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let bundle = storage.appendingPathComponent("copy/bundle.vmbridge")
        let disk = bundle.appendingPathComponent("disks/hvf-target.raw")
        func duplicate(job: VMCloneJob = VMCloneJob(), sync: (URL) throws -> Void) -> VMConfig? {
            VMLibrary.cloneWindowsHVF(name: "Copy", template: f.config, storageDir: storage, libraryRoot: f.library,
                                      keyStore: VTPMDeletionTestKeyStore(), job: job, sync: sync)
        }
        func assertNothingLeft() throws {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storage.path), [])
            try f.assertOnlySourceRemains()
        }
        for failing in ["/disks/hvf-target.raw", "/metadata/vtpm-lifecycle"] {
            XCTAssertNil(duplicate { if $0.path == bundle.path + failing { throw POSIXError(.EIO) } }, failing)
            try assertNothingLeft()
        }

        let job = VMCloneJob()
        var afterCancel = 0
        XCTAssertNil(duplicate(job: job) { _ in
            if job.isCancelled { afterCancel += 1 }
            job.cancel()
        })
        XCTAssertTrue(job.isCancelled)
        XCTAssertEqual(afterCancel, 0)
        try assertNothingLeft()

        // The new TPM folder is made after the copy: without it on the drive, the copy would hold the original's TPM.
        var synced: [String] = []
        XCTAssertNotNil(duplicate {
            XCTAssertTrue(VMLibrary.list(rootURL: f.library).isEmpty)
            synced.append($0.path)
        })
        XCTAssertTrue(synced.contains(disk.path))
        XCTAssertTrue(synced.contains { $0.contains("/metadata/vtpm-lifecycle/clone-reset-") })
        XCTAssertEqual(synced.last, storage.path)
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
