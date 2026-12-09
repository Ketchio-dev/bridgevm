#if canImport(AppKit)
import AppKit
import SwiftUI

struct ControlAppReopenPlan: Equatable {
    let showLibrary: Bool
    let displayIndices: [Int]
    /// A VM in App Windows: the Dock icon opens its Windows Start menu, as the VM window it would show is hidden and
    /// showing it would end App Windows. With two, the one whose app window is in front (`front`).
    var startMenuIndex: Int?

    static func make(hasVisibleWindows: Bool, runningVMs: [Bool], visibleDisplays: [Bool],
                     appWindows: [Bool] = [], front: Int? = nil) -> Self {
        if let front, appWindows.indices.contains(front), appWindows[front] {
            return .init(showLibrary: false, displayIndices: [], startMenuIndex: front)
        }
        if let index = appWindows.firstIndex(of: true) {
            return .init(showLibrary: false, displayIndices: [], startMenuIndex: index)
        }
        guard !hasVisibleWindows else { return .init(showLibrary: false, displayIndices: []) }
        return .init(showLibrary: true, displayIndices: runningVMs.indices.filter {
            runningVMs[$0] && !visibleDisplays[$0]
        })
    }
}

/// Keep the SwiftUI library window available after its close button, without creating a second model.
@MainActor
struct ControlLibraryWindow: NSViewRepresentable {
    static var window: NSWindow?
    final class Observer: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                window.isReleasedWhenClosed = false
                ControlLibraryWindow.window = window
            }
        }
    }
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {}

    /// A stopped display can outlive a closed library window or a replaced registration.
    static func show(_ vm: VMConfig, in library: LibraryModel) {
        if library.vms.contains(where: { $0.slug == vm.slug && $0.bundlePath == vm.bundlePath }) {
            library.proMode = false
            library.selectedID = vm.slug
        }
        show()
    }

    static func show() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}
#endif
