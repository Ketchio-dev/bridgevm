import SwiftUI

struct FirstRunImportFields: View {
    @Binding var displayName: String
    @Binding var diskPath: String
    @Binding var varsPath: String
    @Binding var vtpmPath: String; @Binding var vtpmPackagePath: String; @Binding var vtpmCodePath: String
    /// FirstRunFormDraft.showsOriginalVMFiles
    @Binding var showsOriginalVMFiles: Bool
    @Binding var linux: Bool
    @Binding var memGiB: Int
    @Binding var cpuCount: Int

    static let linuxDiskHelp = "Choose a RAW or QCOW2 disk with ARM64 (aarch64) Linux that starts with UEFI. You need a user name and password for it: BridgeVM doesn’t set up accounts. Clipboard, shared folders, 3D and suspend don’t work in Linux yet."

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker("Operating system", selection: $linux) {
                Text("Windows").tag(false)
                Text("Linux (experimental)").tag(true)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("bridgevm.first-run.system")
            FirstRunImportNameField(displayName: $displayName)
            LibraryCard {
                VStack(alignment: .leading, spacing: 20) {
                    LibraryFileField(title: linux ? "Linux disk" : "Windows disk", detail: linux ? Self.linuxDiskHelp : "Choose a RAW, QCOW2, VHDX or fixed-size VHD disk with Windows 11 Arm installed. For a Parallels VM, drop its .pvm or .hdd here.", accessibilityIdentifier: "bridgevm.first-run.disk", path: $diskPath, acceptsParallelsDisk: true)
                    if !linux {
                        // SwiftUI leaves collapsed rows out of the accessibility tree; automation opens the
                        // group through its labelled button first (A9ImportFormEntry), as in the Create sheet.
                        DisclosureGroup(isExpanded: $showsOriginalVMFiles) {
                            VStack(alignment: .leading, spacing: 20) {
                                LibraryFileField(title: "UEFI variables file (optional)",
                                    detail: HvfWindowsImportNotice.varsHelp, accessibilityIdentifier: "bridgevm.first-run.vars", path: $varsPath)
                                FirstRunVTPMImportFields(statePath: $vtpmPath, packagePath: $vtpmPackagePath,
                                    codePath: $vtpmCodePath)
                            }
                            .padding(.top, 12)
                        } label: {
                            Button("Keep BitLocker and boot settings from the original VM") { showsOriginalVMFiles.toggle() }
                                .buttonStyle(.plain)
                                .font(.callout.weight(.semibold))
                                .accessibilityIdentifier("bridgevm.first-run.original-vm-files")
                        }
                    }
                }
            } label: {
                Label("Files to import", systemImage: "square.and.arrow.down")
            }
            LibraryCard {
                HStack(spacing: 24) {
                    // The Create sheet's choices, which Settings accepts too.
                    Stepper(value: $memGiB, in: 2...max(2, (CreateVMMemoryOptions.current.choicesMiB.last ?? 4096) / 1024)) {
                        LibraryMetadataLabel(title: "Memory", value: "\(memGiB) GB", symbol: "memorychip")
                    }
                    Divider().frame(height: 36)
                    Stepper(value: $cpuCount, in: 1...max(1, ProcessInfo.processInfo.activeProcessorCount - 1)) {
                        LibraryMetadataLabel(title: "CPUs", value: "\(cpuCount)", symbol: "cpu")
                    }
                }
            } label: {
                Label("VM resources", systemImage: "slider.horizontal.3")
            }
        }
    }
}

struct FirstRunVTPMImportFields: View {
    @Binding var statePath: String
    @Binding var packagePath: String
    @Binding var codePath: String

    var body: some View {
        LibraryFileField(title: "TPM data folder (optional)",
            detail: "To keep the original BridgeVM TPM, choose its data folder, then its recovery package and code file; otherwise, have your BitLocker recovery key ready.",
            accessibilityIdentifier: "bridgevm.first-run.vtpm", path: $statePath, chooseDirectory: true)
        if FirstRunImportVTPMValidation.trimmed(statePath) != nil {
            LibraryFileField(title: "TPM recovery package (required)", detail: "Choose the recovery package you exported from BridgeVM.",
                accessibilityIdentifier: "bridgevm.first-run.vtpm-package", path: $packagePath)
            LibraryFileField(title: "TPM recovery code file (required)", detail: "Choose the private code file created with the package.",
                accessibilityIdentifier: "bridgevm.first-run.vtpm-code", path: $codePath)
        }
    }
}
