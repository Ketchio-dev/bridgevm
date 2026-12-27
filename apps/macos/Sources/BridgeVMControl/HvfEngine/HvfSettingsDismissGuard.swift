import AppKit
import SwiftUI

/// Native sheet close requests use the same validation as Done and Escape, and quitting is let through
/// to the app delegate, which saves the open edits or brings back the one it could not save.
struct HvfSettingsDismissGuard: NSViewRepresentable {
    let draft: HvfVMSettingsDraft
    let shouldDismiss: () -> Bool
    let jumpToProblem: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(shouldDismiss: shouldDismiss, jumpToProblem: jumpToProblem) }
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        draft.revealProblem = { [weak coordinator = context.coordinator] in coordinator?.revealProblem() }
        DispatchQueue.main.async { context.coordinator.attach(view.window) }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.shouldDismiss = shouldDismiss
        context.coordinator.jumpToProblem = jumpToProblem
        DispatchQueue.main.async { context.coordinator.attach(view.window) }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.detach() }

    final class Coordinator: NSObject, NSWindowDelegate {
        var shouldDismiss: () -> Bool
        var jumpToProblem: () -> Void
        var activateApp: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
        weak var window: NSWindow?
        weak var previous: NSWindowDelegate?
        init(shouldDismiss: @escaping () -> Bool, jumpToProblem: @escaping () -> Void) {
            self.shouldDismiss = shouldDismiss
            self.jumpToProblem = jumpToProblem
        }
        func attach(_ window: NSWindow?) {
            guard let window, self.window !== window else { return }
            detach()
            self.window = window
            previous = window.delegate
            window.delegate = self
            // By default AppKit refuses to quit while a sheet is open, without asking the app delegate.
            window.preventsApplicationTerminationWhenModal = false
        }
        /// The sheet's parent window comes forward with it; in App Windows, Settings is a window of its own.
        func revealProblem() {
            guard let window else { return }
            let front = window.sheetParent ?? window
            activateApp()
            if front.isMiniaturized { front.deminiaturize(nil) }
            front.makeKeyAndOrderFront(nil)
            jumpToProblem()
        }
        func detach() {
            if window?.delegate === self { window?.delegate = previous }
            window = nil
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool { shouldDismiss() }
        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || previous?.responds(to: selector) == true
        }
        override func forwardingTarget(for selector: Selector!) -> Any? {
            previous?.responds(to: selector) == true ? previous : super.forwardingTarget(for: selector)
        }
    }
}
