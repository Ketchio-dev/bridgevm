import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
struct BridgeVMControlApp: App {
#if canImport(AppKit)
    @NSApplicationDelegateAdaptor(ControlAppDelegate.self) private var appDelegate
#endif
    @StateObject private var startup: LibraryStartupCoordinator
    init() {
        guard let owner = NativeRuntimeAppOwner.prepared else {
            preconditionFailure("Native library owner must be admitted before model creation")
        }
        _startup = StateObject(wrappedValue: owner.libraryStartup())
    }
    var body: some Scene {
        WindowGroup("BridgeVM") {
            LibraryStartupView(startup: startup)
                .frame(minWidth: 480, minHeight: 250)
                .background(ControlLibraryWindow())
        }
        .controlWindowPresentation()
        // Files opened from Finder or the Dock go to ControlAppDelegate, never to a new library window.
        .handlesExternalEvents(matching: [])
        #if canImport(AppKit)
        .commands {
            ControlLibraryCommands()
            HvfVirtualMachineCommands()
        }
        #endif
    }
}
