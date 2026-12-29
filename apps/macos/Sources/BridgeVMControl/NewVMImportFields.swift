import SwiftUI

/// The files of New VM's Import a Disk and Linux choices.
struct NewVMImportFields: View {
    @Binding var draft: NewVMDraft

    /// Dropping a file here need not move focus out of the disk field first.
    private func originalFile(_ key: WritableKeyPath<NewVMDraft, String>) -> Binding<String> {
        // AppKit can write the displayed value back when focus enters the field.
        // Don’t show the previous disk’s paths, even before the disk field resigns.
        Binding(get: { draft.replacingWindowsDisk ? "" : draft[keyPath: key] }, set: { path in
            if let typed = draft.editingWindowsDisk { draft.chooseWindowsDisk(typed) }
            if !draft[keyPath: key].utf8.elementsEqual(path.utf8) { draft[keyPath: key] = path }
        })
    }

    var body: some View {
        if let snapshot = draft.selectedSnapshot {
            VStack(alignment: .leading, spacing: 4) {
                Text("From snapshot “\(snapshot.label)”").fontWeight(.medium)
                Text("BridgeVM checks and copies the system disk and boot settings. The copy leaves out saved memory, data disks and TPM state.")
                if snapshot.live { Text(HvfLiveSnapshot.diskCopyNotice) }
                if !draft.network { Text("The copy starts offline. You can enable networking in Advanced settings.") }
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("bridgevm.create.snapshot")
        }
        if draft.kind == .linux {
            LibraryFileField(title: "Linux installer ISO or disk",
                detail: "Choose an ARM64 (aarch64) Linux installer ISO or a UEFI boot disk (RAW, QCOW2, VDI, VHD or single-file growable VMDK). For an installed disk, you need an account on it. Choose a BridgeVM export folder to verify and import its disk and boot settings together.",
                accessibilityIdentifier: "bridgevm.first-run.disk", path: $draft.selectedLinuxMedia, acceptsBackup: true,
                typing: $draft.linuxMedia, finishTyping: { draft.finishTypingLinuxMedia() })
            if draft.importsLinuxDisk, HvfBackupFolder(draft.diskPath) == nil || !draft.linuxVarsPath.isEmpty {
                LibraryFileField(title: "UEFI variables file (optional)",
                    detail: "Some disks need a saved boot entry. Choose the matching 64 MiB file (vars.fd in a BridgeVM export) to keep the disk’s boot settings.",
                    accessibilityIdentifier: "bridgevm.first-run.linux-vars", path: $draft.linuxVarsPath)
            }
            if draft.isInstallerISO, draft.linuxISO?.problem == nil {
                Text("Choose Start in the library to run the installer. Keep the ISO where it is until Linux is installed.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        } else {
            LibraryFileField(title: "Windows disk",
                detail: "Choose a Windows 11 Arm disk (RAW, QCOW2, VDI, VHD, VHDX or single-file growable VMDK) or drop a Parallels .pvm or .hdd. BridgeVM makes a RAW copy. Choose a BridgeVM export folder to verify and import its disk and boot settings together.",
                accessibilityIdentifier: "bridgevm.first-run.disk", path: $draft.selectedWindowsDisk, acceptsParallelsDisk: true, acceptsBackup: true,
                typing: $draft.typedWindowsDisk, finishTyping: {
                    if let typed = draft.editingWindowsDisk { draft.chooseWindowsDisk(typed) }
                })
            if draft.originalFilesCleared {
                Text("The disk path changed. Choose the matching boot or TPM files again if you need them.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text(HvfWindowsImportNotice.bitLockerHelp)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            // SwiftUI leaves collapsed rows out of the accessibility tree; automation opens the
            // group through its labelled button first (A9ImportFormEntry).
            DisclosureGroup(isExpanded: $draft.showsOriginalVMFiles) {
                VStack(alignment: .leading, spacing: 16) {
                    if HvfBackupFolder(draft.typedWindowsDisk) == nil || !draft.varsPath.isEmpty {
                        LibraryFileField(title: "UEFI variables file (optional)",
                            detail: HvfWindowsImportNotice.varsHelp, accessibilityIdentifier: "bridgevm.first-run.vars", path: originalFile(\.varsPath))
                    }
                    LibraryFileField(title: "TPM data folder (optional)",
                        detail: "To keep the original BridgeVM TPM, choose its data folder, then its recovery package and code file; otherwise, have your BitLocker recovery key ready.",
                        accessibilityIdentifier: "bridgevm.first-run.vtpm", path: originalFile(\.vtpmPath), chooseDirectory: true)
                    if !draft.replacingWindowsDisk, FirstRunImportVTPMValidation.trimmed(draft.vtpmPath) != nil {
                        LibraryFileField(title: "TPM recovery package (required)", detail: "Choose the recovery package you exported from BridgeVM.",
                            accessibilityIdentifier: "bridgevm.first-run.vtpm-package", path: originalFile(\.vtpmPackagePath))
                        LibraryFileField(title: "TPM recovery code file (required)", detail: "Choose the private code file created with the package.",
                            accessibilityIdentifier: "bridgevm.first-run.vtpm-code", path: originalFile(\.vtpmCodePath))
                    }
                }
                .padding(.top, 10)
            } label: {
                Button("Keep BitLocker and boot settings from the original VM") { draft.showsOriginalVMFiles.toggle() }
                    .buttonStyle(.plain)
                    .font(.callout.weight(.semibold))
                    .accessibilityIdentifier("bridgevm.first-run.original-vm-files")
            }
        }
    }
}
