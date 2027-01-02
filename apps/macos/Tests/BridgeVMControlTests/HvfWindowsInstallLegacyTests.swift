import XCTest
@testable import BridgeVMControl

@MainActor final class HvfWindowsInstallLegacyTests: XCTestCase {
    func testReplacementKeepsSharingChoicesWithOrWithoutTheISO() {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        var window = LibraryWindowPresentation()
        for reuseISO in [true, false] {
            var vm = fixture.config("original")
            vm.setSharesClipboard(!reuseISO)
            vm.networkEnabled = false
            if reuseISO { vm.enableNewWindowsShare(otherRegistrations: [], home: fixture.root, toWindowsOnly: true) }
            let iso = fixture.root.appendingPathComponent("setup.iso")
            let request = HvfWindowsInstallRequest(isoPath: iso.path, diskGiB: 256, edition: 2, editionName: "Pro")
            window.replaceWindowsSetup(vm, installer: request, reuseISO: reuseISO)
            XCTAssertEqual(window.sheet, .create)
            XCTAssertEqual(window.newVMDraft.isoPath, reuseISO ? iso.path : "")
            XCTAssertEqual(window.newVMDraft.previousEdition?.index, reuseISO ? 2 : nil)
            XCTAssertEqual(window.newVMDraft.diskGiB, 256, "Changing the ISO should not shrink the disk")
            XCTAssertEqual(window.newVMDraft.shareClipboard, !reuseISO)
            XCTAssertEqual(window.newVMDraft.shareFolder, reuseISO)
            XCTAssertEqual(window.newVMDraft.shareToWindowsOnly, reuseISO)
            XCTAssertFalse(window.newVMDraft.network)
            window.newVM()
            XCTAssertFalse(window.newVMDraft.shareToWindowsOnly)
            XCTAssertTrue(window.newVMDraft.shareClipboard && window.newVMDraft.shareFolder && window.newVMDraft.network)
        }
    }

    func testReplacementKeepsResourceChoicesThatCreateCanStillOffer() {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        var window = LibraryWindowPresentation()
        var vm = fixture.config("original")
        vm.cpuCount = 1
        vm.memMiB = 2048
        var request = HvfWindowsInstallRequest(isoPath: fixture.root.appendingPathComponent("setup.iso").path, diskGiB: 256)
        window.replaceWindowsSetup(vm, installer: request)
        XCTAssertEqual(window.newVMDraft.cpuCount, 1)
        XCTAssertEqual(window.newVMDraft.memMiB, 2048)
        XCTAssertEqual(window.newVMDraft.diskGiB, 256)
        XCTAssertNil(window.newVMDraft.storageDir)

        // A moved registration can name resources not offered on this Mac.
        vm.cpuCount = Int.max
        vm.memMiB = 3072
        request.diskGiB = 24
        window.replaceWindowsSetup(vm, installer: request)
        let fresh = NewVMDraft()
        XCTAssertEqual(window.newVMDraft.cpuCount, fresh.cpuCount)
        XCTAssertEqual(window.newVMDraft.memMiB, fresh.memMiB)
        XCTAssertEqual(window.newVMDraft.diskGiB, fresh.diskGiB)
    }

    func testReplacementKeepsOnlyTheSameNamedWindowsImage() throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let vm = fixture.config("original")
        let file = fixture.root.appendingPathComponent("setup.iso")
        let pro = HvfWindowsEdition(index: 3, name: "Windows 11 Pro")
        let home = HvfWindowsEdition(index: 1, name: "Windows 11 Home")
        let request = HvfWindowsInstallRequest(isoPath: file.path, diskGiB: 64, edition: pro.index, editionName: pro.name)
        var window = LibraryWindowPresentation()
        window.replaceWindowsSetup(vm, installer: request)
        let same = HvfWindowsInstallISOCheck.Result(editions: [home, pro])
        var draft = window.newVMDraft
        draft.iso = same
        XCTAssertEqual(draft.edition, request.edition)
        XCTAssertNil(draft.confirmWindowsISO(same))
        draft.isoPath = file.path // Returning after a driver download failed or was cancelled.
        draft.iso = same
        XCTAssertEqual(draft.edition, pro.index)
        draft = window.newVMDraft
        draft.iso = same
        draft.edition = home.index
        XCTAssertNotNil(draft.confirmWindowsISO(.init(problem: CreateFailure.isoUnreadable)))
        draft.isoPath = file.path
        draft.iso = same
        XCTAssertNil(draft.confirmWindowsISO(same))
        XCTAssertEqual(draft.edition, home.index, "Respect an explicit new selection")

