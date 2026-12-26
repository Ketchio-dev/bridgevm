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
            if reuseISO { vm.enableNewWindowsShare(otherRegistrations: [], home: fixture.root) }
            let iso = reuseISO ? fixture.root.appendingPathComponent("setup.iso") : nil
            window.replaceWindowsSetup(vm, installer: iso)
            XCTAssertEqual(window.sheet, .create)
            XCTAssertEqual(window.newVMDraft.isoPath, iso?.path ?? "")
            XCTAssertEqual(window.newVMDraft.shareClipboard, !reuseISO)
            XCTAssertEqual(window.newVMDraft.shareFolder, reuseISO)
            XCTAssertFalse(window.newVMDraft.network)
            window.newVM()
            XCTAssertTrue(window.newVMDraft.shareClipboard && window.newVMDraft.shareFolder && window.newVMDraft.network)
        }
    }

    private func statusCard(_ session: HvfWindowsInstallSession, _ config: VMConfig) -> String {
        var text = ""
        dump(HvfWindowsInstallStatusCard(session: session, config: config).body, to: &text)
        return text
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
        XCTAssertFalse(statusCard(session, vm).contains("starts setup over"))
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
