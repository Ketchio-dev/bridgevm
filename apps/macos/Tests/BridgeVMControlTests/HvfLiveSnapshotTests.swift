import XCTest
@testable import BridgeVMControl

/// A snapshot of a running Windows: `SAVE` on input.ctl, the probe's `BVSAVE` line, and the memory that a restore
/// hands to the next start. The files are what the probe writes; the snapshot helper is the real one.
@MainActor
final class HvfLiveSnapshotTests: XCTestCase {
    func testARunningVMIsSavedAndARestoreContinuesIt() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("live-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let library = root.appendingPathComponent("library"), repo = root.appendingPathComponent("repo")
        let bundle = library.appendingPathComponent("live-vm/bundle.vmbridge")
        let disk = bundle.appendingPathComponent("disks/hvf-target.raw"), vars = bundle.appendingPathComponent("metadata/hvf-vars.fd")
        let helper = repo.appendingPathComponent("target/release/examples/snapshot_pair_cli")
        let tpm = HvfLiveSnapshot.savedTPM(bundle: bundle)
        for file in [disk, vars, helper, tpm] {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data(repeating: 7, count: 128).write(to: disk)
        try Data(repeating: 9, count: 16).write(to: vars)
        try files.copyItem(at: HvfMediaImportTestSupport.helper, to: helper)
        let config = try XCTUnwrap(HvfEngineConfig.libraryVM(VMConfig(
            id: "live-vm", name: "Live VM", displayName: "Live VM", backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: bundle.path, runnerPath: "", launchSpecPath: "",
            handoffPath: "", sshKeyPath: "", sshUser: "", leasesPath: "", guestName: "Windows",
            displayWidth: 1280, displayHeight: 800, installPending: false, memMiB: 6144,
            cpuCount: 4, experimental3DAllowed: false), rootURL: library))
        let session = HvfEngineSession(config: config, repoRoot: repo) { _ in false }
        let evidence = URL(fileURLWithPath: config.evidenceDir), input = evidence.appendingPathComponent("input.ctl")
        try files.createDirectory(at: evidence, withIntermediateDirectories: true)
        try Data().write(to: input)
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        XCTAssertTrue(session.liveSnapshotAvailable)

        let staging = HvfLiveSnapshot.stagingURL(bundle: bundle)
        let model = session.snapshotModel
        let display = HvfDisplayWindowState(session: session)
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).takesSnapshot)
        session.guestToolsDriveAttached = true
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).takesSnapshot)
        display.perform(.takeSnapshot)
        XCTAssertFalse(model.busy)
        session.guestToolsDriveAttached = false
        let stale = try XCTUnwrap(session.takeQuickSnapshot())
        session.guestBootChanged()
        session.connectionState = .stopped
        await stale.value
        XCTAssertTrue(model.failed)
        XCTAssertEqual(try Data(contentsOf: input), Data(), "no save request to a stopped guest")
        XCTAssertTrue(HvfWindowsSnapshotStore.list(bundle: bundle).isEmpty, "no powered-off fallback")
        session.connectionState = .booting
        XCTAssertNil(session.quickSnapshotNotice)
        func create(_ reply: String) async throws {
            let work = model.create { try await session.runSnapshot($0, configuration: config, name: "Open work") }
            for _ in 0..<200 where session.liveSaveReply == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(try String(contentsOf: input, encoding: .utf8).hasSuffix("SAVE \(staging.path)\n"))
            XCTAssertTrue(session.preparingSnapshot, "a Quit waits")
            session.liveSaveReported(reply)
            await work?.value
            XCTAssertFalse(files.fileExists(atPath: staging.path))
            XCTAssertFalse(session.preparingSnapshot)
        }
        try await create("BVSAVE failed: the VM's drive can't clone files")
        XCTAssertTrue(model.status?.contains("Check that the VM is on an APFS drive with free space") == true)
        try await create("BVSAVE failed: a VM with 3D graphics can't be suspended")
        XCTAssertEqual(model.status, "With 3D graphics on, shut down Windows before creating a snapshot.")

        // Without an answer it goes on, however long, until the VM stops: a retry would write to the same folder.
        let silent = model.create { try await session.runSnapshot($0, configuration: config, name: "Open work") }
        for _ in 0..<200 where session.liveSaveReply == nil { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertNotNil(session.liveSaveReply)
        XCTAssertFalse(session.liveSnapshotAvailable)
        session.connectionState = .stopped
        await silent?.value
        XCTAssertFalse(session.preparingSnapshot)
        session.connectionState = .booting

        let sessionFile = HvfMediaImportTestSupport.legacySession
        func finishSave() async throws {
            for _ in 0..<200 where session.liveSaveReply == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(session.liveSaveReply)
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            try files.copyItem(at: disk, to: staging.appendingPathComponent("disk.raw"))
            try files.copyItem(at: vars, to: staging.appendingPathComponent("vars.fd"))
            try sessionFile.write(to: staging.appendingPathComponent("suspend.state"))
            try Data("pcrs".utf8).write(to: staging.appendingPathComponent("tpm"))
            // Windows runs on, and a suspend right after `SAVE` writes its own.
            try Data("later".utf8).write(to: tpm)
            session.liveSaveReported("BVSAVE saved ms=1 path=\(staging.path)")
        }
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        display.perform(.takeSnapshot)
        XCTAssertEqual(session.quickSnapshotNotice, "Creating snapshot…")
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).takesSnapshot)
        XCTAssertNil(session.takeQuickSnapshot())
        try await finishSave()
        for _ in 0..<500 where model.busy || session.quickSnapshotNotice == "Creating snapshot…" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.quickSnapshotNotice, "Snapshot created")
        let dated = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        XCTAssertTrue(dated.live)
        XCTAssertNil(dated.name, "menu snapshots use the date")
        // A disk-only copy boots without the guest's dirty cache. Ask the connected
        // guest to write it out before SAVE, even for a snapshot made from Settings.
        let control = URL(fileURLWithPath: config.ctlFilePath)
        try Data().write(to: control)
        let previous = try Data(contentsOf: input)
        session.connectionState = .connected(host: "guest")
        session.serviceStarted = true
        let work = model.create { try await session.runSnapshot($0, configuration: config, name: "Open work") }
        for _ in 0..<200 where session.liveSaveReply == nil {
            if try !Data(contentsOf: control).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try Data(contentsOf: input), previous, "SAVE must wait for the guest")
        let command = try String(contentsOf: control, encoding: .utf8).trimmingCharacters(in: .newlines)
        let script = command.split(separator: " ").last.flatMap { Data(base64Encoded: String($0)) }
        XCTAssertTrue(script.flatMap { String(data: $0, encoding: .utf16LittleEndian) }?.contains("Write-VolumeCache") == true)
        try Data("BVAGENT CMD \(command) exit=0\nBVAGENT END \(command)\n".utf8).write(to: config.runLogURL)
        try await finishSave()
        await work?.value
        XCTAssertEqual(model.status, "Snapshot created", session.events.last?.displayText ?? "")
        XCTAssertEqual(try String(contentsOf: tpm, encoding: .utf8), "later", "Windows runs on with its own TPM state")
        let snapshot = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
        XCTAssertTrue(snapshot.live)
        XCTAssertEqual(snapshot.name, "Open work")
        XCTAssertNotEqual(dated.id, snapshot.id)

        session.connectionState = .stopped
        try Data(repeating: 8, count: 128).write(to: disk)
        await model.confirm(try XCTUnwrap(model.confirmation(for: .restore, snapshotDate: snapshot.date, live: true) {
            try await session.runSnapshot($0, configuration: config, target: snapshot.url)
        }))?.value
        XCTAssertEqual(model.status, "Snapshot restored", session.events.last?.displayText ?? "")
        XCTAssertTrue(session.isSuspended)
        XCTAssertEqual(try Data(contentsOf: HvfSuspend.stateURL(bundlePath: bundle.path)), sessionFile)
        XCTAssertEqual(try String(contentsOf: tpm, encoding: .utf8), "pcrs")

        try HvfWindowsSnapshotStore.delete(snapshot.url, bundle: bundle)
        let left = try files.contentsOfDirectory(atPath: HvfWindowsSnapshotStore.directory(bundle: bundle).path)
        XCTAssertFalse(left.contains { $0.hasPrefix(snapshot.id) }, "\(left)")
    }

    func testRestoreLeavesUnexpectedFoldersAtSessionFilePathsAlone() throws {
        let files = FileManager.default
        for blockMemory in [true, false] {
            let f = try PublishFixture()
            defer { f.remove() }
            let snapshot = f.plan.snapshot
            try files.createDirectory(at: snapshot, withIntermediateDirectories: true)
            let state = HvfSuspend.stateURL(bundlePath: f.bundle.path)
            let staged = state.deletingPathExtension().appendingPathExtension("saving")
            let tpm = HvfLiveSnapshot.savedTPM(bundle: f.bundle)
            let obstacle = blockMemory ? staged : tpm
            try files.createDirectory(at: obstacle, withIntermediateDirectories: true)
            let note = obstacle.appendingPathComponent("keep.txt")
            try Data("keep".utf8).write(to: note)
            try Data("memory".utf8).write(to: HvfLiveSnapshot.stateFile(snapshot))
            try Data("saved".utf8).write(to: HvfLiveSnapshot.tpmFile(snapshot))
            if blockMemory {
                try files.createDirectory(at: tpm.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("previous".utf8).write(to: tpm)
            }
            let warning = HvfLiveSnapshot.restoreMemory(snapshot: snapshot, bundle: f.bundle, rollback: false, hasDataDisks: false)
            XCTAssertEqual(warning, HvfLiveSnapshot.memoryLost)
            XCTAssertEqual(try Data(contentsOf: note), Data("keep".utf8))
            XCTAssertFalse(files.fileExists(atPath: state.path))
            if blockMemory { XCTAssertEqual(try Data(contentsOf: tpm), Data("previous".utf8)) }
            else { XCTAssertFalse(files.fileExists(atPath: staged.path)) }
        }
    }

    func testMemoryWaitsForDiscardedMediaToBeCleared() throws {
        let files = FileManager.default
        let bundle = files.temporaryDirectory.appendingPathComponent("restore-" + UUID().uuidString)
        let copies = HvfRollback.directory(bundlePath: bundle.path)
        try files.createDirectory(at: copies, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: bundle) }
        let disk = copies.appendingPathComponent("disk.raw"), unrelated = copies.appendingPathComponent("notes")
        let snapshot = bundle.appendingPathComponent("work.snapshot")
        let memory = HvfLiveSnapshot.stateFile(snapshot), active = HvfSuspend.stateURL(bundlePath: bundle.path)
        try Data([1]).write(to: disk)
        try Data([2]).write(to: unrelated)
        try Data([3]).write(to: memory)
        XCTAssertEqual(chflags(disk.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(disk.path, 0) }
        let warning = HvfLiveSnapshot.restoreMemory(snapshot: snapshot, bundle: bundle, rollback: true, hasDataDisks: false)
        XCTAssertTrue(warning?.contains("temporary disk") == true, warning ?? "missing warning")
        XCTAssertFalse(files.fileExists(atPath: active.path))
        XCTAssertEqual(try Data(contentsOf: memory), Data([3]))
        XCTAssertEqual(chflags(disk.path, 0), 0)
        XCTAssertNil(HvfLiveSnapshot.restoreMemory(snapshot: snapshot, bundle: bundle, rollback: true, hasDataDisks: false))
        XCTAssertEqual(try Data(contentsOf: active), Data([3]))
        XCTAssertFalse(files.fileExists(atPath: disk.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([2]))
    }

    /// Deleting removed the files one by one: stopped in between, the snapshot stayed in the list without its disk,
    /// and a file with Windows' memory could stay for good.
    func testAnInterruptedDeleteLeavesNoBrokenSnapshotAndTheNextStartFinishesIt() throws {
        let files = FileManager.default
        let bundle = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("delete-" + UUID().uuidString)
        defer { try? files.removeItem(at: bundle) }
        let snapshot = HvfWindowsSnapshotStore.directory(bundle: bundle).appendingPathComponent("20261224-120000.snapshot")
        let manifest = snapshot.appendingPathComponent("manifest.json")
        try files.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for name in ["disk.raw", "vars.fd", "manifest.json"] { try Data([1]).write(to: snapshot.appendingPathComponent(name)) }
        let state = HvfLiveSnapshot.stateFile(snapshot)
        try Data("memory".utf8).write(to: state)
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle).count, 1)

        // A locked file stops the removal part of the way.
        XCTAssertEqual(chflags(manifest.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertThrowsError(try HvfWindowsSnapshotStore.delete(snapshot, bundle: bundle))
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: bundle), [])
        let folder = HvfWindowsSnapshotStore.directory(bundle: bundle)
        for file in try files.subpathsOfDirectory(atPath: folder.path) {
            _ = chflags(folder.appendingPathComponent(file).path, 0)
        }
        HvfWindowsSnapshotStore.removeLeftovers(bundle: bundle)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path), [])
    }

    /// The helper goes on without a killed app and publishes the snapshot. The memory followed only afterwards, so the
    /// snapshot was listed as a powered-off one and the next start deleted its memory.
    func testAnAppKilledWhileTheHelperWorksLeavesASnapshotWithItsMemory() throws {
        let f = try PublishFixture()
        defer { f.remove() }
        // What is on the disk when the helper has finished is what a killed app leaves.
        try f.helper("\"$REAL\" \"$@\" && cp -R \"$BUNDLE\" \"$CRASHED\"")
        let saved = try HvfLiveSnapshot.publish(plan: f.plan, hasTPM: true)
        XCTAssertNil(saved.warning)
        for bundle in [f.crashed, f.bundle] {
            try? FileManager.default.removeItem(at: HvfLiveSnapshot.stagingURL(bundle: bundle))
            HvfWindowsSnapshotStore.removeLeftovers(bundle: bundle)
            let entry = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: bundle).first)
            XCTAssertTrue(entry.live, bundle.lastPathComponent)
            XCTAssertEqual(entry.name, "Open work")
            XCTAssertEqual(try Data(contentsOf: HvfLiveSnapshot.tpmFile(entry.url)), Data("pcrs".utf8))
        }
    }

    func testAStalePlanSkipsMemoryLeftByAnInterruptedSnapshot() throws {
        for live in [false, true] {
            let f = try PublishFixture()
            defer { f.remove() }
            try f.helper("\"$REAL\" \"$@\"")
            let plan = f.plan, stale = HvfLiveSnapshot.stateFile(plan.snapshot)
            try FileManager.default.createDirectory(at: f.store, withIntermediateDirectories: true)
            // Another creator used this ID after planning. Its directory is gone
            // but its saved session is still waiting for cleanup.
            try Data("unrelated".utf8).write(to: stale)
            let next = f.store.appendingPathComponent("20261224-120001.snapshot")
            try Data("previous".utf8).write(to: HvfLiveSnapshot.tpmFile(next))
            let id: String
            if live {
                id = try HvfLiveSnapshot.publish(plan: plan, hasTPM: true).id
            } else {
                for url in [plan.disk, plan.vars] {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data([1]).write(to: url)
                }
                let created = try HvfWindowsSnapshotCommand.create(plan: plan, arguments: plan.arguments(for: .create))
                id = created.snapshot.lastPathComponent
            }
            XCTAssertEqual(id, "20261224-120002.snapshot")
            XCTAssertEqual(try Data(contentsOf: stale), Data("unrelated".utf8))
            XCTAssertEqual(try Data(contentsOf: HvfLiveSnapshot.tpmFile(next)), Data("previous".utf8))
            let entry = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: f.bundle).first)
            XCTAssertEqual(entry.id, id)
            XCTAssertEqual(entry.live, live, "a powered-off snapshot inherited an unrelated session")
            if live { XCTAssertEqual(try Data(contentsOf: HvfLiveSnapshot.stateFile(entry.url)), Data("memory".utf8)) }
        }
    }

    func testAnUnlabeledLiveSaveDoesNotInheritAnOrphanedName() throws {
        let f = try PublishFixture()
        defer { f.remove() }
        try FileManager.default.createDirectory(at: f.store, withIntermediateDirectories: true)
        let label = HvfWindowsSnapshotStore.nameFile(f.plan.snapshot)
        try Data("Before accounting update".utf8).write(to: label)
        try f.helper("\"$REAL\" \"$@\"")
        var plan = f.plan
        plan.name = nil
        let saved = try HvfLiveSnapshot.publish(plan: plan, hasTPM: true)
        let entry = try XCTUnwrap(HvfWindowsSnapshotStore.list(bundle: f.bundle).first)
        XCTAssertEqual(saved.id, entry.id)
        XCTAssertNotEqual(entry.id, plan.snapshot.lastPathComponent)
        XCTAssertNil(entry.name)
        XCTAssertEqual(try String(contentsOf: label, encoding: .utf8), "Before accounting update")
    }

    func testFailedLiveSaveDoesNotRemoveAnExistingFolderAtTheLabelPath() throws {
        let f = try PublishFixture()
        defer { f.remove() }
        let label = HvfWindowsSnapshotStore.nameFile(f.plan.snapshot)
        let note = label.appendingPathComponent("keep.txt")
        // The helper fails after the session files were saved. Only the original
        // TPM copy is still ours; a folder and a different file took the other names.
        try f.helper("""
            rm "$4.name" && mkdir "$4.name" && printf keep > "$4.name/keep.txt"
            printf replacement > "$4.new" && mv "$4.new" "$4.state"
            exit 1
            """)
        XCTAssertThrowsError(try HvfLiveSnapshot.publish(plan: f.plan, hasTPM: true))
        XCTAssertEqual(try Data(contentsOf: note), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: HvfLiveSnapshot.stateFile(f.plan.snapshot)), Data("replacement".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: HvfLiveSnapshot.tpmFile(f.plan.snapshot).path))
    }

    func testAFailedHelperLeavesNoMemoryUnlessItPublishedTheSnapshot() throws {
        let failed = try PublishFixture()
        defer { failed.remove() }
        try failed.helper("exit 1")
        XCTAssertThrowsError(try HvfLiveSnapshot.publish(plan: failed.plan, hasTPM: true))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: failed.store.path), [])

        let published = try PublishFixture()
        defer { published.remove() }
        try published.helper("\"$REAL\" \"$@\"; exit 1")
        XCTAssertThrowsError(try HvfLiveSnapshot.publish(plan: published.plan, hasTPM: true))
        XCTAssertEqual(HvfWindowsSnapshotStore.list(bundle: published.bundle).map(\.live), [true])
    }

    /// A Mac that stopped, or a killed helper, leaves the reserved folder empty beside a file as large as the memory.
    func testAStartRemovesTheMemoryOfAnUnfinishedSnapshotOnceNoHelperNeedsIt() throws {
        let f = try PublishFixture()
        defer { f.remove() }
        let files = FileManager.default, id = "20261224-120000.snapshot"
        let unfinished = f.store.appendingPathComponent(id), other = f.store.appendingPathComponent("20261224-110000.snapshot")
        for folder in [unfinished, other] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("{}".utf8).write(to: other.appendingPathComponent("manifest.json"))
        for file in [HvfLiveSnapshot.stateFile(unfinished), HvfLiveSnapshot.tpmFile(unfinished), HvfWindowsSnapshotStore.nameFile(unfinished)] {
            try Data([1]).write(to: file)
        }
        func left() throws -> Int { try files.contentsOfDirectory(atPath: f.store.path).filter { $0.hasPrefix(id) }.count }

        // Another snapshot's delete, from the CLI, can come before the helper starts.
        try HvfWindowsSnapshotStore.delete(other, bundle: f.bundle)
        XCTAssertEqual(try left(), 4)

        // A real helper process that names this snapshot.
        let work = f.root.appendingPathComponent(id)
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        for name in ["disk.raw", "vars.fd"] { try Data([1]).write(to: work.appendingPathComponent(name)) }
        let helper = try HvfMediaLeaseSession(executable: HvfMediaImportTestSupport.helper,
            disk: work.appendingPathComponent("disk.raw").path, vars: work.appendingPathComponent("vars.fd").path)
        defer { helper.abort() }
        HvfWindowsSnapshotStore.removeLeftovers(bundle: f.bundle)
        XCTAssertEqual(try left(), 4)
        try helper.finish()
        HvfWindowsSnapshotStore.removeLeftovers(bundle: f.bundle)
        XCTAssertEqual(try left(), 0)
    }

    /// A bundle as it is after `BVSAVE saved`, and a helper that runs a script around the real one.
    private struct PublishFixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("publish-" + UUID().uuidString)
        var bundle: URL { root.appendingPathComponent("bundle.vmbridge") }
        var crashed: URL { root.appendingPathComponent("crashed.vmbridge") }
        var store: URL { HvfWindowsSnapshotStore.directory(bundle: bundle) }
        private var executable: URL { root.appendingPathComponent("helper") }
        var plan: HvfWindowsSnapshotCommand.Plan {
            .init(executable: executable, disk: bundle.appendingPathComponent("disks/hvf-target.raw"),
                  vars: bundle.appendingPathComponent("metadata/hvf-vars.fd"),
                  snapshot: store.appendingPathComponent("20261224-120000.snapshot"), vmID: "vm", name: "Open work")
        }

        init() throws {
            let staging = HvfLiveSnapshot.stagingURL(bundle: bundle)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for (name, text) in [("disk.raw", "disk"), ("vars.fd", "vars"), ("suspend.state", "memory"), ("tpm", "pcrs")] {
                try Data(text.utf8).write(to: staging.appendingPathComponent(name))
            }
        }

        func helper(_ script: String) throws {
            let text = "#!/bin/sh\nREAL='\(HvfMediaImportTestSupport.helper.path)'\nBUNDLE='\(bundle.path)'\nCRASHED='\(crashed.path)'\n\(script)\n"
            try Data(text.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    /// An app crash or force quit after `SAVE` left a file as large as Windows' memory, and a disk clone, for good.
    func testAStartClearsWhatAnInterruptedSnapshotLeftButNotOneStillBeingMade() async throws {
        let f = try HvfGUIStartFixture()
        let bundle = f.root.appendingPathComponent("library/vm/bundle.vmbridge")
        let staging = HvfLiveSnapshot.stagingURL(bundle: bundle), state = staging.appendingPathComponent("suspend.state")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("memory".utf8).write(to: state)
        var config = f.base.config
        config.libraryContext = HvfLibraryLaunchContext(config: VMConfig(
            id: "vm", name: "VM", displayName: "VM", backendKind: "hvf-engine", bootMode: "windows-hvf",
            bundlePath: bundle.path, runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: "Windows", displayWidth: 1280, displayHeight: 800, installPending: false,
            memMiB: 6144, cpuCount: 4, experimental3DAllowed: false), rootURL: f.root)
        for making in [true, false] {
            var launched = false
            _ = await HvfGUIStartWorker.run(.init(config: config, repoRoot: f.root, policy: .attachOrStart,
                keyProvider: f.effects, processIsRunning: { _ in false },
                launch: { _ in launched = true; throw CocoaError(.executableNotLoadable) },
                makingSnapshot: making, effectAdmission: .init(), permit: { true }))
            XCTAssertTrue(launched)
            XCTAssertEqual(FileManager.default.fileExists(atPath: state.path), making)
        }
        await f.clean()
    }
}
