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

    func testACancelAfterPublicationBeginsReportsTheCreatedVM() throws {
        let iso = try writeISO()
        let library = root.appendingPathComponent("library")
        let job = VMCloneJob()
        let outcome = VMLibrary.createWindowsHVFInstall(name: "Late", isoPath: iso.path, diskGiB: 64,
            drivers: .synthetic, shareFolder: false, libraryRoot: library, job: job,
            publish: {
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
        for kind in NewVMDraft.Kind.allCases {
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
                XCTAssertEqual(text("bridgevm.create.error.hvf-import-invalid", in: host),
                               "Choose the VM library itself or a folder outside the library and other VMs.", "\(kind)")
                XCTAssertFalse(library.preparingNewVM, "\(kind)")
                XCTAssertNil(library.firstRunImport.stage, "\(kind)")
                XCTAssertEqual(library.selectedID, outer.slug, "\(kind)")
                for _ in 0..<3000 where library.vmPreparationInProgress { try await Task.sleep(nanoseconds: 10_000_000) }
            }
            XCTAssertEqual(try contents(URL(fileURLWithPath: outer.bundlePath)), before, "\(kind)")
        }
    }

    // MARK: Support

    private final class FormState: ObservableObject {
        @Published var draft: NewVMDraft
        init(_ draft: NewVMDraft) { self.draft = draft }
    }

    private struct Form: View {
        let library: LibraryModel
        @ObservedObject var state: FormState
        var body: some View { CreateVMSheet(library: library, draft: $state.draft) }
    }

    /// Without a sheet around it, the form's dismiss closes this window.
    private func withSheet(_ library: LibraryModel, _ draft: NewVMDraft,
                           _ body: (NSView, FormState, () -> Bool) async throws -> Void) async throws {
        let state = FormState(draft)
        let host = NSHostingView(rootView: Form(library: library, state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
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

    /// The text of the accessibility element with `identifier`.
    private func text(_ identifier: String, in host: NSView) -> String? {
        func get(_ object: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
        }
        var pending: [NSObject] = [host]
        var seen = Set<ObjectIdentifier>()
        while let object = pending.popLast(), seen.count < 5_000 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            if get(object, "accessibilityIdentifier") as? String == identifier {
                return get(object, "accessibilityValue") as? String ?? get(object, "accessibilityLabel") as? String
            }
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