        let changed = HvfWindowsInstallISOCheck.Result(editions: [home])
        draft = window.newVMDraft
        draft.iso = changed
        XCTAssertTrue(try XCTUnwrap(draft.confirmWindowsISO(changed)).contains("Home"))
        var restored = draft
        restored.isoPath = file.path
        restored.iso = same
        XCTAssertEqual(restored.edition, pro.index, "Review isn’t confirmation")
        XCTAssertNil(draft.confirmWindowsISO(changed), "Allow a deliberate second Create")

        draft = window.newVMDraft
        draft.iso = .init(editions: [home, .init(index: 2, name: pro.name)])
        let review = draft.confirmWindowsISO(try XCTUnwrap(draft.iso)) ?? ""
        XCTAssertTrue(review.contains("image 2") && review.contains("image 3"), review)
        XCTAssertEqual(draft.edition, home.index, "Don’t remap Pro to a new image")
        draft = window.newVMDraft
        let moved = HvfWindowsInstallISOCheck.Result(editions: [.init(index: 2, name: pro.name)])
        draft.iso = moved
        let warning = draft.confirmWindowsISO(moved) ?? ""
        XCTAssertTrue(warning.contains("image 2") && warning.contains("image 3"), warning)
        XCTAssertNil(draft.confirmWindowsISO(moved))
        draft = window.newVMDraft
        draft.isoPath = "other.iso"
        draft.iso = same
        XCTAssertEqual(draft.edition, home.index)
        XCTAssertNil(draft.confirmWindowsISO(same))
    }

    private func statusCard(_ session: HvfWindowsInstallSession, _ config: VMConfig) -> String {
        var text = ""
        dump(HvfWindowsInstallStatusCard(session: session, config: config).body, to: &text)
        return text
    }

    func testInterruptedSaveOffersFinishSavingWithoutReportingAnActiveInstall() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let vm = fixture.config()
        try fixture.save(vm)
        let files = HvfWindowsInstallFiles(bundlePath: vm.bundlePath)
        try FileManager.default.createDirectory(at: files.staging, withIntermediateDirectories: true)
        // With just the marker, the library scan can’t finish the save.
        try Data().write(to: files.installed)
        let library = fixture.library()
        let saved = try XCTUnwrap(library.vms.first)
        XCTAssertEqual(saved.installPending, true)
        let session = library.windowsInstallSession(for: saved)
        let card = statusCard(session, saved)
        XCTAssertTrue(card.contains("Windows is installed"))
        XCTAssertTrue(card.contains("Finish Saving"))
        XCTAssertFalse(card.contains("Ready to install"))
        XCTAssertFalse(card.contains("Start Installation"))
        XCTAssertEqual(session.stage, .idle)
        XCTAssertNil(library.windowsInstallSessions.sessionToFollow(slug: saved.slug, saved))

        let start = try XCTUnwrap(session.start())
        await start.value
        XCTAssertEqual(session.stage, .recovering)
        XCTAssertEqual(fixture.validator.snapshot.calls, 0)
        guard fixture.jobs.count == 1 else { return XCTFail("Expected a queued save") }
        await fixture.finishCancelled(session)
        let cancelled = statusCard(session, saved)
        XCTAssertTrue(cancelled.contains("Canceled") && cancelled.contains("Try Again"))
        XCTAssertFalse(cancelled.contains("Finish Saving"))

        let retry = try XCTUnwrap(session.start())
        await retry.value
        guard session.stage == .recovering, fixture.jobs.count == 1 else { return XCTFail("Expected a save retry") }
        await fixture.jobs.removeFirst()()
        XCTAssertEqual(session.stage, .failed(WindowsFileFailureFeedback.recovery))
        XCTAssertEqual(fixture.validator.snapshot.calls, 0)
        XCTAssertTrue(files.isInterrupted)
        let failed = statusCard(session, saved)
        XCTAssertTrue(failed.contains(WindowsFileFailureFeedback.recovery))
        XCTAssertTrue(failed.contains("Try Again"))
        XCTAssertFalse(failed.contains("Finish Saving"))
    }

    func testReopenAfterSystemQuitExplainsThatSetupStartsOver() async throws {
        let notice = "An earlier Windows setup didn’t finish. Choosing Start Installation starts setup over."
        let fixture = HvfWindowsInstallStoreFixture()
        let gate = HvfWindowsInstallCancellationGate(), queue = HvfWindowsInstallPipelineQueue()
        defer { gate.release(); queue.discard(); fixture.clean() }
        try fixture.save(fixture.config(), diskGiB: 1)
        // Real staging and cleanup; only the setup commands are fake, and the install is held open.
        let process = HvfWindowsInstallCancellationProcess(gate: gate, heldRequest: 2)
        let library = LibraryModel(rootURL: fixture.root, migrateLegacy: false, installSessionFactory: { plan in
            let session = HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue,
                                                   execution: .init(process: process))
            session.sleepPrevention = ControlAppPower(api: ControlAppPowerTests.API())
            return session
        })
        let vm = try XCTUnwrap(library.vms.first)
        let session = library.windowsInstallSession(for: vm), files = session.plan.files
        let fresh = statusCard(session, vm)
        XCTAssertTrue(fresh.contains("Start Installation"))
        XCTAssertFalse(fresh.contains("starts setup over"), "A new VM has no earlier setup")

        await (try XCTUnwrap(session.start())).value
        let work = Task { await queue.runNext() }
        let entered = await gate.waitForEntry()
        XCTAssertTrue(entered, "Setup was not reached: \(session.stage)")
        XCTAssertFalse(statusCard(session, vm).contains(notice))
        let termination = ControlAppTermination(sessions: { library.appTerminationSessions() },
            presenter: .init(confirmQuit: { _ in XCTFail("System quit must not ask"); return .cancel },
                decideAtDeadline: { _, _, _ in .keepWaiting }), reply: { _ in })
        XCTAssertEqual(termination.shouldTerminate(reason: .logoutRestartOrShutdown), .terminateLater)
        gate.release()
        await work.value
        termination.poll()
        XCTAssertEqual(session.stage, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.stagedDisk.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.evidence.path))

        let reopened = fixture.library()
        let saved = try XCTUnwrap(reopened.vms.first)
        let next = reopened.windowsInstallSession(for: saved)
        XCTAssertEqual(next.stage, .idle)
        let card = statusCard(next, saved)
        XCTAssertTrue(card.contains(notice))
        XCTAssertTrue(card.contains("bridgevm.install.start"))

        // States that need another action, or already explain themselves, keep their own message.
        try FileManager.default.createDirectory(at: files.earlierTransaction, withIntermediateDirectories: true)
        let older = statusCard(next, saved)
        XCTAssertTrue(older.contains("earlier version of BridgeVM"))
        XCTAssertFalse(older.contains(notice))
        try FileManager.default.removeItem(at: files.earlierTransaction)

        try Data().write(to: files.installed)
        let needsSave = statusCard(next, saved)
        XCTAssertTrue(needsSave.contains("Finish Saving"))
        XCTAssertFalse(needsSave.contains(notice))
        try FileManager.default.removeItem(at: files.installed)

        try FileManager.default.createDirectory(at: files.iso.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture ISO".utf8).write(to: files.iso)
        XCTAssertTrue(HvfWindowsInstallRequest(isoPath: files.iso.path, diskGiB: 1).save(bundlePath: saved.bundlePath))
        let driverless = statusCard(reopened.windowsInstallSession(for: saved), saved)
        XCTAssertTrue(driverless.contains("Windows setup drivers required"))
        XCTAssertFalse(driverless.contains(notice))
    }

    private func checkEarlierTransaction(_ library: LibraryModel, _ session: HvfWindowsInstallSession,
                                         _ vm: VMConfig) throws {
        let files = session.plan.files, manager = FileManager.default
        try manager.createDirectory(at: files.earlierTransaction, withIntermediateDirectories: true)
        library.reload()
        XCTAssertTrue(library.shouldShowWindowsInstall(for: vm))
        let card = statusCard(session, vm)
        XCTAssertTrue(card.contains("starts setup over"))
        XCTAssertTrue(card.contains("bridgevm.install.start"))

        // A current interrupted save takes precedence even if the old directory remains.
        try manager.createDirectory(at: files.staging, withIntermediateDirectories: true)
        try Data().write(to: files.installed)
        let interrupted = statusCard(session, vm)
        XCTAssertFalse(interrupted.contains("starts setup over"))
        XCTAssertTrue(interrupted.contains("Finish Saving"))
        try manager.removeItem(at: files.installed)

        var committed = vm
        committed.installPending = false
        XCTAssertTrue(VMLibrary.save(committed, rootURL: library.rootURL))
        library.reload()
        let saved = try XCTUnwrap(library.vms.first { $0.slug == vm.slug })
        XCTAssertFalse(library.shouldShowWindowsInstall(for: saved))
        XCTAssertTrue(library.hasHvfRuntimeDetail(saved))
    }

    /// v0.1.2 create-windows stored no edition, and only --fetch-drivers staged the payload.
    func testReopenPendingWindowsSetupFromVersion012() throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        for drivers in [false, true] {
            let slug = drivers ? "with-drivers" : "without-drivers"
            let registration = fixture.root.appendingPathComponent(slug)
            let bundle = registration.appendingPathComponent("bundle.vmbridge")
            let files = HvfWindowsInstallFiles(bundlePath: bundle.path)
            let manager = FileManager.default
            for folder in [files.metadata, files.iso.deletingLastPathComponent()] {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("fixture ISO".utf8).write(to: files.iso)
            let config: [String: Any] = ["id": slug, "name": slug, "displayName": slug, "backendKind": "hvf-engine",
                "bootMode": "windows-hvf", "bundlePath": bundle.path, "runnerPath": "", "launchSpecPath": "", "handoffPath": "",
                "sshKeyPath": "", "sshUser": "", "leasesPath": "", "guestName": slug, "displayWidth": 1440, "displayHeight": 900,
                "installPending": true, "diskPath": files.disk.path, "memMiB": 6144, "cpuCount": 4, "networkEnabled": true,
                "experimental3DAllowed": false, "guestResolution": "1440x900"]
            try JSONSerialization.data(withJSONObject: config).write(to: registration.appendingPathComponent("vm.json"))
            var request: [String: Any] = ["isoPath": files.iso.path, "isoSHA256": try XCTUnwrap(FileSHA256.hex(files.iso.path)),
                "diskGiB": 96, "injectViogpu3d": false]
            if drivers {
                try manager.createDirectory(at: files.drivers, withIntermediateDirectories: true)
                try Data("fixture manifest".utf8).write(to: files.driverManifest)
                request["guestPayloadDirectory"] = files.drivers.path
                request["guestPayloadManifest"] = files.driverManifest.path
                request["guestPayloadIdentity"] = "fixture"
            }
            let data = try JSONSerialization.data(withJSONObject: request)
            try data.write(to: files.pendingRequest)
            let library = fixture.library()
            library.reload()
            let saved = try XCTUnwrap(library.vms.first { $0.slug == slug })
            XCTAssertTrue(library.shouldShowWindowsInstall(for: saved))
            XCTAssertTrue(library.canShowWindowsInstall(for: saved))
            let session = library.windowsInstallSession(for: saved)
            XCTAssertEqual(session.plan.request.diskGiB, 96)
            XCTAssertEqual(session.plan.request.isoPath, files.iso.path)
            let environment = session.plan.sourceBuildCommand().environment
            XCTAssertEqual(environment["WINDOWS_IMAGE_INDEX"], "1")
            if drivers {
                XCTAssertEqual(environment["WINDOWS_GUEST_PAYLOAD_DIR"], request["guestPayloadDirectory"] as? String)
                XCTAssertEqual(environment["WINDOWS_GUEST_PAYLOAD_MANIFEST"], request["guestPayloadManifest"] as? String)
            }
            XCTAssertNil(session.plan.request.editionName)
            let card = statusCard(session, saved)
            XCTAssertFalse(card.contains("starts setup over"))
            XCTAssertEqual(card.contains("Start Installation"), drivers, slug)
            XCTAssertEqual(card.contains("New VM…"), !drivers, slug)
            XCTAssertEqual(card.contains("Windows setup drivers required"), !drivers, slug)
            XCTAssertEqual(try Data(contentsOf: files.pendingRequest), data)
            if drivers { try checkEarlierTransaction(library, session, saved) }
        }
    }
}
