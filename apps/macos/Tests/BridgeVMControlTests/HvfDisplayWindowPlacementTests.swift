#if canImport(AppKit)
import AppKit
import XCTest
@testable import BridgeVMControl

/// A VM's display window opens where that VM's window was last, and in full screen if it was; the
/// guest's first RESIZE then asks for that window's content size. Windows are made, never shown.
@MainActor
final class HvfDisplayWindowPlacementTests: XCTestCase {
    private let moved = NSRect(x: 60, y: 120, width: 1000, height: 660)

    func testAReopenedWindowGetsItsVMsSavedFrameAndAnotherVMsDoesNot() throws {
        let a = config(), b = config()
        defer { forget(a, b) }
        let first = controller(a)
        let window = try XCTUnwrap(first.window)
        let opened = window.frame
        XCTAssertEqual(window.contentRect(forFrameRect: opened).size, NSSize(width: 1280, height: 800), "nothing saved yet")
        window.setFrame(moved, display: false)
        window.close()

        let reopened = controller(a), other = controller(b)
        XCTAssertEqual(reopened.window?.frame, moved, "the same VM's window opens where it was")
        XCTAssertEqual(other.window?.frame, opened, "another VM's opens 1280x800 centred")
        reopened.close()
        other.close()
    }

    func testPictureInPictureKeepsTheNormalFrameAfterMovingClosingOrUsingFullScreen() throws {
        let vm = config()
        defer { forget(vm) }
        let first = controller(vm)
        let window = try XCTUnwrap(first.window)
        // The normal window must fit even on a 1024×768 runner. Otherwise
        // AppKit correctly moves it to keep its title bar and edges reachable.
        let moved = NSRect(x: 60, y: 120, width: 800, height: 500)
        window.setFrame(moved, display: false)
        first.state.enterPictureInPicture()
        XCTAssertEqual(window.level, .floating)
        XCTAssertTrue(first.state.pictureInPicture)
        XCTAssertLessThan(window.frame.width, moved.width)
        XCTAssertLessThan(window.frame.height, moved.height)
        window.setFrameOrigin(NSPoint(x: 50, y: 130))
        window.setContentSize(NSSize(width: 400, height: 250))
        let restore = try XCTUnwrap(window.titlebarAccessoryViewControllers.last?.view as? NSButton)
        XCTAssertNotNil(restore.image)
        XCTAssertEqual(restore.accessibilityLabel(), "Exit Picture in Picture")
        restore.performClick(nil)
        XCTAssertFalse(first.state.pictureInPicture)
        XCTAssertTrue(window.titlebarAccessoryViewControllers.isEmpty)
        XCTAssertEqual(window.frame, moved)
        XCTAssertEqual(window.level, .normal)

        first.state.enterPictureInPicture()
        post(NSWindow.willEnterFullScreenNotification, window)
        XCTAssertEqual(window.level, .normal)
        XCTAssertFalse(first.state.pictureInPicture)
        XCTAssertTrue(window.titlebarAccessoryViewControllers.isEmpty)
        post(NSWindow.didEnterFullScreenNotification, window)
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertEqual(window.frame, moved)
        XCTAssertFalse(first.state.pictureInPicture)

        first.state.enterPictureInPicture()
        window.close()
        let next = controller(vm)
        XCTAssertEqual(next.window?.frame, moved)
        XCTAssertEqual(next.window?.level, .normal)
        next.close()
    }

    func testFullScreenIsKeptPerVMAndItsFrameIsNeverSaved() throws {
        let a = config(), b = config()
        defer { forget(a, b) }
        let first = controller(a)
        let window = try XCTUnwrap(first.window)
        window.setFrame(moved, display: false)
        post(NSWindow.willEnterFullScreenNotification, window)
        window.setFrame(NSRect(x: 0, y: 0, width: 1728, height: 1117), display: false) // full screen's frame
        post(NSWindow.didEnterFullScreenNotification, window)
        XCTAssertTrue(HvfDisplayWindowPlacement(config: a).fullScreen)
        XCTAssertFalse(HvfDisplayWindowPlacement(config: b).fullScreen)
        window.close()
        post(NSWindow.didExitFullScreenNotification, window) // as AppKit may, once the window closed

        let second = controller(a)
        let reopened = try XCTUnwrap(second.window)
        XCTAssertTrue(second.placement.fullScreen, "closed in full screen, it reopens in full screen")
        XCTAssertEqual(reopened.frame, moved, "at the window's own frame, for when it leaves full screen")
        post(NSWindow.willEnterFullScreenNotification, reopened)
        post(NSWindow.didEnterFullScreenNotification, reopened)
        post(NSWindow.didExitFullScreenNotification, reopened)
        XCTAssertFalse(second.placement.fullScreen, "left full screen")
        reopened.close()
        XCTAssertFalse(controller(a).placement.fullScreen)
    }

