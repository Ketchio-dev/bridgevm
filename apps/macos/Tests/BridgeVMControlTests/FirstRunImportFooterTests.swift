import AppKit
import SwiftUI
import XCTest
@testable import BridgeVMControl

@MainActor
final class FirstRunImportFooterTests: XCTestCase {
    func testImportButtonStaysVisibleWhileSmallWindowScrollsThroughOptionalSettings() async throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let library = LibraryModel(rootURL: fixture.library, migrateLegacy: false, startsModelsAutomatically: false)
        let page = FirstRunOptionalRecoveryFixture.WindowDraft(library: library, draft: FirstRunFormDraft(originalVMFilesOpened: true))
        let host = NSHostingView(rootView: page.groupBoxStyle(LibraryGroupBoxStyle()))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 460),
                              styleMask: [], backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = window.contentLayoutRect
        await FirstRunOptionalRecoveryFixture.settle(host)
        let fields = FirstRunOptionalRecoveryFixture.fields(host)
        XCTAssertEqual(fields.count, 4)
        let fileField = try XCTUnwrap(fields.dropFirst().first)
        FirstRunOptionalRecoveryFixture.edit(fileField, to: fixture.root.appendingPathComponent("absent.raw").path)
        await FirstRunOptionalRecoveryFixture.settle(host)

        let scroll = try XCTUnwrap(fileField.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let buttonHeight = NSButton(title: "Import", target: nil, action: nil).fittingSize.height
        func footerHeight() -> CGFloat {
            scroll.convert(scroll.bounds, to: nil).minY - window.contentLayoutRect.minY
        }

        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        let initialHeight = footerHeight()
        XCTAssertGreaterThanOrEqual(initialHeight, buttonHeight)
        let bottom = document.isFlipped ? document.bounds.maxY - scroll.contentView.bounds.height : document.bounds.minY
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        await FirstRunOptionalRecoveryFixture.settle(host)
        XCTAssertEqual(footerHeight(), initialHeight)
        let lastField = try XCTUnwrap(fields.last)
        let lastFieldRect = lastField.convert(lastField.bounds, to: document)
        XCTAssertTrue(scroll.documentVisibleRect.intersects(lastFieldRect))

        try await FirstRunOptionalRecoveryFixture.submit(host, library: library)
        XCTAssertNotNil(library.firstRunImportError)
        XCTAssertTrue(VMLibrary.list(rootURL: fixture.library).isEmpty)
    }

    /// Import was greyed out and nothing said why.
    func testGreyedOutImportSaysWhatIsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryModel(rootURL: root, migrateLegacy: false, startsModelsAutomatically: false)
        library.selectedID = LibraryModel.firstRunImportSelectionID
        let status = try XCTUnwrap(values(FirstRunImportStatusView.self, in: FirstRunView(library: library).body).first)
        XCTAssertEqual(status.hint, "Choose the Windows disk to continue.", "a new form says what Import needs")
        XCTAssertEqual(FirstRunImportStatusView.hint(displayName: "  ", diskPath: ""), "Choose the Windows disk to continue.")
        XCTAssertEqual(FirstRunImportStatusView.hint(displayName: "  ", diskPath: "/owned/disk.raw"), "Enter a name for the VM.")
        XCTAssertNil(FirstRunImportStatusView.hint(displayName: "Windows 11", diskPath: "/owned/disk.raw"))
    }

    private func values<T>(_ type: T.Type, in value: Any) -> [T] {
        if let result = value as? T { return [result] }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle != .class else { return [] }
        return mirror.children.flatMap { values(type, in: $0.value) }
    }
}
