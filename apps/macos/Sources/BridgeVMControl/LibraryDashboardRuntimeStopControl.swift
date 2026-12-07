import SwiftUI

struct LibraryDashboardRuntimeStopControl: View {
    let config: VMConfig
    @ObservedObject var model: ControlModel
    @ObservedObject var library: LibraryModel
    @ObservedObject var session: HvfEngineSession
    let runtimeActive: Bool
    let lifecycleBusy: Bool

    /// The shut-down wait and Force Stop show under the whole action bar (LibraryDashboardRuntimeControls),
    /// not in this icon's column.
    var body: some View {
        if runtimeActive {
            Button("Shut Down", systemImage: "stop.fill") {
                LibraryDashboardPrimaryAction.stop(config: config, model: model, library: library)
            }
            .disabled(!presentation.isEnabled)
            .help(presentation.isEnabled ? "Shut Down" : "Shut Down: \(presentation.guidance)")
            .accessibilityHint(presentation.guidance)
            .accessibilityIdentifier("bridgevm.dashboard.runtime.stop")
        }
    }
}

extension LibraryDashboardRuntimeStopControl {
    var presentation: HvfRuntimeStopPresentation {
        .make(runtimeActive: runtimeActive, lifecycleBusy: lifecycleBusy,
              ownsRuntime: session.ownedProcessIdentity != nil)
    }
}
