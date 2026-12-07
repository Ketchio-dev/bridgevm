import SwiftUI

struct LibraryDashboardUnavailableRuntimeControls: View {
    let config: VMConfig
    @ObservedObject var model: ControlModel
    @ObservedObject var library: LibraryModel
    let showAdvanced: () -> Void

    var body: some View {
        LibraryDashboardActionBar(library: library, config: config, runtimeActive: model.running, lifecycleBusy: false,
            open: { LibraryDashboardPrimaryAction.perform(config: config, model: model, library: library) },
            showAdvanced: showAdvanced) {
            if model.running {
                Button("Shut Down", systemImage: "stop.fill") {
                    LibraryDashboardPrimaryAction.stop(config: config, model: model, library: library)
                }
                .help("Shut Down")
            }
        }
    }
}