    /// Two VMs whose windows were never moved both open centred: the second one steps off the first.
    func testANewWindowDoesNotOpenExactlyOnTopOfAnotherVMs() throws {
        let a = config(), b = config(), c = config()
        defer { forget(a, b, c) }
        let first = controller(a), second = controller(b), third = controller(c)
        defer { first.close(); second.close(); third.close() }
        let one = try XCTUnwrap(first.window), two = try XCTUnwrap(second.window), three = try XCTUnwrap(third.window)
        let centred = one.frame
        XCTAssertEqual(two.frame, centred)
        first.stepOff([])
        XCTAssertEqual(one.frame, centred, "alone, it stays centred")
        second.stepOff([one])
        XCTAssertNotEqual(two.frame.origin, one.frame.origin)
        third.stepOff([two, one])
        XCTAssertNotEqual(three.frame.origin, one.frame.origin)
        XCTAssertNotEqual(three.frame.origin, two.frame.origin)

        two.setFrame(moved, display: false)
        second.stepOff([one, three])
        XCTAssertEqual(two.frame, moved, "a place of its own is kept")
        one.setFrame(moved, display: false)
        UserDefaults.standard.set(true, forKey: second.placement.fullScreenKey)
        second.stepOff([one])
        XCTAssertEqual(two.frame, moved, "about to go full screen, it covers nothing")
    }

    func testCascadeStaysOnTheRestoredScreenAndBelowItsMenuBar() {
        let primary = NSRect(x: 0, y: 0, width: 1920, height: 1056)
        let below = NSRect(x: -1200, y: -900, width: 1440, height: 876) // menu bar above y = -24
        func step(_ frame: NSRect, clearOf others: [NSRect]) -> NSRect {
            let origin = HvfDisplayWindowPlacement.origin(of: frame, clearOf: others, visibleFrames: [primary, below])
            return NSRect(origin: origin, size: frame.size)
        }
        let first = NSRect(x: -1100, y: -780, width: 900, height: 660)
        let second = step(first, clearOf: [first])
        XCTAssertEqual(second, first.offsetBy(dx: 28, dy: -28))
        XCTAssertEqual(step(first, clearOf: [second, first]), first.offsetBy(dx: 56, dy: -56))

        // At the bottom right, stepping up would put the title bar under the menu bar. Only left fits.
        let edge = NSRect(x: -660, y: -900, width: 900, height: 868)
        XCTAssertEqual(step(edge, clearOf: [edge]), edge.offsetBy(dx: -28, dy: 0))
    }

    /// The display view fills the window's content, and only a shown view reports its size
    /// (FBLayerView.reportDisplaySize): the first RESIZE is the restored content size, not 1280x800.
    func testTheFirstResizeAsksForTheRestoredContentSize() throws {
        let fixture = try HvfRuntimeKeyboardDraftFixture()
        defer { fixture.remove() }
        let vm = config()
        defer { forget(vm) }
        let first = controller(vm)
        first.window?.setFrame(moved, display: false)
        first.close()
        try fixture.withSession { session in
            try fixture.negotiateOrderedInput(session)
            session.config.libraryContext = vm.libraryContext
            try autoreleasepool {
                let display = HvfDisplayWindowController(session: session, title: "vm")
                let window = try XCTUnwrap(display.window)
                let content = try XCTUnwrap(window.contentView).frame.size
                XCTAssertEqual(content, window.contentRect(forFrameRect: moved).size)
                XCTAssertNotEqual(content, NSSize(width: 1280, height: 800))
                session.displayViewResized(to: content, scale: window.backingScaleFactor, settled: true)
                XCTAssertEqual(try fixture.bytes(fixture.input),
                               Data("RESIZE \(Int(content.width))x\(Int(content.height))\n".utf8))
                display.close()
            }
        }
    }

    func testFramebufferFitsACompactVMWindow() throws {
        let vm = config()
        defer { forget(vm) }
        let running = session(vm)
        running.connectionState = .connected(host: "fixture")
        let display = HvfDisplayWindowController(session: running, title: "vm")
        defer { display.close() }
        let window = try XCTUnwrap(display.window)
        let content = try XCTUnwrap(window.contentView)
        window.setContentSize(NSSize(width: 480, height: 300))
        content.layoutSubtreeIfNeeded()

        func framebuffer(in view: NSView) -> FBLayerView? {
            if let surface = view as? FBLayerView { return surface }
            return view.subviews.lazy.compactMap { framebuffer(in: $0) }.first
        }
        let surface = try XCTUnwrap(framebuffer(in: content))
        XCTAssertEqual(surface.convert(surface.bounds, to: content), content.bounds)
    }

