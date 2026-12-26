import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor final class CreateVMISORecoveryTests: XCTestCase {
    func testReconnectAndCancelKeepRejectionUntilTheISOIsChosenAgain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Windows.iso")
        var draft = NewVMDraft.new(.installWindows, file: file)
        draft.name = "개발용"
        let binding = Binding(get: { draft }, set: { draft = $0 })
        // Missing path takes the early unreadable branch; never inspect an actual file here.
        let missing = HvfWindowsInstallISOCheck.inspect(isoPath: file.path)
        XCTAssertEqual(missing.problem, CreateFailure.isoUnreadable)
        let refusal = draft.confirmWindowsISO(missing)
        XCTAssertEqual(refusal, draft.hint)
        XCTAssertTrue(try XCTUnwrap(draft.hint).contains("then choose the ISO again"))
        try Data().write(to: file)
        let chooser = SelectionPanelStub()
        LibraryFileField.choose(with: chooser, directory: false, path: binding.isoPath)
        chooser.url = root.appendingPathComponent("another.iso")
        chooser.complete(.cancel)
        XCTAssertEqual(draft.isoPath, file.path)
        XCTAssertEqual(draft.name, "개발용")
        XCTAssertFalse(draft.ready)
        XCTAssertNil(draft.installerToRead)
        // The download is replaced outside of the sheet. No mount, just a simulated failed result.
        draft.iso = .init(problem: HvfWindowsInstallISOCheck.notDiskImage)
        try Data([1, 2, 3]).write(to: file, options: .atomic)
        XCTAssertFalse(draft.ready)
        XCTAssertNil(draft.installerToRead)
        let retry = SelectionPanelStub()
        LibraryFileField.choose(with: retry, directory: false, path: binding.isoPath)
        retry.url = file
        retry.complete(.OK)
        XCTAssertEqual(draft.installerToRead, file.path)
        XCTAssertFalse(draft.ready, "Rechoosing requests inspection, not acceptance")

        draft.kind = .linux
        draft.diskPath = file.path
        draft.linuxISO = .init(problem: HvfLinuxGuest.text(CreateFailure.isoUnreadable, linux: true))
        XCTAssertEqual(draft.hint, HvfLinuxGuest.text(try XCTUnwrap(refusal), linux: true))
    }
}
