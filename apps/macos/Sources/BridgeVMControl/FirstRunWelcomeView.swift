import Foundation
import SwiftUI

struct FirstRunWelcomeView: View {
    let choose: (NewVMDraft.Kind, URL?) -> Void

    @ScaledMetric(relativeTo: .body) private var minimumCardWidth = 210.0

    var body: some View {
        GeometryReader { area in
            ScrollView {
                choices
                    .frame(maxWidth: 820, alignment: .leading)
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
                    Text("Set up a virtual machine")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Engineering Preview · No 3D acceleration")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumCardWidth), spacing: 16)],
                      alignment: .leading, spacing: 16) {
                ForEach(NewVMDraft.Kind.allCases, id: \.self) { choice in
                    FirstRunChoiceCard(choice: choice, choose: choose)
                        .accessibilityIdentifier("bridgevm.first-run." + (choice == .installWindows ? "create" : choice.identifier))
                }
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
    let choice: NewVMDraft.Kind
    let choose: (NewVMDraft.Kind, URL?) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var targeted = false
    @State private var rejected = false
    private var prominent: Bool { choice == .installWindows }

    var body: some View {
        let accent = LibraryAppearance.accent
        let shape = RoundedRectangle(cornerRadius: LibraryAppearance.cornerRadius)
        Button { choose(choice, nil) } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: choice.symbol)
                        .font(.title2.weight(.medium))
                        .foregroundStyle(accent)
                    Text(choice.title).font(.title3.weight(.semibold))
                    Spacer(minLength: 0)
                    Image(systemName: targeted ? "arrow.down.circle.fill" : "chevron.forward")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(hovered || focused || targeted ? accent : Color.secondary)
                }
                if rejected {
                    Label(choice.rejection, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                } else {
                    Text(choice.summary + " Click, or drop the file here.").foregroundStyle(.primary.opacity(contrast == .increased ? 1 : 0.78))
                }
                Text(choice.formats)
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
            let drop = choice.welcomeDrop(urls)
            rejected = drop == nil
            if let drop { choose(drop.kind, drop.file) }
            return drop != nil
        } isTargeted: { targeted = $0 }
        .accessibilityLabel(choice.title)
        .accessibilityHint(rejected ? choice.rejection : "\(choice.summary) \(choice.formats).")
    }

    private var borderColor: Color {
        let color = prominent ? LibraryAppearance.accent : Color.primary
        let opacity = contrast == .increased ? 0.6 : (prominent ? 0.34 : 0.12)
        return color.opacity(opacity)
    }
}
