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
            HvfMouseCaptureCommands()
        }
        #endif
    }
}

struct LibraryStartupView: View {
    @ObservedObject var startup: LibraryStartupCoordinator
    var body: some View {
        Group {
            if let model = startup.model {
                ContentView(library: model)
            } else {
                VStack(spacing: 16) {
                    if let failure = startup.failure {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                        Text("Couldn’t open the VM library").font(.title2)
                        Text(failure).textSelection(.enabled)
                        Button("Try Again") { Task { await startup.load() } }
                    } else {
                        ProgressView().accessibilityHidden(true)
                        Text("Opening your VM library").font(.title2)
                        Text("Checking for installations to recover before showing your VMs.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await startup.load() }
    }
}
