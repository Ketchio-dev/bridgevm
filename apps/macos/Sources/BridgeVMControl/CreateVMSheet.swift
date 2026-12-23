import SwiftUI
#if canImport(AppKit)
import AppKit
import UniformTypeIdentifiers
#endif

struct CreateVMSheet: View {
    @ObservedObject var library: LibraryModel
    @Environment(\.dismiss) var dismiss
    @State var mode: Mode = .windowsHVFInstall
    @State var name = "Windows 11"
    @State var isoPath: String = ""
    @State var drivers = CreateVMDriverSelection()
    @State var hvfTargetPath: String = ""
    @State var hvfVarsPath: String = ""
    @State var diskGiB = 64
    @State var hvfNetwork = true
    @State var storageDir: URL? = nil
    @State var resIndex = 1
    @State private var showAdvanced = false
    /// Cancelled when the sheet closes, which stops the download.
    @State private var driverFetch: Task<Void, Never>?
    @State var ramMiB = CreateVMMemoryOptions.current.recommendedMiB
    @State var cpuCount = VMResourceLimits.defaultCPU
    var working: Bool { library.preparingNewVM }
    @State var error = ""
    @State var creationFailureCode = ""
    @State var creationState = CreateVMCreationState()
    /// The disk container being converted, and its percent.
    @State var conversion: (format: HvfImportedDiskFormat, percent: Int)?
    /// Set while a disk import runs: the footer's Cancel stops it.
    @State var importCancel: HvfHelperProcess.CancelHandle?
    let resolutions = [(1280, 800), (1440, 900), (1920, 1080), (2560, 1440)]
    enum Mode: Equatable { case windowsHVF, windowsHVFInstall }
    private var maxCPU: Int { max(1, library.hostCPU - 1) }
    /// Modes that allocate a brand-new blank disk the user can size.
    private var createsFreshDisk: Bool { mode == .windowsHVFInstall }

