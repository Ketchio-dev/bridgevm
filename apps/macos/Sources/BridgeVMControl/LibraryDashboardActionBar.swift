import SwiftUI

/// One row of VM actions: the primary action, the runtime controls next to it as icon buttons, then
/// Settings, Advanced Controls and More Actions, the same VM actions menu as the workspace row.
/// All buttons share one control size.
struct LibraryDashboardActionBar: View {
    let library: LibraryModel
    let config: VMConfig
    let runtimeActive: Bool
    let lifecycleBusy: Bool
    let open: () -> Void
    let showAdvanced: () -> Void
    var showSettings: (() -> Void)?
    /// Shut Down, Restart and Pause while Windows runs, shown as icons beside the primary action.
    let runtime: AnyView

    init<Runtime: View>(library: LibraryModel, config: VMConfig, runtimeActive: Bool, lifecycleBusy: Bool,
                        open: @escaping () -> Void, showAdvanced: @escaping () -> Void, showSettings: (() -> Void)? = nil,
                        @ViewBuilder runtime: () -> Runtime = { EmptyView() }) {
        self.library = library
        self.config = config
        self.runtimeActive = runtimeActive
        self.lifecycleBusy = lifecycleBusy
        self.open = open
        self.showAdvanced = showAdvanced
        self.showSettings = showSettings
        self.runtime = AnyView(runtime())
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(lifecycleBusy ? "Working" : (runtimeActive ? "Open Display" : "Start"),
                   systemImage: runtimeActive ? "macwindow" : "play.fill", action: open)
                .buttonStyle(.borderedProminent)
                .fontWeight(.semibold)
                .disabled(lifecycleBusy)
                .accessibilityIdentifier("bridgevm.dashboard.primary")
            HStack(spacing: 6) { runtime }
                .labelStyle(.iconOnly)
            Spacer(minLength: 8)
            if let showSettings {
                Button("Settings", systemImage: "gearshape", action: showSettings)
                    .accessibilityIdentifier("bridgevm.runtime.settings.open")
            }
            // Still a button with this identifier: the product journeys press it.
            Button("Advanced Controls", systemImage: "wrench.and.screwdriver", action: showAdvanced)
                .labelStyle(.iconOnly)
                .help("Advanced Controls")
                .accessibilityIdentifier("bridgevm.dashboard.advanced")
            LibraryVMActionsMenu(library: library, config: config, size: CGSize(width: 26, height: 26),
                title: "More Actions", identifier: "bridgevm.dashboard.actions", running: runtimeActive)
                .help("More Actions")
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.large)
    }
}
