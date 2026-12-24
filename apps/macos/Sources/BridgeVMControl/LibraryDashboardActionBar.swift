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
    /// nil for a Linux VM: Advanced Controls are about Windows, its TPM and Guest Tools.
    let showAdvanced: (() -> Void)?
    var showSettings: (() -> Void)?
    /// Shut Down, Restart and Pause while Windows runs, shown as icons beside the primary action.
    let runtime: AnyView

    init<Runtime: View>(library: LibraryModel, config: VMConfig, runtimeActive: Bool, lifecycleBusy: Bool,
                        open: @escaping () -> Void, showAdvanced: (() -> Void)?, showSettings: (() -> Void)? = nil,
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

    /// One row when it fits. A narrow dashboard (a medium window, or the detail column of a wide one
    /// near its breakpoint) moves the runtime icons to a second row, then shows Settings as an icon,
    /// so no title is cut short.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(stacked: false, compactSettings: false)
            row(stacked: true, compactSettings: false)
            row(stacked: true, compactSettings: true)
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.large)
    }

    @ViewBuilder private func row(stacked: Bool, compactSettings: Bool) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    primary
                    Spacer(minLength: 8)
                    trailing(compactSettings: compactSettings)
                }
                runtimeIcons
            }
        } else {
            HStack(spacing: 8) {
                primary
                runtimeIcons
                Spacer(minLength: 8)
                trailing(compactSettings: false)
            }
        }
    }

    private var primary: some View {
        Button(lifecycleBusy ? "Working…" : runtimeActive ? "Open Display"
                   : HvfSuspend.isSuspended(bundlePath: config.bundlePath) ? "Resume" : "Start",
               systemImage: runtimeActive ? "macwindow" : "play.fill", action: open)
            .buttonStyle(.borderedProminent)
            .fontWeight(.semibold)
            .fixedSize()
            .disabled(lifecycleBusy)
            .accessibilityIdentifier("bridgevm.dashboard.primary")
    }

    private var runtimeIcons: some View {
        HStack(spacing: 6) { runtime }
            .labelStyle(.iconOnly)
    }

    @ViewBuilder private func trailing(compactSettings: Bool) -> some View {
        if let showSettings {
            let settings = Button("Settings", systemImage: "gearshape", action: showSettings)
                .help("Settings")
                .accessibilityIdentifier("bridgevm.runtime.settings.open")
            if compactSettings { settings.labelStyle(.iconOnly) } else { settings.fixedSize() }
        }
        // Still a button with this identifier: the product journeys press it.
        if let showAdvanced {
            Button("Advanced Controls", systemImage: "wrench.and.screwdriver", action: showAdvanced)
                .labelStyle(.iconOnly)
                .help("Advanced Controls")
                .accessibilityIdentifier("bridgevm.dashboard.advanced")
        }
        LibraryVMActionsMenu(library: library, config: config, size: CGSize(width: 26, height: 26),
            title: "More Actions", identifier: "bridgevm.dashboard.actions", running: runtimeActive)
            .help("More Actions")
    }
}

