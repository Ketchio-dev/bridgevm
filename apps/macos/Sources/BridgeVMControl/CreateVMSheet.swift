import SwiftUI

/// New VM: install Windows, import a disk, or Linux. An installation is prepared here; an import closes the
/// sheet and goes on in the library (FirstRunView), since copying or converting a disk can take minutes.
struct CreateVMSheet: View {
    @ObservedObject var library: LibraryModel
    @Binding var draft: NewVMDraft
    @Environment(\.dismiss) private var dismiss
    @State private var showAdvanced = false
    /// Cancelled when the sheet closes, which stops the download.
    @State private var driverFetch: Task<Void, Never>?
    @State var error = ""
    @State var creationFailureCode = ""
    @State var creationState = CreateVMCreationState()
    private var working: Bool { library.preparingNewVM }
    private var maxCPU: Int { max(1, library.hostCPU - 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("New Virtual Machine").font(.title2.bold()).accessibilityAddTraits(.isHeader).padding(20)
            Divider()
            ScrollView { fields.padding(20).disabled(working || !creationState.permitsCreation) }
            Divider()
            resourceSummary.padding(.horizontal, 20).padding(.top, 12)
            VMPreparationQuitStatus(library: library).padding(.horizontal, 20)
            CreateVMCreationFooter(working: working, error: error, failureCode: creationFailureCode,
                canCreate: canCreate, hint: footerHint, cancel: { dismiss() }, create: create,
                recoveryAvailable: !creationState.permitsCreation, recover: recoverCreatedVM)
        }
        .frame(width: 540, height: 640)
        .interactiveDismissDisabled(working)
        .onChange(of: [draft.kind.identifier, draft.name, draft.isoPath, draft.diskPath, draft.varsPath, draft.vtpmPath,
                       draft.vtpmPackagePath, draft.vtpmCodePath]) { clearInputError() }
        .onDisappear {
            driverFetch?.cancel()
            if draft.drivers.fetchInFlight { draft.drivers = CreateVMDriverSelection() }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) { ForEach(NewVMDraft.Kind.allCases, id: \.self, content: tile) }
            HStack {
                Text("Name (required)").fixedSize()
                TextField("e.g. Windows 11", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Virtual machine name (required)")
                    .accessibilityIdentifier("bridgevm.create.name")
            }
            if !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, VMLibrary.normalizedVMName(draft.name) == nil {
                Text(VMLibrary.vmNameRule).font(.caption).foregroundColor(.red)
            }
            if draft.kind == .installWindows {
                CreateWindowsInstallFields(isoPath: draft.isoPath, drivers: $draft.drivers,
                    pickISO: { FileSelection.choose(directories: false, extensions: ["iso", "img", "dmg"]) { draft.isoPath = $0.path } },
                    pickGuestPayload: { FileSelection.choose(directories: true) { draft.drivers.choosePayload($0.path) } },
                    pickGuestPayloadManifest: {
                        FileSelection.choose(directories: false, extensions: ["tsv"]) { draft.drivers.chooseManifest($0.path) }
                    },
                    fetchDrivers: fetchGuestDrivers)
            } else {
                NewVMImportFields(draft: $draft)
            }
            DisclosureGroup("Advanced settings", isExpanded: $showAdvanced) { advanced.padding(.top, 8) }
                .font(.callout)
        }
    }

    private func tile(_ kind: NewVMDraft.Kind) -> some View {
        let selected = draft.kind == kind
        return Button { draft.kind = kind } label: {
            VStack(spacing: 6) {
                Image(systemName: kind.symbol).font(.title3).foregroundStyle(selected ? Color.accentColor : .secondary)
                Text(kind.title).font(.callout.weight(selected ? .semibold : .regular))
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(selected ? Color.accentColor.opacity(0.18) : Color.gray.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color.accentColor : .clear, lineWidth: 1.5))
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .help(kind.summary)
        .accessibilityLabel(kind.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("bridgevm.create.windows." + kind.identifier)
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 10) {
            row("Location") {
                Button("Choose Folder…") { FileSelection.choose(directories: true) { draft.storageDir = $0 } }
                Text(draft.storageDir?.path ?? "VM library (default)")
                    .font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                if draft.storageDir != nil {
                    Button { draft.storageDir = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset storage location to the VM library")
                }
            }
            row("Memory") {
                Picker("Memory", selection: $draft.memMiB) {
                    ForEach(CreateVMMemoryOptions.current.choicesMiB, id: \.self) { Text("\($0 / 1024) GB").tag($0) }
                }.labelsHidden().frame(width: 150)
            }
            row("CPU") {
                Stepper(VMResourceLimits.cpuText(draft.cpuCount), value: $draft.cpuCount, in: 1...maxCPU).frame(width: 150)
            }
            if draft.createsDisk {
                row("Disk") {
                    Picker("Disk", selection: $draft.diskGiB) {
                        // Windows 11 needs 64 GB.
                        ForEach((draft.kind == .linux ? [16, 32] : []) + [64, 96, 128, 256, 512, 1024, 2048], id: \.self) {
                            Text("\($0) GiB").tag($0)
                        }
                    }.labelsHidden().frame(width: 150)
                }
            }
            Toggle("Shared network (NAT)", isOn: $draft.network).font(.callout)
            Text("This Mac has \(String(format: "%.0f", library.hostMemGiB)) GB of memory and \(VMResourceLimits.cpuText(library.hostCPU)).")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title).frame(width: 64, alignment: .leading)
            content()
            Spacer()
        }
    }

    private var resourceSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("VM resources").font(.caption.weight(.medium))
            Text("\(VMResourceLimits.cpuText(draft.cpuCount)) · \(VMResourceLimits.memoryText(mib: draft.memMiB)) memory"
                 + (draft.createsDisk ? " · \(draft.diskGiB) GiB disk" : ""))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("bridgevm.create.resource-summary")
    }

