import SwiftUI

/// New VM: install Windows, import a disk, or Linux. An installation is prepared here; an import closes the
/// sheet and goes on in the library (FirstRunView), since copying or converting a disk can take minutes.
struct CreateVMSheet: View {
    @ObservedObject var library: LibraryModel
    @Binding var draft: NewVMDraft
    var availableSpace: @Sendable (URL) -> Int64? = { HvfImportSpace.available($0) }
    /// Shorter on a small screen, where the footer of a taller sheet could not be reached.
    var captureHeight: CGFloat = min(640, (NSScreen.main?.visibleFrame.height ?? 700) - 60)
    @Environment(\.dismiss) private var dismiss
    @State private var showAdvanced = false
    @State private var spaceNotice: (location: URL, message: String)?
    private var setupLocation: URL? { draft.kind == .installWindows ? draft.storageDir ?? library.rootURL : nil }
    @State private var choosingSnapshot = false
    @State private var preparation = "Preparing VM files…"
    @State private var creation: Task<Void, Never>?
    @State private var creationJob: VMCloneJob?
    @State var error = ""
    @State var creationFailureCode = ""
    @State var creationState = CreateVMCreationState()
    private var working: Bool { library.preparingNewVM }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("New Virtual Machine").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                let machines = library.vms.filter { $0.engineKind == .hvfEngine && $0.installPending != true }
                if !machines.isEmpty {
                    Button("From Snapshot…") { choosingSnapshot = true }
                        .disabled(working || !creationState.permitsCreation)
                        .accessibilityIdentifier("bridgevm.create.choose-snapshot")
                        .sheet(isPresented: $choosingSnapshot) {
                            NewVMSnapshotPicker(machines: machines, root: library.rootURL,
                                preferred: library.selectedID, draft: $draft)
                        }
                }
            }
            .padding(20)
            Divider()
            ScrollView { fields.padding(20).disabled(working || !creationState.permitsCreation) }
            Divider()
            resourceSummary.padding(.horizontal, 20).padding(.top, 12)
            if let spaceNotice, spaceNotice.location == setupLocation, !working, error.isEmpty, creationState.permitsCreation {
                Label(spaceNotice.message, systemImage: "exclamationmark.triangle")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.top, 6)
                    .accessibilityIdentifier("bridgevm.create.space-notice")
            }
            VMPreparationQuitStatus(library: library).padding(.horizontal, 20)
            if !working, creationState.permitsCreation, !importWaits {
                installerRecovery
            }
            CreateVMCreationFooter(working: working, progress: preparation,
                canCancel: !working || creationJob?.canCancel == true, cancelling: working && creationJob?.isCancelled == true,
                error: error, failureCode: creationFailureCode,
                canCreate: canCreate, hint: footerHint, cancel: { if working { cancelCreation() } else { dismiss() } }, create: create,
                recoveryAvailable: !creationState.permitsCreation, recover: recoverCreatedVM)
        }
        .frame(width: 540, height: captureHeight)
        .interactiveDismissDisabled(working)
        .onChange(of: library.usedNameSlugs, initial: true) { _, slugs in draft.usedSlugs = slugs }
        .onChange(of: draft.storageDir) { clearInputError() }
        .task(id: setupLocation) {
            spaceNotice = nil
            guard let location = setupLocation else { return }
            let read = availableSpace
            let notice = await Task.detached(priority: .utility) {
                HvfImportSpace.windowsSetupNotice(location, available: read)
            }.value
            if !Task.isCancelled, let notice { spaceNotice = (location, notice) }
        }
        .task(id: [draft.kind.identifier, draft.installerToRead]) {
            guard let path = draft.installerToRead else { return }
            let linux = draft.kind == .linux
            let result = await Task.detached { HvfWindowsInstallISOCheck.inspect(isoPath: path, linux: linux) }.value
            guard !Task.isCancelled, draft.installerToRead == path, linux == (draft.kind == .linux) else { return }
            if linux { draft.linuxISO = result } else { draft.iso = result }
        }
        .onChange(of: draft.isInstallerISO) { clearInputError() }
        .onChange(of: [draft.kind.identifier, draft.name, draft.isoPath, draft.installerToRead, draft.driverFolder, draft.driverManifest, draft.diskPath, draft.varsPath, draft.vtpmPath,
                       draft.vtpmPackagePath, draft.vtpmCodePath, draft.linuxVarsPath]) { clearInputError() }
    }

    /// Opening another sheet writes back the field's current value even
    /// without a keystroke. Let an untouched name follow the chosen source.
    var nameField: Binding<String> {
        Binding(get: { draft.name }, set: { value in
            if value != draft.name { draft.name = value }
        })
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) { ForEach(NewVMDraft.Kind.allCases, id: \.self, content: tile) }
            HStack {
                Text("Name (required)").fixedSize()
                TextField("e.g. Windows 11", text: nameField)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Virtual machine name (required)")
                    .accessibilityIdentifier("bridgevm.create.name")
            }
            if !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, VMLibrary.normalizedVMName(draft.name) == nil {
                Text(VMLibrary.vmNameRule).font(.caption).foregroundColor(.red)
            }
            if draft.kind == .installWindows {
                CreateWindowsInstallFields(draft: $draft)
            } else {
                NewVMImportFields(draft: $draft)
            }
            sharing
            DisclosureGroup("Advanced settings", isExpanded: $showAdvanced) { advanced.padding(.top, 8) }
                .font(.callout)
        }
    }

    private var sharing: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Share clipboard", isOn: $draft.shareClipboard)
                .accessibilityIdentifier("bridgevm.create.share-clipboard")
            if draft.kind == .linux {
                Text("Copy text both ways with spice-vdagent in Linux.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle("Share a folder", isOn: $draft.shareFolder)
                    .accessibilityIdentifier("bridgevm.create.share-folder")
                if draft.shareFolder {
                    HvfSharedFolderDirection(toWindowsOnly: $draft.shareToWindowsOnly)
                        .accessibilityIdentifier("bridgevm.create.share-direction")
                    Text(draft.shareToWindowsOnly
                        ? "Files in the VM’s folder under ~/BridgeVM Shared Folders are copied into Windows. Windows edits stay in Windows."
                        : "Windows can change or delete files in the VM’s folder under ~/BridgeVM Shared Folders, including files already there.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.callout)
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
                VMStorageLocation(folder: $draft.storageDir)
            }
            row("Memory") {
                Picker("Memory", selection: $draft.memMiB) {
                    ForEach(CreateVMMemoryOptions.current.choicesMiB, id: \.self) { Text("\($0 / 1024) GB").tag($0) }
                }.labelsHidden().frame(width: 150)
            }
            row("CPU") {
                Stepper(VMResourceLimits.cpuText(draft.cpuCount), value: $draft.cpuCount, in: 1...NewVMDraft.maximumCPUs).frame(width: 150)
            }
            if draft.createsDisk {
                row("Disk") {
                    Picker("Disk", selection: $draft.diskGiB) {
                        // Windows 11 needs 64 GB.
                        ForEach(draft.kind == .linux ? NewVMDraft.linuxDiskSizes : NewVMDraft.windowsDiskSizes, id: \.self) {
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
}

struct VMStorageLocation: View {
    @Binding var folder: URL?

    var body: some View {
        Button("Choose Folder…") { FileSelection.choose(directories: true) { folder = $0 } }
        Text(folder?.path ?? "VM library (default)")
            .font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            .help(folder?.path ?? "VM library (default)")
        if folder != nil {
            Button { folder = nil } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset storage location to the VM library")
        }
    }
}

extension LibraryModel {
    /// A renamed VM keeps its ID. An unreadable entry also reserves its own name.
    var usedNameSlugs: Set<String> {
        Set(vms.flatMap { [$0.slug, VMLibrary.registrationSlug(for: $0.name)] }
            + libraryIssues.map { VMConfig.slugify($0.entry.lastPathComponent) })
    }
}

extension CreateVMSheet {
    private var importWaits: Bool { draft.kind != .installWindows && library.firstRunImportBusy }

    /// Keep the user's settings and require a fresh ISO check before enabling Create.
    @ViewBuilder private var installerRecovery: some View {
        if (draft.kind == .importDisk && error == VMLibrary.installerISORefusal)
            || (draft.kind == .linux && draft.linuxISO?.problem == HvfWindowsInstallISOCheck.windowsInLinux) {
            Button("Use This ISO for Windows") {
                draft.isoPath = draft.diskPath
                draft.kind = .installWindows
                clearInputError()
            }
            .accessibilityIdentifier("bridgevm.create.use-windows-iso")
            .padding(.horizontal, 20).padding(.top, 8)
        } else if draft.kind == .installWindows, let problem = draft.iso?.problem,
                  problem == CreateFailure.isoUnreadable || problem == HvfWindowsInstallISOCheck.notDiskImage {
            Button("Retry ISO Check") {
                draft.iso = nil
                clearInputError()
            }
            .accessibilityIdentifier("bridgevm.create.retry-iso")
            .padding(.horizontal, 20).padding(.top, 8)
        }
    }

    /// Create was greyed out with no reason until drivers were chosen.
    var footerHint: String? {
        guard !working, creationState.permitsCreation, error.isEmpty else { return nil }
        return importWaits ? "Wait for the current import to finish." : draft.hint
    }

    var canCreate: Bool { !working && creationState.permitsCreation && !importWaits && draft.ready }

    func create() {
        guard canCreate, let name = VMLibrary.normalizedVMName(draft.name) else { return }
        show("")
        // If Return just cleared the previous disk’s files, show the change before importing.
        if draft.kind == .importDisk, let typed = draft.editingWindowsDisk, draft.chooseWindowsDisk(typed) { return }
        if let refusal = VMLibrary.storageLocationRefusal(draft.storageDir, libraryRoot: library.rootURL) {
            show(refusal, code: "hvf-import-invalid")
            return
        }
        if let inputs = draft.importInputs { startImport(inputs) } else { prepareInstallation(name) }
    }

    /// Problems with the files show here; the worker checks again before it copies.
    private func startImport(_ inputs: FirstRunImport.Inputs) {
        let slug = VMLibrary.registrationSlug(for: inputs.displayName)
        if let problem = library.vms.contains(where: { $0.slug == slug })
            ? FirstRunImportDestination.NameInUse.sentence : FirstRunImport.validate(inputs)?.description {
            show(problem, code: "hvf-import-invalid")
            return
        }
        library.returnToFirstRunInputs() // an earlier import whose result is still on screen
        library.selectedID = LibraryModel.firstRunImportSelectionID
        Task { [draft] in
            // Said here, not by the status view, which several windows can show and show again.
            if let failure = await library.importExistingHvfVM(inputs, draft: draft) { HvfNoticeAnnouncement.post(failure) }
        }
        dismiss()
    }

    private func prepareInstallation(_ name: String) {
        let job = VMCloneJob()
        creationJob = job
        preparation = "Checking the Windows ISO…"
        library.preparingNewVM = true
        let draft = draft
        let e2eUnattendedPath = library.e2eUnattendedPath
        let libraryRoot = library.rootURL
        creation = Task.detached {
            let inspected = HvfMediaFileVersion(resolving: draft.isoPath)
            let current = HvfWindowsInstallISOCheck.inspect(isoPath: draft.isoPath)
            if let problem = await MainActor.run(body: { job.isCancelled ? "" : self.draft.confirmWindowsISO(current) }) {
                await completeCreation(.refused(problem))
                return
            }
            guard let inspected else {
                await completeCreation(.refused(CreateFailure.isoChanged))
                return
            }
            let outcome: HVFCreationOutcome?
            do {
                let drivers = try draft.driverFolder.isEmpty ? await downloadDrivers(job)
                    : .init(payloadDirectory: draft.driverFolder, manifestPath: draft.driverManifest)
                try Task.checkCancellation() // checking and unpacking the drivers does not stop for Cancel
                outcome = VMLibrary.createWindowsHVFInstall(
                    name: name, isoPath: draft.isoPath, edition: current.editions.first { $0.index == draft.edition },
                    diskGiB: draft.diskGiB,
                    drivers: drivers, inspectedISO: inspected,
                    e2eUnattendedPath: e2eUnattendedPath,
                    storageDir: draft.storageDir, width: 1440, height: 900,
                    memMiB: draft.memMiB, cpuCount: draft.cpuCount, networkEnabled: draft.network,
                    shareClipboard: draft.shareClipboard, shareFolder: draft.shareFolder,
                    shareToWindowsOnly: draft.shareToWindowsOnly,
                    libraryRoot: libraryRoot, job: job, isoProgress: { percent in
                        DispatchQueue.main.async {
                            guard creationJob === job else { return }
                            switch percent {
                            case 0: preparation = "Copying the Windows ISO…"
                            case 100: preparation = "Preparing VM files…"
                            default: preparation = "Copying the Windows ISO… \(percent)%"
                            }
                        }
                    })
            } catch is CancellationError {
                outcome = .refused("")
            } catch {
                outcome = .refused((error as? HvfWindowsDriverPayloadFetch.Failure)?.message ?? error.localizedDescription)
            }
            await completeCreation(outcome)
        }
    }

    /// Too late once the VM is being saved: Create then finishes and shows that VM.
    private func cancelCreation() {
        creationJob?.cancel()
        if creationJob?.isCancelled == true { creation?.cancel() }
        library.objectWillChange.send() // the job isn’t observable; the footer reads it again
    }

    private nonisolated func downloadDrivers(_ job: VMCloneJob) async throws -> HvfWindowsDriverPayloadFetch.Prepared {
        await MainActor.run { preparation = "Checking Windows drivers…" }
        return try HvfWindowsDriverPayloadFetch.prepare { percent in
            DispatchQueue.main.async {
                guard creationJob === job else { return }
                preparation = percent == 100 ? "Checking Windows drivers…" : "Downloading Windows drivers… \(percent)%"
            }
        }
    }

    private func completeCreation(_ outcome: HVFCreationOutcome?) {
        creationJob = nil
        let result = creationState.complete(outcome, adopt: library.add)
        show(result.message, code: result.code)
        if result.dismiss { dismiss() }
        library.preparingNewVM = false
        let quits = library.quitAfterVMPreparation != nil
        library.finishVMPreparation(succeeded: result.dismiss)
        if result.dismiss, !quits, case let .created(config)? = outcome { _ = library.windowsInstallSession(for: config).start() }
    }

    private func recoverCreatedVM() {
        guard !working, !creationState.permitsCreation else { return }
        if creationState.recover(adopt: library.add) { dismiss() }
        else { show(creationState.recoveryFailureMessage, code: creationFailureCode) }
    }

    /// Says each failure here: onChange would miss the same one again, cleared and set in one update.
    private func show(_ message: String, code: String = "") {
        creationFailureCode = code
        error = message
        if !message.isEmpty { HvfNoticeAnnouncement.post(message) }
    }

    private func clearInputError() {
        guard creationState.permitsCreation, creationFailureCode == "hvf-import-invalid" else { return }
        show("")
    }
}
