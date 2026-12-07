import SwiftUI

/// One row of VM actions: the primary action, the runtime controls next to it as icon buttons, then
/// Settings, Advanced Controls and More. All buttons share one control size.
struct LibraryDashboardActionBar: View {
    let runtimeActive: Bool
    let lifecycleBusy: Bool
    let open: () -> Void
    let showAdvanced: () -> Void
    var showSettings: (() -> Void)?
    /// Checks the VM process and reads the library again, like Refresh Library in the command palette
    /// that messages point to.
    let refresh: () -> Void
    var clone: (() -> Void)?
    var cloneDisabled = false
    /// Shut Down, Restart and Pause while Windows runs, shown as icons beside the primary action.
    let runtime: AnyView

    init<Runtime: View>(runtimeActive: Bool, lifecycleBusy: Bool, open: @escaping () -> Void,
                        showAdvanced: @escaping () -> Void, showSettings: (() -> Void)? = nil,
                        refresh: @escaping () -> Void, clone: (() -> Void)? = nil, cloneDisabled: Bool = false,
                        @ViewBuilder runtime: () -> Runtime = { EmptyView() }) {
        self.runtimeActive = runtimeActive
        self.lifecycleBusy = lifecycleBusy
        self.open = open
        self.showAdvanced = showAdvanced
        self.showSettings = showSettings
        self.refresh = refresh
        self.clone = clone
        self.cloneDisabled = cloneDisabled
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
            Menu {
                Button("Refresh Library", systemImage: "arrow.clockwise", action: refresh)
                if let clone {
                    Button("Duplicate", systemImage: "plus.square.on.square", action: clone)
                        .disabled(cloneDisabled)
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("More Actions").accessibilityLabel("More Actions")
            .accessibilityIdentifier("bridgevm.dashboard.actions")
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.large)
    }
}
