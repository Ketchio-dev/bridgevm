import SwiftUI

struct CreateWindowsInstallFields: View {
    /// Microsoft's Windows 11 Arm64 download page, as in the README and the install guide.
    static let windowsISODownload = URL(string: "https://www.microsoft.com/en-us/software-download/windows11arm64")!

    @Binding var draft: NewVMDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LibraryFileField(title: "Windows 11 Arm ISO", detail: "BridgeVM copies the ISO into the new VM and downloads the Microsoft-signed drivers Windows needs (about 95 MB, once).",
                accessibilityIdentifier: "bridgevm.create.windows.iso", path: $draft.isoPath, extensions: ["iso", "img", "dmg"])
            if let editions = draft.iso?.editions, editions.count > 1 {
                Picker("Edition", selection: $draft.edition) {
                    ForEach(editions, id: \.index) { Text($0.pickerLabel(in: editions)).tag(Optional($0.index)) }
                }
                .fixedSize()
                .accessibilityIdentifier("bridgevm.create.windows.edition")
            }
            Link("Download from Microsoft", destination: Self.windowsISODownload)
                .font(.callout)
                .accessibilityIdentifier("bridgevm.create.windows.iso.download")
            // SwiftUI leaves the collapsed rows out of the accessibility tree; automation opens
            // the group through the labelled button, as with the runtime diagnostics.
            DisclosureGroup(isExpanded: $draft.showsOwnDrivers) {
                VStack(alignment: .leading, spacing: 8) {
                    LibraryFileField(title: "Driver folder", detail: "Signed Arm64 storage, serial and network drivers.",
                        accessibilityIdentifier: "bridgevm.create.windows.guest-payload", path: $draft.driverFolder, chooseDirectory: true)
                    LibraryFileField(title: "SHA-256 manifest", detail: "The .tsv file that lists every driver file and its hash.",
                        accessibilityIdentifier: "bridgevm.create.windows.guest-manifest", path: $draft.driverManifest, extensions: ["tsv"])
                }
                .padding(.top, 6)
            } label: {
                Button("Use drivers you already have") { draft.showsOwnDrivers.toggle() }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bridgevm.create.windows.own-drivers")
            }
            .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
