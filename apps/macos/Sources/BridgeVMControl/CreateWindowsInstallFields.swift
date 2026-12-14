import SwiftUI

struct CreateWindowsInstallFields: View {
    /// Microsoft's Windows 11 Arm64 download page, as in the README and the install guide.
    static let windowsISODownload = URL(string: "https://www.microsoft.com/en-us/software-download/windows11arm64")!

    let isoPath: String
    @Binding var drivers: CreateVMDriverSelection
    let pickISO: () -> Void
    let pickGuestPayload: () -> Void
    let pickGuestPayloadManifest: () -> Void
    let fetchDrivers: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Windows 11 Arm ISO").font(.headline)
                    Spacer()
                    Link("Download from Microsoft", destination: Self.windowsISODownload)
                        .accessibilityIdentifier("bridgevm.create.windows.iso.download")
                }
                CreateVMFileRow(title: "Choose ISO…", path: isoPath, id: "iso", action: pickISO)
            }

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
                        CreateVMFileRow(title: "Driver Folder…", path: drivers.payloadPath,
                                        id: "guest-payload", action: pickGuestPayload)
                        CreateVMFileRow(title: "SHA-256 Manifest…", path: drivers.manifestPath,
                                        id: "guest-manifest", action: pickGuestPayloadManifest)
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

struct CreateVMFileRow: View {
    let title: String
    let path: String
    let id: String
    let action: () -> Void
    var clear: (() -> Void)? = nil

    var body: some View {
        let identifier = "bridgevm.create.windows.\(id)"
        HStack(spacing: 8) {
            Button(title, action: action).fixedSize().accessibilityIdentifier(identifier)
            Text(path.isEmpty ? "None selected" : (path as NSString).lastPathComponent)
                .font(.callout).foregroundStyle(path.isEmpty ? .secondary : .primary)
                .lineLimit(1).truncationMode(.middle)
                .help(path)
                .accessibilityIdentifier("\(identifier).selection")
                .accessibilityValue(path)
            if let clear, !path.isEmpty {
                Button(action: clear) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(identifier).clear")
                    .help("Use default boot settings")
                    .accessibilityLabel("Remove UEFI variables file and use default boot settings")
            }
        }
    }
}
