import Foundation
import XCTest
@testable import BridgeVMControl

/// Tiny images made by hdiutil stand in for the Windows ISO.
final class HvfWindowsInstallISOCheckTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridgevm-iso-check-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Create used to copy and seal any readable file; only Start then said it was the wrong ISO.
    func testCreateRefusesAFileThatIsNotADiscImageBeforeMakingTheVM() throws {
        let iso = root.appendingPathComponent("Windows.iso")
        try Data(count: 4096).write(to: iso)
        let library = root.appendingPathComponent("library", isDirectory: true)
        let request = NativeCLICreateWindowsOptions(name: "VM", isoPath: iso.path, diskGiB: 64, memoryMiB: 6_144,
            cpuCount: 4, resolution: .init(width: 1440, height: 900), networkEnabled: true)
        let options = NativeCLIOptions(command: .createWindows(request), libraryRoot: library,
                                       json: true, showHelp: false)

        XCTAssertThrowsError(try NativeCLI.executeCreateWindows(request, options)) {
            XCTAssertEqual($0.localizedDescription, HvfWindowsInstallISOCheck.notDiskImage)
            // Invalid media exits 2, as the help says; 1 would mean the VM may have been made.
            guard case NativeCLIError.invalid = $0 else { return XCTFail("\($0) exits 1") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.path))
        // An ISO whose drive was ejected is not called "not a disc image".
        XCTAssertEqual(HvfWindowsInstallISOCheck.problem(isoPath: root.appendingPathComponent("ejected.iso").path),
                       CreateFailure.isoUnreadable)
    }

    func testX64ImageIsRefusedArmImagePassesAndNeitherStaysAttached() throws {
        let x64 = try image("x64", bootFile: "efi/boot/bootx64.efi")
        // Any letter case, like the script's `find -ipath`.
        let arm = try image("arm", bootFile: "EFI/BOOT/BOOTAA64.EFI")

        XCTAssertEqual(HvfWindowsInstallISOCheck.problem(isoPath: x64.path), HvfWindowsInstallISOCheck.notArm64)
        XCTAssertNil(HvfWindowsInstallISOCheck.problem(isoPath: arm.path))
        XCTAssertFalse(try hdiutil(["info"]).contains(root.lastPathComponent))
    }

    func testNewVMDoesNotOfferToCreateWithTheWrongInstaller() throws {
        let windows = try image("Windows", bootFile: "efi/boot/bootaa64.efi")
        let pc = try image("PC", bootFile: "efi/boot/bootx64.efi", windows: "other/file")
        let linux = try image("Linux", bootFile: "efi/boot/bootaa64.efi", windows: "other/file")
        var draft = NewVMDraft.new(.installWindows, file: pc)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: pc.path)
        XCTAssertFalse(draft.ready)
        draft.kind = .linux
        for file in [windows, pc, linux] {
            draft.diskPath = file.path
            XCTAssertFalse(draft.ready, "wait for inspection")
            draft.linuxISO = HvfWindowsInstallISOCheck.inspect(isoPath: file.path, linux: true)
            XCTAssertEqual(draft.ready, file == linux, file.lastPathComponent)
        }

        // The user replaces the download, then chooses the same path again.
        try FileManager.default.removeItem(at: linux)
        try FileManager.default.moveItem(at: pc, to: linux)
        draft.diskPath = linux.path
        XCTAssertFalse(draft.ready)
        let replacement = try XCTUnwrap(draft.installerToRead)
        draft.linuxISO = HvfWindowsInstallISOCheck.inspect(isoPath: replacement, linux: true)
        XCTAssertFalse(draft.ready)
    }

    func testCreateLinuxThroughTheCLIUsesAnARMInstallerInPlaceAndANewDisk() throws {
        let linux = try image("Linux ARM", bootFile: "efi/boot/bootaa64.efi", windows: "other/file")
        let pc = try image("PC", bootFile: "efi/boot/bootx64.efi", windows: "other/file")
        let windows = try image("Windows", bootFile: "efi/boot/bootaa64.efi")
        let library = root.appendingPathComponent("library")
        let args = ["--library", library.path, "create-linux", "Fedora", "--no-network", "--no-clipboard",
                    "--cpus", "1", "--disk-gib", "16", "--json", "--iso"]
        func create(_ input: URL) throws -> NativeCLIImportDisk {
            let options = try NativeCLIOptions.parse(arguments: args + [input.path])
            guard case let .importDisk(inputs) = options.command else { throw CocoaError(.fileReadUnknown) }
            return NativeCLIImportDisk.run(inputs, libraryRoot: options.libraryRoot)
        }
        for wrong in [pc, windows, root.appendingPathComponent("PC/other/file")] {
            XCTAssertFalse(try create(wrong).complete)
            XCTAssertTrue(VMLibrary.list(rootURL: library).isEmpty)
        }
        for extra in [["--vars", "/vars.fd"], ["--disk", "/disk.raw"], ["--edition", "1"], ["--iso", linux.path]] {
            XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: args + [linux.path] + extra))
        }
        let before = try Data(contentsOf: linux)
        let result = try create(linux)
        XCTAssertEqual(result.schema, "bridgevm.app-create-linux.v1")
        XCTAssertTrue(result.complete, result.text)
        XCTAssertTrue(result.text.contains("Keep the ISO"))
        let saved = try NativeLibraryReader.readConfig(rootURL: library, id: XCTUnwrap(result.id))
        XCTAssertTrue(saved.isLinux)
        XCTAssertEqual(saved.isoPath, linux.standardizedFileURL.path)
        XCTAssertFalse(saved.sharesClipboard)
        XCTAssertEqual(saved.networkEnabled, false)
        XCTAssertEqual(saved.cpuCount, 1)
        XCTAssertNil(saved.sharedFolder)
        let disk = URL(fileURLWithPath: try XCTUnwrap(saved.diskPath))
        XCTAssertEqual(try disk.resourceValues(forKeys: [.fileSizeKey]).fileSize, 16 << 30)
        XCTAssertEqual(try Data(contentsOf: linux), before)
        XCTAssertFalse(try hdiutil(["info"]).contains(root.lastPathComponent))
    }

    func testChoosingTheSamePathAgainReadsTheReplacementInstaller() throws {
        let arm = try image("arm", bootFile: "efi/boot/bootaa64.efi")
        let file = root.appendingPathComponent("Windows.iso")
        var draft = NewVMDraft.new(.installWindows, file: file)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: file.path)
        XCTAssertTrue(try XCTUnwrap(draft.hint).contains("then choose the ISO again"))

        try FileManager.default.moveItem(at: arm, to: file)
        draft.isoPath = file.path
        XCTAssertEqual(draft.installerToRead, file.path)
        XCTAssertFalse(draft.ready)
        if let path = draft.installerToRead { draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: path) }
        XCTAssertTrue(draft.ready, draft.hint ?? "")
    }

    func testAnImageTheUserAlreadyOpenedStaysOpen() throws {
        let arm = try image("arm", bootFile: "efi/boot/bootaa64.efi")
        let mount = root.appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        _ = try hdiutil(["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, arm.path])
        defer { _ = try? hdiutil(["detach", mount.path, "-force"]) }

        XCTAssertNil(HvfWindowsInstallISOCheck.problem(isoPath: arm.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.appendingPathComponent("efi/boot/bootaa64.efi").path))
    }

    func testReplacingAnOpenImageChecksTheNewFileWithoutEjectingTheOldOne() throws {
        let arm = try image("opened", bootFile: "efi/boot/bootaa64.efi")
        let replacement = try image("other", bootFile: "efi/boot/bootx64.efi")
        let mount = root.appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        _ = try hdiutil(["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, arm.path])
        defer { _ = try? hdiutil(["detach", mount.path, "-force"]) }
        // hdiutil info may still report the original path for the mounted Arm image.
        XCTAssertEqual(rename(replacement.path, arm.path), 0)
        XCTAssertEqual(HvfWindowsInstallISOCheck.problem(isoPath: arm.path), HvfWindowsInstallISOCheck.notArm64)
        try Data(count: 4096).write(to: arm, options: .atomic)
        XCTAssertEqual(HvfWindowsInstallISOCheck.problem(isoPath: arm.path), HvfWindowsInstallISOCheck.notDiskImage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.appendingPathComponent("efi/boot/bootaa64.efi").path))
    }

    @MainActor
    func testFailedAttachOfAnOpenInstallerOffersRetryNotAnotherDownload() async throws {
        let iso = try image("busy", bootFile: "efi/boot/bootaa64.efi")
        let mount = root.appendingPathComponent("already-open", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        _ = try hdiutil(["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, iso.path])
        defer { _ = try? hdiutil(["detach", mount.path, "-force"]) }
        let fixture = try HvfWindowsInstallStagingFixture()
        defer { fixture.remove() }
        let plan = HvfWindowsInstallPlan(repoRoot: fixture.root, libraryRoot: fixture.library,
            bundlePath: fixture.bundle.path, slug: fixture.plan.slug, request: .init(isoPath: iso.path, diskGiB: 64))
        let scripts = fixture.root.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: false)
        let failed = "echo '[build-src] attaching ISO'\necho 'hdiutil: attach failed - 리소스 사용 중' >&2\nexit 1\n"
        try Data(failed.utf8).write(to: scripts.appendingPathComponent("build-hvf-windows-scripted-source.sh"))
        let queue = HvfWindowsInstallPipelineQueue()
        let session = HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue,
            execution: .init(prepareMedia: { _ in }))
        await session.start()?.value
        await queue.runNext()
        guard case let .failed(message) = session.stage else { return XCTFail("Expected a failed attach") }
        XCTAssertTrue(message.contains("already open"), message)
        XCTAssertTrue(message.contains("Try Again"))
        XCTAssertNil(session.replacement)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.appendingPathComponent("sources/install.wim").path))

        // A failure later in the copy isn't an attach failure, even if the image is still open.
        let later = "echo '[build-src] attaching ISO'\necho '[build-src] ISO mounted at /example'\nexit 1\n"
        try Data(later.utf8).write(to: scripts.appendingPathComponent("build-hvf-windows-scripted-source.sh"))
        await session.start()?.value
        await queue.runNext()
        XCTAssertEqual(session.stage, .failed(HvfWindowsInstallSession.setupFilesFailed))
        XCTAssertEqual(session.replacement, .installer)
    }

    /// The menu's names and numbers come from the image itself; an install.esd has the same header.
    func testTheEditionsAreReadFromTheImageAndTheChosenOneReachesTheSetupScript() throws {
        let xml = "<WIM><IMAGE INDEX=\"1\"><NAME>Windows 11 Home</NAME></IMAGE>"
            + "<IMAGE INDEX=\"3\"><NAME>Pro</NAME><DISPLAYNAME>Windows 11 Pro</DISPLAYNAME></IMAGE></WIM>"
        let content = wim(xml)
        let both = [HvfWindowsEdition(index: 1, name: "Windows 11 Home"), .init(index: 3, name: "Windows 11 Pro")]

        for name in ["install.wim", "install.esd"] {
            let iso = try image("two-" + name, bootFile: "efi/boot/bootaa64.efi", windows: "sources/" + name, content)
            let list = try NativeCLIOptions.parse(arguments: ["windows-editions", iso.path, "--json"])
            XCTAssertEqual(list.command, .windowsEditions(iso.path))
            XCTAssertTrue(list.json)
            XCTAssertEqual(try NativeCLICreateWindows.editions(in: iso.path), both)
        }
        let empty = try image("empty", bootFile: "efi/boot/bootaa64.efi", windows: "sources/other")
        XCTAssertEqual(HvfWindowsInstallISOCheck.problem(isoPath: empty.path), HvfWindowsInstallISOCheck.noWindows)

        XCTAssertNil(try NativeCLICreateWindows.edition(nil, in: both))
        XCTAssertEqual(try NativeCLICreateWindows.edition("windows 11 pro", in: both), both[1])
        XCTAssertThrowsError(try NativeCLICreateWindows.edition("Pro", in: both)) {
            XCTAssertTrue($0.localizedDescription.contains("Windows 11 Home, Windows 11 Pro"))
        }
        let plan = HvfWindowsInstallPlan(repoRoot: root, bundlePath: root.path, slug: "vm",
                                         request: .init(isoPath: "/w.iso", diskGiB: 64, edition: 3))
        XCTAssertEqual(plan.sourceBuildCommand().environment["WINDOWS_IMAGE_INDEX"], "3")
        XCTAssertEqual(plan.sourceBuildCommand().environment["BRIDGEVM_EDITION_TOKEN"], "", "Legacy index-only request")
    }

    func testCreateDoesNotReuseAnEditionIndexAfterTheISOChanges() throws {
        let file = try image("Windows", bootFile: "efi/boot/bootaa64.efi", windows: "sources/install.wim",
                             wim("<WIM><IMAGE INDEX=\"1\"><NAME>Home</NAME></IMAGE><IMAGE INDEX=\"3\"><NAME>Pro</NAME></IMAGE></WIM>"))
        var draft = NewVMDraft.new(.installWindows, file: file)
        draft.iso = HvfWindowsInstallISOCheck.inspect(isoPath: file.path)
        draft.edition = 3
        XCTAssertNil(draft.confirmWindowsISO(try XCTUnwrap(draft.iso)))
        XCTAssertEqual(draft.edition, 3)
        XCTAssertEqual(draft.iso?.editions.last?.name, "Pro")
        XCTAssertTrue(draft.ready)

        let replacement = try image("Replacement", bootFile: "efi/boot/bootaa64.efi", windows: "sources/install.wim",
                                    wim("<WIM><IMAGE INDEX=\"3\"><NAME>Home</NAME></IMAGE></WIM>"))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: replacement, to: file)
        let current = HvfWindowsInstallISOCheck.inspect(isoPath: file.path)
        XCTAssertTrue(try XCTUnwrap(draft.confirmWindowsISO(current)).contains("Home"))
        XCTAssertEqual(draft.iso?.editions, [.init(index: 3, name: "Home")])
        XCTAssertNil(draft.confirmWindowsISO(current), "Allow a deliberate retry")
    }

    func testRestoredInstallerMustStillHaveTheSelectedEditionAtItsOriginalIndex() throws {
        let file = root.appendingPathComponent("install.esd")
        let original = wim(#"<WIM><IMAGE INDEX="3"><NAME>Pro</NAME></IMAGE></WIM>"#)
        try original.write(to: file)
        let edition = try XCTUnwrap(NativeCLICreateWindows.edition("pro", in: HvfWindowsEdition.read(file)))
        let library = root.appendingPathComponent("library")
        let saved = try NativeCLICreateWindows.requireCreated(VMLibrary.createWindowsHVFInstall(
            name: "Restore", isoPath: file.path, edition: edition, diskGiB: 64, drivers: .synthetic, libraryRoot: library))
        let request = try HvfWindowsInstallRequest.read(bundlePath: saved.bundlePath)
        XCTAssertEqual(request.editionName, "Pro")
        let plan = HvfWindowsInstallPlan(repoRoot: root, bundlePath: saved.bundlePath, slug: saved.slug, request: request)
        let env = plan.sourceBuildCommand().environment
        XCTAssertEqual(env["BRIDGEVM_EDITION_CHECKER"], Bundle.main.executableURL?.path)
        let args = ["--check-windows-edition", file.path, try XCTUnwrap(env["WINDOWS_IMAGE_INDEX"]),
                    try XCTUnwrap(env["BRIDGEVM_EDITION_TOKEN"])]
        XCTAssertTrue(HvfWindowsEdition.matches(args))
        try wim(#"<WIM><IMAGE INDEX="1"><NAME>Pro</NAME></IMAGE><IMAGE INDEX="3"><NAME>Home</NAME></IMAGE></WIM>"#).write(to: file)
        XCTAssertFalse(HvfWindowsEdition.matches(args), "Never silently switch to Home or remap Pro to index 1")
        try Data().write(to: file)
        XCTAssertFalse(HvfWindowsEdition.matches(args))
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(HvfWindowsEdition.matches(args))
        try original.write(to: file)
        XCTAssertTrue(HvfWindowsEdition.matches(args))
    }

    func testDuplicateLocalizedNamesKeepTheirImageNumbersAndBlankDisplayNameUsesName() throws {
        let file = root.appendingPathComponent("install.wim")
        try wim("""
            <WIM>
            <IMAGE INDEX="1"><NAME>Home</NAME><DISPLAYNAME>윈도우</DISPLAYNAME></IMAGE>
            <IMAGE INDEX="3"><NAME>Pro</NAME><DISPLAYNAME>윈도우</DISPLAYNAME></IMAGE>
            <IMAGE INDEX="5"><NAME>Education</NAME><DISPLAYNAME>  </DISPLAYNAME></IMAGE>
            </WIM>
            """).write(to: file)
        let editions = HvfWindowsEdition.read(file)
        XCTAssertEqual(editions.map { $0.pickerLabel(in: editions) }, ["Image 1: 윈도우", "Image 3: 윈도우", "Education"])
        XCTAssertNil(try NativeCLICreateWindows.edition(nil, in: editions))
        XCTAssertEqual(try NativeCLICreateWindows.edition("education", in: editions)?.index, 5)
        XCTAssertThrowsError(try NativeCLICreateWindows.edition("윈도우", in: editions)) { error in
            guard case NativeCLIError.invalid(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("--edition-index (1, 3)"))
        }
        let arguments = ["create-windows", "Test", "--iso", file.path, "--edition-index", "3"]
        let options = try NativeCLIOptions.parse(arguments: arguments, defaultLibrary: root)
        guard case let .createWindows(create) = options.command else { return XCTFail("not a create command") }
        let choice = try NativeCLICreateWindows.edition(create.edition, index: create.editionIndex, in: editions)
        XCTAssertEqual(choice, editions[1], "use the image number, not the third entry")
        XCTAssertThrowsError(try NativeCLICreateWindows.edition(nil, index: 2, in: editions))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: arguments + ["--edition", "Education"]))
        XCTAssertThrowsError(try NativeCLIOptions.parse(arguments: Array(arguments.dropLast()) + ["0"]))
        let library = root.appendingPathComponent("library")
        let created = try NativeCLICreateWindows.create(create, edition: choice, drivers: .synthetic, libraryRoot: library)
        let vm = try NativeLibraryReader.readConfig(rootURL: library, id: created.id)
        let pending = try HvfWindowsInstallRequest.read(bundlePath: vm.bundlePath)
        XCTAssertEqual(pending.edition, 3)
        XCTAssertEqual(pending.editionName, "윈도우")

        var draft = NewVMDraft(isoPath: file.path)
        draft.iso = .init(editions: editions)
        draft.edition = 3
        XCTAssertNil(draft.confirmWindowsISO(.init(editions: editions)))
        let selected = try XCTUnwrap(editions.first { $0.index == draft.edition })
        XCTAssertEqual(selected, .init(index: 3, name: "윈도우"))
        let request = HvfWindowsInstallRequest(isoPath: file.path, diskGiB: 64, edition: selected.index, editionName: selected.name)
        XCTAssertTrue(request.save(bundlePath: root.path))
        let saved = try HvfWindowsInstallRequest.read(bundlePath: root.path)
        let plan = HvfWindowsInstallPlan(repoRoot: root, bundlePath: root.path, slug: "vm", request: saved)
        let env = plan.sourceBuildCommand().environment
        XCTAssertEqual(env["WINDOWS_IMAGE_INDEX"], "3")
        XCTAssertEqual(env["BRIDGEVM_EDITION_TOKEN"], HvfWindowsEdition.nameToken("윈도우"))
    }

    private func image(_ name: String, bootFile: String, windows: String = "sources/install.wim",
                       _ content: Data = Data("wim".utf8)) throws -> URL {
        let image = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(windows)
        try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: image)
        let file = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(bootFile)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("boot".utf8).write(to: file)
        let iso = root.appendingPathComponent("\(name).iso")
        _ = try hdiutil(["makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-o", iso.path,
                         root.appendingPathComponent(name).path])
        return iso
    }

    private func wim(_ xml: String) -> Data {
        let block = Data([0xff, 0xfe]) + xml.data(using: .utf16LittleEndian)!
        var wim = Data("MSWIM\0\0\0".utf8) + Data(count: 200)
        withUnsafeBytes(of: UInt64(block.count).littleEndian) { wim.replaceSubrange(72..<80, with: $0) }
        withUnsafeBytes(of: UInt64(208).littleEndian) { wim.replaceSubrange(80..<88, with: $0) }
        return wim + block
    }

    private func hdiutil(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "hdiutil", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: arguments.joined(separator: " ")])
        }
        return String(decoding: data, as: UTF8.self)
    }
}
