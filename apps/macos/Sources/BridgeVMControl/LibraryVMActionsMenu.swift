import AppKit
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

    private var name: String { title ?? "Actions for \(accessibleName ?? config.name)" }

    var body: some View {
        Menu {
            LibraryVMContextMenu(library: library, config: config, running: running)
        } label: {
            // The name goes on the symbol image: the menu button reads its description from the image,
            // so the label on the menu lost to the symbol's own "More" (or the system language's word).
            Image(nsImage: NSImage(systemSymbolName: "ellipsis", accessibilityDescription: name) ?? NSImage())
                .frame(width: size.width, height: size.height)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(name)
        .accessibilityIdentifier(identifier)
    }
}