    /// Keys typed into a just-opened VM window (at the Windows sign-in screen, say) reach Windows: the
    /// display takes the keyboard when it joins the window, not only after a click.
    func testTheDisplayTakesTheKeyboardWhenTheWindowOpens() throws {
        let vm = config()
        defer { forget(vm) }
        let display = HvfDisplayWindowController(session: session(vm), title: "vm")
        defer { display.close() }
        let window = try XCTUnwrap(display.window)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        func framebuffer(in view: NSView) -> FBLayerView? {
            if let surface = view as? FBLayerView { return surface }
            return view.subviews.lazy.compactMap { framebuffer(in: $0) }.first
        }
        let surface = try XCTUnwrap(framebuffer(in: content))
        XCTAssertTrue(window.firstResponder === surface)
    }

    /// Deleting a VM forgets its window's frame and full screen: a new VM given the same name (and so the same
    /// id) opens as a new window, not in the deleted VM's full screen.
    func testDeletingAVMForgetsItsWindowFrameAndFullScreen() async throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config("window-state-" + UUID().uuidString.prefix(8).lowercased())
        fixture.save(saved)
        let name = "BridgeVM display vm " + saved.slug
        defer { NSWindow.removeFrame(usingName: name); UserDefaults.standard.removeObject(forKey: name + " full screen")
            UserDefaults.standard.removeObject(forKey: name + " second full screen") }
        UserDefaults.standard.set(true, forKey: name + " full screen")
        UserDefaults.standard.set(true, forKey: name + " second full screen")
        UserDefaults.standard.set("0 0 800 600 0 0 1920 1080 ", forKey: "NSWindow Frame " + name)
        var pending: LibraryActionJob?
        let library = LibraryModel(rootURL: fixture.root, migrateLegacy: false,
            actionScheduler: { pending = $0 }, deletionOperation: { config, root, _ in
                let deleted = LibraryDeletionReferences.delete(config, rootURL: root)
                XCTAssertTrue(UserDefaults.standard.bool(forKey: name + " full screen"), "leave window state to the main actor")
                return LibraryDeletionResult(outcome: deleted ? .deleted : .failed)
            }, startsModelsAutomatically: false)
        library.confirmDeletion(saved)
        let job = try XCTUnwrap(pending)
        await job()
        XCTAssertTrue(library.vms.isEmpty)
        XCTAssertNil(UserDefaults.standard.object(forKey: name + " full screen"))
        XCTAssertNil(UserDefaults.standard.object(forKey: name + " second full screen"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "NSWindow Frame " + name))
    }

    private func controller(_ config: HvfEngineConfig) -> HvfDisplayWindowController {
        HvfDisplayWindowController(session: session(config), title: "vm")
    }

    private func post(_ name: Notification.Name, _ window: NSWindow) {
        NotificationCenter.default.post(name: name, object: window)
    }

    private func session(_ config: HvfEngineConfig) -> HvfEngineSession {
        HvfEngineSession(config: config, repoRoot: URL(fileURLWithPath: config.evidenceDir)) { _ in false }
    }

    /// A library VM with an id of its own, so the app's defaults keep nothing of another test's.
    private func config() -> HvfEngineConfig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("window-frame-" + UUID().uuidString)
        let id = "window-frame-test-" + UUID().uuidString
        let vm = VMConfig(id: id, name: id, displayName: id, backendKind: "hvf-engine",
            bootMode: "windows-hvf", bundlePath: root.appendingPathComponent("bundle").path,
            runnerPath: "", launchSpecPath: "", handoffPath: "", sshKeyPath: "", sshUser: "",
            leasesPath: "", guestName: id, displayWidth: 1280, displayHeight: 800)
        return HvfEngineConfig(targetDiskPath: root.appendingPathComponent("disk").path,
            uefiVarsPath: root.appendingPathComponent("vars").path, evidenceDir: root.path,
            watchdogMs: nil, ramMiB: 6144, smpCpus: 4, clipboardSync: true, shareHostDir: nil, shareGuestDir: nil,
            virtioNet: true, virtioGpu3d: false, nvmeBufferedIO: true,
            ctlFilePath: root.appendingPathComponent("agent.ctl").path,
            libraryContext: HvfLibraryLaunchContext(config: vm, rootURL: root))
    }

    private func forget(_ configs: HvfEngineConfig...) {
        for config in configs {
            let placement = HvfDisplayWindowPlacement(config: config)
            NSWindow.removeFrame(usingName: placement.frameName)
            UserDefaults.standard.removeObject(forKey: placement.fullScreenKey)
        }
    }
}
#endif
