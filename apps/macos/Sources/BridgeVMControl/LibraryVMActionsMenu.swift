import SwiftUI

/// The "…" menu of VM actions (LibraryVMContextMenu) beside a VM's workspace row and on its dashboard,
/// with the only accessibility identifier either menu has: an `AXMenuButton` without one refuses
/// every `AXIdentifier` read with kAXErrorFailure.
struct LibraryVMActionsMenu: View {
    static let identifier = "bridgevm.library.vm-actions"
    @ObservedObject var library: LibraryModel
    let config: VMConfig
    let size: CGSize
    var accessibleName: String? = nil
    /// The dashboard's menu keeps its own name and identifier.
    var title: String? = nil
    var identifier = Self.identifier
    var running = false

    var body: some View {
        Menu {
            LibraryVMContextMenu(library: library, config: config, running: running)
        } label: {
            Image(systemName: "ellipsis").frame(width: size.width, height: size.height)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(title ?? "Actions for \(accessibleName ?? config.name)")
        .accessibilityIdentifier(identifier)
    }
}
