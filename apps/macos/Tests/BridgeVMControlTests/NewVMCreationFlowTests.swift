import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

/// The New VM sheet in a deferred window that is never shown, with temporary libraries and tiny files.
@MainActor
final class NewVMCreationFlowTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("new-vm-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Default name

    func testAnUntouchedNameIsTheFirstFreeOneAndATypedNameStays() {
        var draft = NewVMDraft()
        draft.usedSlugs = ["linux", "linux-2", "windows-11"]
        for (kind, name) in [(NewVMDraft.Kind.linux, "Linux 3"), (.importDisk, "Windows 11 2"), (.installWindows, "Windows 11 2")] {
            draft.kind = kind
            XCTAssertEqual(draft.name, name)
        }
        draft.kind = .linux
        XCTAssertEqual(draft.importInputs?.displayName, "Linux 3")
        draft.name = "Linux"
        XCTAssertEqual(draft.importInputs?.displayName, "Linux", "the collision check answers a typed name")
    }

    /// A renamed VM keeps its ID, and an unreadable entry keeps one too.
    func testTheSheetSkipsTheLibrarysIDs() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        var renamed = fixture.config("linux")
        renamed.displayName = "Work"
        try fixture.save(renamed)
        let broken = fixture.root.appendingPathComponent("linux-2")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: broken.appendingPathComponent("vm.json"))
        let library = fixture.library()
        try await withSheet(library, NewVMDraft(kind: .linux)) { host, form, _ in
            XCTAssertEqual(form.draft.name, "Linux 3")
            XCTAssertEqual(FirstRunOptionalRecoveryFixture.fields(host).first?.stringValue, "Linux 3")
            try fixture.save(fixture.config("linux-3"))
            library.reload()
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertEqual(form.draft.name, "Linux 4", "a VM saved while the form is open")
        }
    }

    func testInstallerChosenAsADiskOrLinuxCanContinueWithoutChoosingItAgain() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        let iso = try bootableImage()
        for kind in [NewVMDraft.Kind.importDisk, .linux] {
            var draft = NewVMDraft.new(kind, file: iso)
            draft.name = "업무용 Windows"
            draft.shareFolder = false
            draft.network = false
            draft.storageDir = root
            draft.diskGiB = 128
            if kind == .linux { draft.linuxISO = HvfWindowsInstallISOCheck.inspect(isoPath: iso.path, linux: true) }
            try await withSheet(library, draft, height: 480) { host, form, closed in
                if kind == .importDisk {
                    XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
                    await FirstRunOptionalRecoveryFixture.settle(host)
                }
                let action = try XCTUnwrap(element("bridgevm.create.use-windows-iso", in: host))
                _ = action.perform(NSSelectorFromString("accessibilityPerformPress"))
                await FirstRunOptionalRecoveryFixture.settle(host)
                XCTAssertEqual(form.draft.kind, .installWindows)
                XCTAssertEqual(form.draft.isoPath, iso.path)
                XCTAssertEqual(form.draft.name, "업무용 Windows")
                XCTAssertEqual(form.draft.storageDir, root)
                XCTAssertEqual(form.draft.diskGiB, 128)
                XCTAssertFalse(form.draft.shareFolder || form.draft.network)
                XCTAssertNil(form.draft.importInputs)
                XCTAssertNil(element("bridgevm.create.use-windows-iso", in: host))
                XCTAssertNil(element("bridgevm.create.error.hvf-import-invalid", in: host))
                for _ in 0..<500 where form.draft.installerToRead != nil { try await Task.sleep(nanoseconds: 10_000_000) }
                XCTAssertTrue(form.draft.ready, form.draft.hint ?? "")
                XCTAssertFalse(closed() || library.vmPreparationInProgress)
                XCTAssertTrue(library.vms.isEmpty, "switching forms is not consent to start installation")
            }
        }
    }

    func testSetupAlsoChecksSpaceForTemporaryFilesWhenTheVMDriveHasRoom() {
        let location = root.appendingPathComponent("Other drive")
        let notice = HvfImportSpace.windowsSetupNotice(location) { $0 == location ? 20_000_000_000 : 1_000_000_000 }
        XCTAssertTrue(notice?.contains("startup disk") == true)
        XCTAssertNil(HvfImportSpace.windowsSetupNotice(location) { _ in nil })
    }

    func testLowSpaceWarnsBeforeWindowsSetupWithoutBlockingCreate() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let iso = try bootableImage()
        var draft = NewVMDraft.new(.installWindows, file: iso)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: iso.path)
        let low = root.appendingPathComponent("Low space")
        try FileManager.default.createDirectory(at: low, withIntermediateDirectories: true)
        draft.storageDir = low
        try await withSheet(fixture.library(), draft, height: 480) { host, form, _ in
            let id = "bridgevm.create.space-notice"
            for _ in 0..<100 where self.element(id, in: host) == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(self.text(id, in: host)?.contains("20 GB") == true)
            XCTAssertTrue(form.draft.ready, form.draft.hint ?? "")
            form.draft.storageDir = self.root
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertNil(self.element(id, in: host))
            form.draft.storageDir = low
            for _ in 0..<100 where self.element(id, in: host) == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertNotNil(self.element(id, in: host))
            form.draft.kind = .importDisk
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertNil(self.element(id, in: host))
        }
    }

    func testRetryAnUnavailableISOWithoutReenteringItsPath() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let iso = root.appendingPathComponent("Windows.iso")
        var draft = NewVMDraft.new(.installWindows, file: iso)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: iso.path)
        try await withSheet(fixture.library(), draft) { host, form, closed in
            let retry = try XCTUnwrap(element("bridgevm.create.retry-iso", in: host))
            _ = try bootableImage()
            _ = retry.perform(NSSelectorFromString("accessibilityPerformPress"))
            await FirstRunOptionalRecoveryFixture.settle(host)
            for _ in 0..<500 where form.draft.installerToRead != nil { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertEqual(form.draft.isoPath, iso.path)
            XCTAssertTrue(form.draft.ready, form.draft.hint ?? "")
            XCTAssertFalse(closed())
            XCTAssertEqual(fixture.made, 0)
        }
    }

    // MARK: Cancel Install Windows

    func testACancelledInstallLeavesNoVMAndKeepsTheISO() throws {
        let iso = try writeISO()
        let library = root.appendingPathComponent("library"), storage = root.appendingPathComponent("storage")
        let job = VMCloneJob()
        job.cancel()
        let outcome = VMLibrary.createWindowsHVFInstall(name: "Cancelled", isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic, storageDir: storage, shareFolder: false, libraryRoot: library, job: job,
            publish: { _, _ in
                XCTFail("a cancelled VM must not be saved")
                return .notPublished(CocoaError(.userCancelled))
            })
        guard case .refused("")? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(try contents(storage), [])
        XCTAssertEqual(try contents(library), [])
        XCTAssertEqual(try Data(contentsOf: iso), Data("ISO".utf8))
    }

    func testCancelAfterCopyingALockedISODoesNotStrandAnUnfinishedVM() throws {
        let iso = try writeISO(), library = root.appendingPathComponent("library")
        XCTAssertEqual(chflags(iso.path, UInt32(UF_IMMUTABLE)), 0)
        defer {
            _ = chflags(iso.path, 0)
            _ = chflags(library.appendingPathComponent("locked/bundle.vmbridge/disks/installer.iso").path, 0)
        }
        let job = VMCloneJob()
        var copied = false
        let outcome = VMLibrary.createWindowsHVFInstall(name: "Locked", isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic, shareFolder: false, libraryRoot: library, job: job, isoProgress: { percent in
                if percent == 100 { copied = true; job.cancel() }
            })
        XCTAssertTrue(copied)
        guard case .refused("")? = outcome else { return XCTFail("expected cancel") }
        XCTAssertEqual(try contents(library), [])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: iso.path)[.immutable] as? Bool, true)
        XCTAssertEqual(try Data(contentsOf: iso), Data("ISO".utf8))
    }

    func testReplacingTheInstallerAsCopyStartsLeavesNoVM() throws {
        let iso = try writeISO()
        let library = root.appendingPathComponent("library")
        var progress: [Int] = []
        let result = VMLibrary.createWindowsHVFInstall(name: "Changed", isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic, shareFolder: false, libraryRoot: library, isoProgress: { percent in
                if progress.isEmpty {
                    do { try Data("new".utf8).write(to: iso, options: .atomic) }
                    catch { XCTFail("Could not replace the installer: \(error)") }
                }
                progress.append(percent)
            })
        guard case .refused(let message)? = result else { return XCTFail("saved the replacement as the inspected ISO") }
        XCTAssertTrue(message.contains("ISO changed"), message)
        XCTAssertFalse(progress.contains(100))
        XCTAssertEqual(try contents(library), [])
        XCTAssertEqual(try Data(contentsOf: iso), Data("new".utf8))

        // After choosing the replacement, even through a stable symlink, copy the new file.
        let link = root.appendingPathComponent("installer.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: iso)
        let checked = try XCTUnwrap(HvfMediaFileVersion(resolving: link.path))
        let retry = VMLibrary.createWindowsHVFInstall(name: "Changed", isoPath: link.path, diskGiB: 64,
            drivers: .synthetic, inspectedISO: checked, shareFolder: false, libraryRoot: library)
        guard case let .created(vm)? = retry else { return XCTFail("stable replacement refused") }
        try FileManager.default.removeItem(at: iso)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: vm.bundlePath + "/disks/installer.iso")), Data("new".utf8))
    }

    func testISOCopyReportsOnlyTheBytesCopiedBeforeCancellation() throws {
        let iso = root.appendingPathComponent("source.iso")
        let destination = root.appendingPathComponent("copy.iso")
        let data = Data(repeating: 0xa5, count: 16 << 20)
        try data.write(to: iso)
        let job = VMCloneJob()
        var updates: [Int] = []
        XCTAssertFalse(VMLibrary.cloneOrCopyFile(from: iso.path, to: destination.path, clone: false, job: job) { percent in
            updates.append(percent)
            job.cancel()
        })
        let percent = try XCTUnwrap(updates.first)
        XCTAssertTrue((1..<100).contains(percent))
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(try Data(contentsOf: iso), data)
    }

    func testACancelAfterPublicationBeginsReportsTheCreatedVM() throws {
        let iso = try writeISO()
        let library = root.appendingPathComponent("library")
        let job = VMCloneJob()
        var progress: [Int] = []
        let outcome = VMLibrary.createWindowsHVFInstall(name: "Late", isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic, shareFolder: false, libraryRoot: library, job: job,
            isoProgress: { progress.append($0) },
            publish: {
                XCTAssertEqual(progress.first, 0)
                XCTAssertEqual(progress.last, 100)
                XCTAssertEqual(progress, progress.sorted(), "driver files must not restart ISO progress")
                XCTAssertFalse(job.canCancel)
                job.cancel()
                return VMLibrary.createOutcome($0, rootURL: $1)
            })
        guard case .created(let config)? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertFalse(job.isCancelled)
        XCTAssertEqual(VMLibrary.list(rootURL: library), [config])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: config.bundlePath + "/disks/installer.iso")), Data("ISO".utf8))
    }

    /// Only a copy between drives takes time. BRIDGEVM_TEST_SECOND_VOLUME names a folder on another
    /// volume than the temporary folder, as in VMLibraryCopyTests.
    func testCancelStopsInTheMiddleOfTheISOCopy() async throws {
        guard let other = ProcessInfo.processInfo.environment["BRIDGEVM_TEST_SECOND_VOLUME"] else {
            throw XCTSkip("needs a second volume")
        }
        let source = URL(fileURLWithPath: other).appendingPathComponent("new-vm-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let iso = source.appendingPathComponent("Windows.iso")
        let size = 2 << 30
        XCTAssertTrue(FileManager.default.createFile(atPath: iso.path, contents: nil))
        let handle = try FileHandle(forWritingTo: iso)
        let block = Data(repeating: 0xa5, count: 64 << 20)
        for _ in 0..<(size / block.count) { try handle.write(contentsOf: block) }
        try handle.close()
        let library = root.appendingPathComponent("library")
        let copy = library.appendingPathComponent("cancelled/bundle.vmbridge/disks/installer.iso")
        let job = VMCloneJob()
        let creation = Task.detached {
            VMLibrary.createWindowsHVFInstall(name: "Cancelled", isoPath: iso.path, diskGiB: 64,
                drivers: .synthetic, shareFolder: false, libraryRoot: library, job: job)
        }
        var partial: FileHandle?
        for _ in 0..<10_000 where partial == nil {
            try await Task.sleep(nanoseconds: 1_000_000)
            partial = try? FileHandle(forReadingFrom: copy)
        }
        job.cancel()
        let outcome = await creation.value
        guard case .refused("")? = outcome else { return XCTFail("\(String(describing: outcome))") }
        // The copy reserves its full size first. Its open handle outlives the deleted file: the end was never written.
        let end = try XCTUnwrap(partial)
        try end.seek(toOffset: UInt64(size - 1))
        XCTAssertNotEqual(try end.read(upToCount: 1), Data([0xa5]), "the whole ISO was copied after Cancel")
        XCTAssertEqual(try contents(library), [])
        XCTAssertEqual(try iso.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
    }

    /// Escape while the files are prepared, without a driver download.
    func testCancelInTheSheetKeepsTheFormAndCreatesNothing() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        let iso = try bootableImage()
        var draft = NewVMDraft.new(.installWindows, file: iso)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: iso.path)
        draft.name = "업무용"
        draft.driverFolder = HvfWindowsDriverPayloadFetch.Prepared.synthetic.payloadDirectory
        draft.driverManifest = HvfWindowsDriverPayloadFetch.Prepared.synthetic.manifestPath
        draft.shareFolder = false
        XCTAssertTrue(draft.ready, draft.hint ?? "")
        try await withSheet(library, draft) { host, form, closed in
            XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertTrue(library.preparingNewVM)
            XCTAssertEqual(text("bridgevm.create.progress", in: host), "Checking the Windows ISO…")
            _ = try pressEscape(host)
            for _ in 0..<3000 where library.preparingNewVM { try await Task.sleep(nanoseconds: 10_000_000) }
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertFalse(library.preparingNewVM)
            XCTAssertFalse(closed(), "the form stays open")
            XCTAssertTrue(library.vms.isEmpty)
            XCTAssertEqual(fixture.made, 0, "no installation starts")
            XCTAssertEqual(form.draft.name, "업무용")
            XCTAssertEqual(form.draft.isoPath, iso.path)
            XCTAssertTrue(form.draft.ready)
        }
        XCTAssertEqual(try contents(fixture.root), [])
    }

    // MARK: Location

    func testALocationInsideAnotherVMKeepsTheSheetOpenWithTheReason() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let outer = fixture.config("outer")
        try fixture.save(outer)
        let before = try contents(URL(fileURLWithPath: outer.bundlePath))
        let disk = root.appendingPathComponent("disk.raw")
        try Data([1, 2, 3, 4]).write(to: disk)
        let refusal = "Choose the VM library itself or a folder outside the library and other VMs."
        let (spoken, restore) = listening()
        defer { restore() }
        for kind in NewVMDraft.Kind.allCases {
            spoken.lines = []
            let library = fixture.library()
            library.selectedID = outer.slug
            var draft = NewVMDraft.new(kind, file: disk)
            if kind == .installWindows { draft.iso = .init() }
            draft.storageDir = URL(fileURLWithPath: outer.bundlePath)
            XCTAssertTrue(draft.ready)
            try await withSheet(library, draft) { host, _, closed in
                XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
                await FirstRunOptionalRecoveryFixture.settle(host)
                XCTAssertFalse(closed(), "\(kind)")
                XCTAssertEqual(text("bridgevm.create.error.hvf-import-invalid", in: host), refusal, "\(kind)")
                XCTAssertEqual(spoken.lines, [refusal], "\(kind)")
                XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
                await FirstRunOptionalRecoveryFixture.settle(host)
                XCTAssertEqual(spoken.lines, [refusal, refusal], "\(kind): the same failure again")
                XCTAssertFalse(library.preparingNewVM, "\(kind)")
                XCTAssertNil(library.firstRunImport.stage, "\(kind)")
                XCTAssertEqual(library.selectedID, outer.slug, "\(kind)")
                for _ in 0..<3000 where library.vmPreparationInProgress { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            XCTAssertEqual(try contents(URL(fileURLWithPath: outer.bundlePath)), before, "\(kind)")
        }
    }

    /// Create fails after the sheet has shown its progress, as a failed driver download or copy does.
    func testAFailureWhilePreparingIsSaidOnceForEachTry() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        let iso = try bootableImage()
        var draft = NewVMDraft.new(.installWindows, file: iso)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: iso.path)
        draft.driverFolder = root.appendingPathComponent("missing").path
        draft.driverManifest = root.appendingPathComponent("missing.sha256").path
        draft.shareFolder = false
        XCTAssertTrue(draft.ready, draft.hint ?? "")
        let (spoken, restore) = listening()
        defer { restore() }
        try await withSheet(library, draft) { host, _, closed in
            for tries in 1...2 {
                XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
                XCTAssertTrue(library.preparingNewVM)
                for _ in 0..<3000 where library.preparingNewVM { try await Task.sleep(nanoseconds: 10_000_000) }
                await FirstRunOptionalRecoveryFixture.settle(host)
                XCTAssertFalse(closed())
                let shown = try XCTUnwrap(text("bridgevm.create.error.hvf-import-invalid", in: host))
                XCTAssertEqual(spoken.lines, Array(repeating: shown, count: tries))
            }
        }
    }

    /// An import goes on after the sheet closes. Two windows show its status, and one opened later shows it again.
    func testAnImportFailingAfterTheSheetClosedIsSaidOnceForEachTry() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let library = fixture.library()
        let disk = root.appendingPathComponent("disk.raw")
        try Data([1, 2, 3, 4]).write(to: disk)
        let files = FileManager.default
        try files.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.root.path) }
        func status() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 400),
                                  styleMask: [], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: FirstRunImportStatusView(library: library, editAction: {}, newAction: {}))
            return window
        }
        var windows = [status(), status()]
        defer { windows.forEach { $0.contentView = nil } }
        let (spoken, restore) = listening()
        defer { restore() }
        for tries in 1...2 {
            try await withSheet(library, NewVMDraft.new(.importDisk, file: disk)) { host, _, closed in
                XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
                await FirstRunOptionalRecoveryFixture.settle(host)
                XCTAssertTrue(closed(), "the import goes on without the sheet")
                for _ in 0..<3000 where library.firstRunImportBusy || library.firstRunImportError == nil {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                windows.append(status())
                let failure = try XCTUnwrap(library.firstRunImportError)
                for window in windows {
                    let view = try XCTUnwrap(window.contentView)
                    await FirstRunOptionalRecoveryFixture.settle(view)
                    XCTAssertEqual(text("bridgevm.first-run.import.error", in: view), failure)
                }
                XCTAssertEqual(spoken.lines, Array(repeating: failure, count: tries))
            }
        }
        XCTAssertTrue(library.vms.isEmpty)
    }

    // MARK: Small screen

    func testOnAShortScreenTheFooterStaysInTheSheet() async throws {
        let fixture = HvfWindowsInstallStoreFixture()
        defer { fixture.clean() }
        let outer = fixture.config("outer")
        try fixture.save(outer)
        let (_, restore) = listening()
        defer { restore() }
        var draft = NewVMDraft.new(.installWindows, file: root.appendingPathComponent("Windows.iso"))
        draft.iso = .init()
        draft.storageDir = URL(fileURLWithPath: outer.bundlePath)
        try await withSheet(fixture.library(), draft, height: 480) { host, _, _ in
            XCTAssertTrue(try FirstRunOptionalRecoveryFixture.pressReturn(host))
            await FirstRunOptionalRecoveryFixture.settle(host)
            XCTAssertEqual(host.fittingSize.height, 480)
            let sheet = try XCTUnwrap(host.window).convertToScreen(host.convert(host.bounds, to: nil))
            for id in ["bridgevm.create.commit", "bridgevm.create.cancel", "bridgevm.create.error.hvf-import-invalid"] {
                let element = try XCTUnwrap(element(id, in: host), id)
                let frame = try XCTUnwrap(element.value(forKey: "accessibilityFrame") as? NSValue).rectValue
                XCTAssertFalse(frame.isEmpty, id)
                XCTAssertTrue(sheet.contains(frame), "\(id) \(frame) is outside \(sheet)")
            }
        }
    }

    // MARK: Support

    private final class Spoken { var lines: [String] = [] }

    /// Records the announcements instead of posting them.
    private func listening() -> (Spoken, () -> Void) {
        let spoken = Spoken(), original = HvfNoticeAnnouncement.post
        HvfNoticeAnnouncement.post = { spoken.lines.append($0) }
        return (spoken, { HvfNoticeAnnouncement.post = original })
    }

    private final class FormState: ObservableObject {
        @Published var draft: NewVMDraft
        init(_ draft: NewVMDraft) { self.draft = draft }
    }

    private struct Form: View {
        let library: LibraryModel
        @ObservedObject var state: FormState
        let height: CGFloat
        var body: some View {
            var sheet = CreateVMSheet(library: library, draft: $state.draft)
            sheet.availableSpace = { $0.lastPathComponent == "Low space" ? 2_000_000_000 : 20_000_000_000 }
            sheet.captureHeight = height
            return sheet
        }
    }

    /// Without a sheet around it, the form's dismiss closes this window.
    private func withSheet(_ library: LibraryModel, _ draft: NewVMDraft, height: CGFloat = 640,
                           _ body: (NSView, FormState, () -> Bool) async throws -> Void) async throws {
        let state = FormState(draft)
        let host = NSHostingView(rootView: Form(library: library, state: state, height: height))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: height),
                              styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        var closed = false
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                              queue: nil) { _ in closed = true }
        defer { NotificationCenter.default.removeObserver(observer) }
        func enhanced(_ on: Bool) {
            _ = NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                             with: on as NSNumber, with: "AXEnhancedUserInterface")
        }
        enhanced(true)
        defer { enhanced(false) }
        await FirstRunOptionalRecoveryFixture.settle(host)
        try await body(host, state) { closed }
    }

    private func pressEscape(_ host: NSView) throws -> Bool {
        host.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 0x35)))
    }

    private func get(_ object: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    /// The text of the accessibility element with `identifier`.
    private func text(_ identifier: String, in host: NSView) -> String? {
        element(identifier, in: host).flatMap {
            get($0, "accessibilityValue") as? String ?? get($0, "accessibilityLabel") as? String
        }
    }

    private func element(_ identifier: String, in host: NSView) -> NSObject? {
        var pending: [NSObject] = [host]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if get(object, "accessibilityIdentifier") as? String == identifier { return object }
            pending.append(contentsOf: (get(object, "accessibilityChildren") as? [Any] ?? []).compactMap { $0 as? NSObject })
        }
        return nil
    }

    private func writeISO() throws -> URL {
        let iso = root.appendingPathComponent("Windows.iso")
        try Data("ISO".utf8).write(to: iso)
        return iso
    }

    /// The files Create looks for in a Windows for Arm installer; nothing here can boot.
    private func bootableImage() throws -> URL {
        let folder = root.appendingPathComponent("image")
        for (path, text) in [("efi/boot/bootaa64.efi", "boot"), ("sources/install.wim", "wim")] {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        let iso = root.appendingPathComponent("Windows.iso")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-o", iso.path, folder.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return iso
    }

    private func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }
}
