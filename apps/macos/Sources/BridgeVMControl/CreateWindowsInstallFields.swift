import SwiftUI

struct CreateWindowsInstallFields: View {
    /// Microsoft's Windows 11 Arm64 download page, as in the README and the install guide.
    static let windowsISODownload = URL(string: "https://www.microsoft.com/en-us/software-download/windows11arm64")!

    @Binding var isoPath: String
    @Binding var drivers: CreateVMDriverSelection
    let fetchDrivers: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LibraryFileField(title: "Windows 11 Arm ISO", detail: "BridgeVM copies the ISO into the new VM.",
                accessibilityIdentifier: "bridgevm.create.windows.iso", path: $isoPath, extensions: ["iso", "img", "dmg"])
            Link("Download from Microsoft", destination: Self.windowsISODownload)
                .font(.callout)
                .accessibilityIdentifier("bridgevm.create.windows.iso.download")

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Windows setup drivers").font(.headline)
                    Spacer()
                    Button("Download Drivers", action: fetchDrivers)
                        .disabled(drivers.fetchInFlight)
                        .accessibilityIdentifier("bridgevm.create.windows.guest-payload.fetch")
                }
                driverStatus.font(.callout)
                // SwiftUI leaves the collapsed rows out of the accessibility tree; automation opens
                // the group through the labelled button, as with the runtime diagnostics.
                DisclosureGroup(isExpanded: $drivers.showsOwnDrivers) {
                    VStack(alignment: .leading, spacing: 8) {
                        LibraryFileField(title: "Driver folder", detail: "Signed Arm64 storage, serial and network drivers.",
                            accessibilityIdentifier: "bridgevm.create.windows.guest-payload", path: $drivers.payload, chooseDirectory: true)
                        LibraryFileField(title: "SHA-256 manifest", detail: "The .tsv file that lists every driver file and its hash.",
                            accessibilityIdentifier: "bridgevm.create.windows.guest-manifest", path: $drivers.manifest, extensions: ["tsv"])
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                } label: {
                    Button("Use drivers you already have") { drivers.showsOwnDrivers.toggle() }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bridgevm.create.windows.own-drivers")
                }
                .font(.callout)
            }
            Text("Windows uses the standard display with 3D acceleration off.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var driverStatus: some View {
        switch drivers.status {
        case .idle:
            Text(drivers.showsOwnDrivers ? "Choose an Arm64 driver folder and its SHA-256 manifest (.tsv)."
                                         : "Downloads and verifies Microsoft-signed virtio-win drivers (about 95 MB).")
                .foregroundStyle(.secondary)
        case .preparing:
            if let percent = drivers.downloadPercent {
                ProgressView(value: Double(percent), total: 100) {
                    Text("Downloading drivers…")
                } currentValueLabel: {
                    Text("\(percent)%").monospacedDigit()
                }
                .progressViewStyle(.linear)
            } else {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Preparing the drivers…")
                }
            }
        case .prepared:
            Label("Drivers and SHA-256 manifest are ready.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.primary, .green)
        case .manual:
            Text(drivers.ready ? "Using your driver folder and SHA-256 manifest."
                               : "Use an Arm64 driver folder and its SHA-256 manifest (.tsv).")
        case .failed(let message):
            Text(message).foregroundStyle(.red)
            Text(drivers.ready ? "You can continue with the drivers and manifest already selected."
                               : "You can also choose a driver folder and its SHA-256 manifest.")
        }
    }
}
