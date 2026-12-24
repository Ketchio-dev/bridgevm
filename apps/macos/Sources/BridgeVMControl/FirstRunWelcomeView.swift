import Foundation
import SwiftUI

struct FirstRunWelcomeView: View {
    let createAction: () -> Void
    let importAction: () -> Void
    let dropAction: (FirstRunMediaChoice, URL) -> Bool

    @ScaledMetric(relativeTo: .body) private var minimumCardWidth = 266.0

    var body: some View {
        GeometryReader { area in
            ScrollView {
                choices
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(28)
                    .frame(maxWidth: .infinity, minHeight: area.size.height)
            }
        }
    }

    var choices: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 16) {
                LibraryVMEmblem(engine: .hvfEngine, compact: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Set up Windows 11 Arm")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Engineering Preview · No 3D acceleration")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumCardWidth), spacing: 16)],
                      alignment: .leading, spacing: 16) {
                FirstRunChoiceCard(title: "Install Windows", symbol: "opticaldisc",
                    description: "Click to set up a new virtual machine or drop an installer here.",
                    choice: .installer, action: createAction, dropAction: dropAction)
                    .accessibilityIdentifier("bridgevm.first-run.create")
                FirstRunChoiceCard(title: "Import an existing disk", symbol: "externaldrive",
                    description: "Choose or drop a disk with Windows or ARM64 Linux. To install Linux (experimental), click and choose its ISO.",
                    choice: .disk, action: importAction, dropAction: dropAction)
                    .accessibilityIdentifier("bridgevm.first-run.import")
            }

            Link(destination: CreateWindowsInstallFields.windowsISODownload) {
                Label("Get the Windows 11 Arm ISO from Microsoft", systemImage: "arrow.up.right.square")
            }
            .font(.callout)
            .accessibilityIdentifier("bridgevm.first-run.iso.download")
        }
    }
}

private struct FirstRunChoiceCard: View {
    let title: String
    let symbol: String
    let description: String
    let choice: FirstRunMediaChoice
    let action: () -> Void
    let dropAction: (FirstRunMediaChoice, URL) -> Bool

    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var targeted = false
    @State private var rejected = false
    private var prominent: Bool { choice == .installer }
    private var formats: String { prominent ? "Windows 11 Arm ISO" : "RAW, QCOW2, VHDX, fixed-size VHD or Parallels" }

    var body: some View {
        let accent = LibraryAppearance.accent
        let shape = RoundedRectangle(cornerRadius: LibraryAppearance.cornerRadius)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.title2.weight(.medium))
                        .foregroundStyle(accent)
                    Text(title).font(.title3.weight(.semibold))
                    Spacer(minLength: 0)
                    Image(systemName: targeted ? "arrow.down.circle.fill" : "chevron.forward")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(hovered || focused || targeted ? accent : Color.secondary)
                }
                if rejected {
                    Label(choice.rejection, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                } else {
                    Text(description).foregroundStyle(.primary.opacity(contrast == .increased ? 1 : 0.78))
                }
                Text(formats)
                    .font(.callout.weight(.medium))
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(accent.opacity(targeted ? 0.16 : (prominent || hovered ? 0.06 : 0)), in: shape)
            .background(LibraryAppearance.surface, in: shape)
            .overlay {
                shape.strokeBorder(focused || hovered || targeted ? accent : borderColor,
                                   lineWidth: focused || targeted ? 3 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover { hovered = $0 }
        .dropDestination(for: URL.self) { urls, _ in
            let accepted = choice.droppedFile(urls).map { dropAction(choice, $0) } ?? false
            rejected = !accepted
            return accepted
        } isTargeted: { targeted = $0 }
        .accessibilityLabel(title)
        .accessibilityHint(rejected ? choice.rejection : "\(description) \(formats).")
    }

    private var borderColor: Color {
        let color = prominent ? LibraryAppearance.accent : Color.primary
        let opacity = contrast == .increased ? 0.6 : (prominent ? 0.34 : 0.12)
        return color.opacity(opacity)
    }
}

enum FirstRunMediaChoice {
    case installer, disk

    @MainActor
    func droppedFile(_ urls: [URL]) -> URL? {
        guard let url = FileSelection.singleLocalURL(urls) else { return nil }
        if HvfParallelsDisk.isNamed(by: url.path) { return self == .disk ? url : nil }
        guard VMLibrary.isReadableRegularFile(url.path) else { return nil }
        // RAW disks need no filename extension; an installer image is known by its name or its ISO 9660 descriptor.
        let iso = url.pathExtension.lowercased() == "iso" || VMLibrary.isInstallerISO(url.path)
        let destination: Self = iso ? .installer : .disk
        return self == destination ? url : nil
    }

    var rejection: String {
        switch self {
        case .installer: return "Drop one Windows installer ISO here."
        case .disk: return "Drop one disk with Windows or Linux installed here. For a Windows ISO, use Install Windows."
        }
    }
}