    /// Only on the user's click: the sheet opens with every source selection empty.
    private func fetchGuestDrivers() {
        guard draft.drivers.beginFetch() else { return }
        driverFetch = Task.detached {
            let result = Result { try HvfWindowsDriverPayloadFetch.prepare { percent in
                Task { @MainActor in draft.drivers.showDownload(percent) }
            } }
            let closed = Task.isCancelled
            await MainActor.run { if !closed { draft.drivers.finishFetch(result) } }
        }
    }
}

extension CreateVMSheet {
    private var importWaits: Bool { draft.kind != .installWindows && library.firstRunImportBusy }

    /// Create was greyed out with no reason until drivers were chosen.
    var footerHint: String? {
        guard !working, creationState.permitsCreation, error.isEmpty else { return nil }
        return importWaits ? "Wait for the current import to finish." : draft.hint
    }

    var canCreate: Bool { !working && creationState.permitsCreation && !importWaits && draft.ready }

    func create() {
        guard canCreate, let name = VMLibrary.normalizedVMName(draft.name) else { return }
        creationFailureCode = ""
        error = ""
        if let inputs = draft.importInputs { startImport(inputs) } else { prepareInstallation(name) }
    }

    /// Problems with the files show here; the worker checks again before it copies.
    private func startImport(_ inputs: FirstRunImport.Inputs) {
        let slug = VMLibrary.registrationSlug(for: inputs.displayName)
        if let problem = library.vms.contains(where: { $0.slug == slug })
            ? FirstRunImportDestination.NameInUse.sentence : FirstRunImport.validate(inputs)?.description {
            creationFailureCode = "hvf-import-invalid"
            error = problem
            return
        }
        library.returnToFirstRunInputs() // an earlier import whose result is still on screen
        library.proMode = false
        library.selectedID = LibraryModel.firstRunImportSelectionID
        Task { await library.importExistingHvfVM(inputs) }
        dismiss()
    }

    private func prepareInstallation(_ name: String) {
        library.preparingNewVM = true
        let draft = draft
        let e2eUnattendedPath = library.e2eUnattendedPath
        let libraryRoot = library.rootURL
        Task.detached {
            let outcome: HVFCreationOutcome?
            if let problem = HvfWindowsInstallISOCheck.problem(isoPath: draft.isoPath) {
                outcome = .refused(problem)
            } else {
                outcome = VMLibrary.createWindowsHVFInstall(
                    name: name, isoPath: draft.isoPath, diskGiB: draft.diskGiB,
                    injectViogpu3d: false, driverPackageDir: nil,
                    guestPayloadDirectory: draft.drivers.payloadPath,
                    guestPayloadManifest: draft.drivers.manifestPath,
                    e2eUnattendedPath: e2eUnattendedPath,
                    storageDir: draft.storageDir, width: 1440, height: 900,
                    memMiB: draft.memMiB, cpuCount: draft.cpuCount, networkEnabled: draft.network,
                    libraryRoot: libraryRoot)
            }
            await MainActor.run { completeCreation(outcome) }
        }
    }

    private func completeCreation(_ outcome: HVFCreationOutcome?) {
        let result = creationState.complete(outcome, adopt: library.add)
        creationFailureCode = result.code
        error = result.message
        if result.dismiss { dismiss() }
        library.preparingNewVM = false
        library.finishVMPreparation(succeeded: result.dismiss)
    }

    private func recoverCreatedVM() {
        guard !working, !creationState.permitsCreation else { return }
        if creationState.recover(adopt: library.add) { dismiss() }
        else { error = creationState.recoveryFailureMessage }
    }

    private func clearInputError() {
        guard creationState.permitsCreation, creationFailureCode == "hvf-import-invalid" else { return }
        error = ""
        creationFailureCode = ""
    }
}