    private let diskOptions = [64, 96, 128, 256, 512]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Create a Windows VM").font(.title2.bold()).accessibilityAddTraits(.isHeader).padding(20)
            Divider()
            ScrollView { fields.padding(20).disabled(working || !creationState.permitsCreation) }
            Divider()
            CreateVMResourceSummary(cpuCount: cpuCount, ramMiB: ramMiB,
                                    diskGiB: createsFreshDisk ? diskGiB : nil)
                .padding(.horizontal, 20).padding(.top, 12)
            VMPreparationQuitStatus(library: library).padding(.horizontal, 20)
            creationFooter
        }
        .frame(width: 480, height: 640)
        .interactiveDismissDisabled(working)
        .onChange(of: mode) { clearMediaError() }
        .onChange(of: hvfVarsPath) { clearMediaError() }
        .onChange(of: hvfTargetPath) { clearMediaError() }
        .onChange(of: isoPath) { clearMediaError() }
        .onDisappear { driverFetch?.cancel() }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                CreateVMMethodChoiceTile(title: "Install from ISO", selected: mode == .windowsHVFInstall) {
                    mode = .windowsHVFInstall
                }
                .accessibilityIdentifier("bridgevm.create.windows.install")
                CreateVMMethodChoiceTile(title: "Import an installed disk", selected: mode == .windowsHVF) {
                    mode = .windowsHVF
                }
            }

            HStack {
                Text("Name (required)").fixedSize()
                TextField("e.g. Windows 11", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Virtual machine name (required)")
                    .accessibilityIdentifier("bridgevm.create.name")
            }
            if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, VMLibrary.normalizedVMName(name) == nil {
                Text(VMLibrary.vmNameRule)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if mode == .windowsHVF {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Windows 11 Arm disk").font(.headline)
                    CreateVMFileRow(title: "Choose Disk…", path: hvfTargetPath, id: "disk", action: pickHVFTarget)
                    Text("Choose a RAW, QCOW2, VHDX or fixed-size VHD disk, or an .hds file inside a Parallels .hdd. BridgeVM makes a RAW copy and keeps the original intact.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("Boot settings (optional)").font(.headline)
                    CreateVMFileRow(title: "Choose UEFI Variables…", path: hvfVarsPath, id: "vars", action: pickHVFVars) {
                        hvfVarsPath = ""
                    }
                    Text("For BitLocker or custom boot entries, choose the matching UEFI variables file. Otherwise, leave it empty to use default boot settings.")
                        .font(.callout).foregroundStyle(.secondary)
                    Text(HvfWindowsImportNotice.bitLockerHelp).font(.callout).foregroundStyle(.secondary)
                }
                Text("The imported VM uses the standard display with 3D acceleration off.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                CreateWindowsInstallFields(isoPath: isoPath, drivers: $drivers, pickISO: pickISO,
                    pickGuestPayload: pickGuestPayload, pickGuestPayloadManifest: pickGuestPayloadManifest,
                    fetchDrivers: fetchGuestDrivers)
            }

            DisclosureGroup("Advanced settings", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Location").frame(width: 64, alignment: .leading)
                        Button("Choose Folder…") { pickStorage() }
                        Text(storageDir?.path ?? "VM library (default)")
                            .font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                        if storageDir != nil {
                            Button { storageDir = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Reset storage location to the VM library")
                        }
                    }

                    CreateVMResolutionRow(usesGuestScreen: true,
                                          selection: $resIndex, resolutions: resolutions)

                    HStack {
                        Text("Memory").frame(width: 64, alignment: .leading)
                        Picker("Memory", selection: $ramMiB) {
                            ForEach(CreateVMMemoryOptions.current.choicesMiB, id: \.self) { Text("\($0 / 1024) GB").tag($0) }
                        }.labelsHidden().frame(width: 150)
                        Spacer()
                    }
                    HStack {
                        Text("CPU").frame(width: 64, alignment: .leading)
                        Stepper(VMResourceLimits.cpuText(cpuCount), value: $cpuCount, in: 1...maxCPU)
                            .frame(width: 150)
                        Spacer()
                    }
                    if createsFreshDisk {
                        HStack {
                            Text("Disk").frame(width: 64, alignment: .leading)
                            Picker("Disk", selection: $diskGiB) {
                                ForEach(diskOptions, id: \.self) { Text("\($0) GiB").tag($0) }
                            }.labelsHidden().frame(width: 150)
                            Spacer()
                        }
                    }
                    Toggle("Shared network (NAT)", isOn: $hvfNetwork).font(.callout)
                    Text("This Mac has \(String(format: "%.0f", library.hostMemGiB)) GB of memory and \(VMResourceLimits.cpuText(library.hostCPU)).")
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(.top, 8)
            }
            .font(.callout)
        }
    }

    private func pickISO() {
        FileSelection.choose(directories: false, extensions: ["iso", "img", "dmg"]) { isoPath = $0.path }
    }

    private func pickStorage() {
        FileSelection.choose(directories: true) { storageDir = $0 }
    }

    private func pickGuestPayload() {
        FileSelection.choose(directories: true) { drivers.choosePayload($0.path) }
    }

    private func pickGuestPayloadManifest() {
        FileSelection.choose(directories: false, extensions: ["tsv"]) { drivers.chooseManifest($0.path) }
    }

    /// Only on the user's click: the sheet opens with every source selection empty.
    private func fetchGuestDrivers() {
        guard drivers.beginFetch() else { return }
        driverFetch = Task.detached {
            let result = Result { try HvfWindowsDriverPayloadFetch.prepare { percent in
                Task { @MainActor in drivers.showDownload(percent) }
            } }
            await MainActor.run { drivers.finishFetch(result) }
        }
    }

    private func pickHVFTarget() {
        FileSelection.choose(directories: false, extensions: ["raw", "img", "qcow2", "vhd", "vhdx", "hds"]) { hvfTargetPath = $0.path }
    }

    private func pickHVFVars() {
        FileSelection.choose(directories: false, extensions: ["fd", "vars"]) { hvfVarsPath = $0.path }
    }

    private var mediaReady: Bool {
        switch mode {
        case .windowsHVF:
            return !hvfTargetPath.isEmpty
        case .windowsHVFInstall:
            return !isoPath.isEmpty && drivers.ready
        }
    }

    /// What Create still needs, in the order the sheet asks for it. Create was greyed out with no reason
    /// until drivers were chosen.
    var footerHint: String? {
        guard !working, creationState.permitsCreation, error.isEmpty else { return nil }
        switch mode {
        case .windowsHVF where hvfTargetPath.isEmpty:
            return "Choose the Windows disk to continue."
        case .windowsHVFInstall where isoPath.isEmpty:
            return "Choose a Windows 11 Arm ISO to continue."
        case .windowsHVFInstall where !drivers.ready:
            return drivers.missingInputHint
        default:
            return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? CreateVMCreationFooter.nameHint : nil
        }
    }

    var canCreate: Bool {
        !working && creationState.permitsCreation && mediaReady && VMLibrary.normalizedVMName(name) != nil
    }

    private func clearMediaError() {
        guard creationState.permitsCreation, creationFailureCode == "hvf-import-invalid" else { return }
        error = ""
        creationFailureCode = ""
    }
}

extension CreateVMSheet {
    var creationFooter: some View {
        CreateVMCreationFooter(working: working, error: error, failureCode: creationFailureCode,
            canCreate: canCreate, hint: footerHint,
            cancel: { dismiss() }, create: create,
            recoveryAvailable: !creationState.permitsCreation, recover: recoverCreatedVM,
            workingLabel: conversion.map { $0.format.conversionLabel(percent: $0.percent) } ?? "",
            stop: importCancel.map { handle in { handle.cancel() } })
    }
}

extension CreateVMSheet {
    func recoverCreatedVM() {
        guard !working, !creationState.permitsCreation else { return }
        let loaded = creationState.recover(adopt: library.add)
        if loaded { dismiss() }
        else { error = creationState.recoveryFailureMessage }
    }
}

extension CreateVMSheet {
    func completeCreation(_ outcome: HVFCreationOutcome?) {
        conversion = nil
        var result = creationState.complete(outcome, adopt: library.add)
        // Cancel is the user's own choice: back to the fields with no error, and a waiting quit goes ahead.
        let cancelled = importCancel?.isCancelled == true && !result.dismiss && creationState.permitsCreation
        if cancelled { result = (false, "", "") }
        importCancel = nil
        creationFailureCode = result.code
        error = result.message
        if result.dismiss { dismiss() }
        library.preparingNewVM = false
        library.finishVMPreparation(succeeded: result.dismiss || cancelled)
    }
}
