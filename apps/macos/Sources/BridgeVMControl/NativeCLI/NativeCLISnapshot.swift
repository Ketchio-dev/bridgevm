import Foundation

struct NativeCLISnapshotResult: Encodable {
    let schema = "bridgevm.app-snapshot.v1"
    let command: String
    let vmID: String
    let libraryPath: String
    let snapshotPath: String?
    let complete: Bool
    let unavailableReason: String?
    /// The helper's own error text, when the reason above is the app's sentence for it.
    var detail: String? = nil
    /// The snapshot’s ID on successful creation, verification, rename or selected export.
    var snapshotID: String? = nil
    /// Only a successful check of the saved session reports true.
    var memoryChecked: Bool? = nil
    /// A successful disk operation may still have lost the name or running session.
    var warning: String? = nil
    /// The SIGINT or SIGTERM that cancelled the helper; the exit status is 128 plus it.
    var cancelSignal: Int32? = nil

    var exitStatus: Int32 { cancelSignal.map { 128 + $0 } ?? (complete ? 0 : 1) }

    var text: String {
        var lines = [
            command == "rename" || command == "verify" || (command == "export" && snapshotID != nil) ? "Snapshot \(command): \(vmID)" : "Powered-off snapshot \(command): \(vmID)",
            "Result: \(complete ? "complete" : cancelSignal == nil ? "refused" : "canceled")",
        ]
        if command == "export", let snapshotID { lines.append("Source snapshot: \(snapshotID)") }
        if let snapshotPath { lines.append("Snapshot: \(snapshotPath)") }
        if let unavailableReason {
            lines.append("Reason: " + NativeCLIReason.namingLibrary(unavailableReason, vmID: vmID, libraryPath: libraryPath))
        }
        if let warning { lines.append("Warning: \(warning)") }
        lines.append("This host operation does not prove a guest boot or guest-visible restore.")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The app's sentence for a failure it knows (a running VM, no snapshot, a full drive…), with the
    /// helper's text kept as detail; BridgeVM's own refusals and other helper text pass through.
    static func reason(for error: Error, operation: HvfWindowsSnapshotCommand.Operation, discardChanges: Bool) -> (String, String?) {
        let raw = error.localizedDescription
        guard !(error is NativeCLIError),
              let plain = HvfWindowsSnapshotModel.knownMessage(for: error, operation: operation, discardChanges: discardChanges), plain != raw
        else { return (raw, nil) }
        return (plain, raw)
    }

    /// What a cancelled helper leaves: its old state or its complete result, never a mix.
    static func cancelled(_ cancel: HvfHelperProcess.Cancelled, command: String, vmID: String,
                          libraryPath: String) -> Self {
        let reason: String
        switch command {
        case "verify": reason = "Verification canceled. The VM and snapshot are unchanged."
        case "restore": reason = "Canceled; the VM's disk and UEFI vars are either unchanged or fully restored from the snapshot."
        case "export": reason = "Canceled; the VM is unchanged, and the export destination holds either its previous contents or a complete export."
        default: reason = "Canceled; the VM's disk and UEFI vars are unchanged, and no partial snapshot was added."
        }
        return Self(command: command, vmID: vmID, libraryPath: libraryPath, snapshotPath: nil,
                    complete: false, unavailableReason: reason, cancelSignal: cancel.signal)
    }
}

enum NativeCLISnapshot {
    /// Check the selected backup, never the active pair.
    static func verify(rootURL: URL, id: String, snapshotID: String,
                       repoRoot: URL = HvfEngineSession.defaultRepoRoot()) -> NativeCLISnapshotResult {
        do {
            let config = try NativeLibraryReader.readConfig(rootURL: rootURL, id: id)
            let engine = try NativeCLISnapshotAdmission.engine(config, rootURL: rootURL)
            let target = try selected(snapshotID, in: HvfDiskGrow.bundle(config: engine))
            let helper = try HvfWindowsSnapshotCommand.helper(in: repoRoot)
            let check = try HvfWindowsSnapshotCommand.verify(target, helper: helper)
            return .init(command: "verify", vmID: id, libraryPath: rootURL.path, snapshotPath: target.path,
                         complete: true, unavailableReason: nil, snapshotID: snapshotID,
                         memoryChecked: check == .checked,
                         warning: "The system disk and boot settings match the manifest. \(check.detail) TPM state wasn’t checked.")
        } catch let cancel as HvfHelperProcess.Cancelled {
            return .cancelled(cancel, command: "verify", vmID: id, libraryPath: rootURL.path)
        } catch {
            return .init(command: "verify", vmID: id, libraryPath: rootURL.path, snapshotPath: nil,
                         complete: false, unavailableReason: error.localizedDescription)
        }
    }

    /// Like the app, update only the display name. No helper or guest shutdown is needed.
    static func rename(rootURL: URL, id: String, snapshotID: String, name: String) -> NativeCLISnapshotResult {
        do {
            let config = try NativeLibraryReader.readConfig(rootURL: rootURL, id: id)
            let engine = try NativeCLISnapshotAdmission.engine(config, rootURL: rootURL)
            let bundle = try NativeCLISnapshotAdmission.managedBundle(engine)
            let target = try selected(snapshotID, in: bundle)
            try HvfWindowsSnapshotStore.rename(target, to: name, bundle: bundle)
            return .init(command: "rename", vmID: id, libraryPath: rootURL.path, snapshotPath: target.path,
                         complete: true, unavailableReason: nil, snapshotID: snapshotID)
        } catch {
            return .init(command: "rename", vmID: id, libraryPath: rootURL.path, snapshotPath: nil,
                         complete: false, unavailableReason: error.localizedDescription)
        }
    }

    // Only use a listed entry. Never build a path from user input or fall back to newest.
    fileprivate static func selected(_ id: String, in bundle: URL?) throws -> URL {
        guard let bundle, let entry = HvfWindowsSnapshotStore.list(bundle: bundle).first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else {
            throw NativeCLIError.unavailable("No matching snapshot is available. Check the VM’s drive and use an ID from snapshot-list.")
        }
        return entry.url
    }

    static func run(
        rootURL: URL,
        id: String,
        operation: HvfWindowsSnapshotCommand.Operation,
        snapshotID: String? = nil,
        name: String? = nil,
        repoRoot: URL = HvfEngineSession.defaultRepoRoot()
    ) -> NativeCLISnapshotResult {
        let command: String
        switch operation {
        case .create: command = "create"
        case .restore: command = "restore"
        case .delete: command = "delete"
        }
        var discardChanges = false
        do {
            let config = try NativeLibraryReader.readConfig(rootURL: rootURL, id: id)
            discardChanges = config.rollbackEnabled == true
            guard config.backendKind == "hvf-engine" else {
                throw NativeCLIError.unavailable("Powered-off snapshots require the saved own-HVF backend.")
            }
            guard config.installPending != true else {
                throw NativeCLIError.unavailable("Windows installation must finish before snapshot operations.")
            }
            let engine = try NativeCLISnapshotAdmission.engine(config, rootURL: rootURL)
            let target = try snapshotID.map { try selected($0, in: HvfDiskGrow.bundle(config: engine)) }
            var plan = try HvfWindowsSnapshotCommand.plan(
                config: engine,
                repoRoot: repoRoot,
                operation: operation,
                target: target,
                name: name
            )
            var warning: String?
            if operation == .create {
                plan = try HvfWindowsSnapshotCommand.create(plan: plan, arguments: plan.arguments(for: .create))
                warning = HvfWindowsSnapshotCommand.nameCreated(plan)
            } else if operation == .delete {
                try HvfWindowsSnapshotStore.delete(plan.snapshot, bundle: plan.bundle)
            } else {
                warning = try HvfWindowsSnapshotCommand.restore(plan: plan, arguments: plan.arguments(for: operation), libraryRoot: rootURL)
            }
            return NativeCLISnapshotResult(
                command: command,
                vmID: id,
                libraryPath: rootURL.path,
                snapshotPath: plan.snapshot.path,
                complete: true,
                unavailableReason: nil,
                snapshotID: operation == .create ? plan.snapshot.lastPathComponent : nil,
                warning: warning.map { HvfLinuxGuest.text($0, linux: config.isLinux) }
            )
        } catch let cancel as HvfHelperProcess.Cancelled {
            return .cancelled(cancel, command: command, vmID: id, libraryPath: rootURL.path)
        } catch {
            let (reason, detail) = NativeCLISnapshotResult.reason(for: error, operation: operation, discardChanges: discardChanges)
            return NativeCLISnapshotResult(command: command, vmID: id, libraryPath: rootURL.path, snapshotPath: nil,
                                           complete: false, unavailableReason: reason, detail: detail)
        }
    }
}

/// Snapshot commands run without the app's library admission. The app does not
/// load a VM with a relocation record (VMLibrary.scan), so no app snapshot can
/// reach it; refuse here too, before any directory, lease or helper work.
enum NativeCLISnapshotAdmission {
    /// Same managed pair as create/restore, but metadata operations need no helper or shutdown.
    static func managedBundle(_ engine: HvfEngineConfig) throws -> URL {
        guard let bundle = HvfDiskGrow.bundle(config: engine),
              [engine.targetDiskPath, engine.uefiVarsPath].allSatisfy({ path in
                  let url = URL(fileURLWithPath: path)
                  return HvfWindowsSnapshotCommand.canonical(url) && HvfWindowsSnapshotCommand.regularFile(url)
              }) else { throw NativeCLIError.unavailable("Missing or unsafe VM disk or boot settings.") }
        return bundle
    }

    static func engine(_ config: VMConfig, rootURL: URL) throws -> HvfEngineConfig {
        guard !VMRelocationJournal.isPending(config, rootURL: rootURL) else {
            throw NativeCLIError.unavailable(
                "VM relocation recovery is unresolved. Check both bundles and the registration before snapshot operations.")
        }
        guard let engine = HvfEngineConfig.libraryVM(config, rootURL: rootURL) else {
            throw NativeCLIError.unavailable("Cannot form the saved VM's HVF snapshot configuration.")
        }
        return engine
    }
}

enum NativeCLISnapshotExport {
    static func run(
        rootURL: URL,
        options: NativeCLISnapshotExportOptions,
        repoRoot: URL = HvfEngineSession.defaultRepoRoot()
    ) -> NativeCLISnapshotResult {
        var discardChanges = false
        do {
            let resolved = NativeCLISnapshotExportOptions(
                id: options.id,
                output: resolvedOutput(options.output), snapshotID: options.snapshotID
            )
            let config = try NativeLibraryReader.readConfig(rootURL: rootURL, id: options.id)
            discardChanges = config.rollbackEnabled == true
            guard config.backendKind == "hvf-engine" else { throw unavailable("Powered-off snapshot export requires the saved own-HVF backend.") }
            guard config.installPending != true else { throw unavailable("Windows installation must finish before snapshot export.") }
            let engine = try NativeCLISnapshotAdmission.engine(config, rootURL: rootURL)
            if let id = options.snapshotID {
                let source = try NativeCLISnapshot.selected(id, in: HvfDiskGrow.bundle(config: engine))
                try checkOutput(resolved.output, engine: engine)
                let helper = try HvfWindowsSnapshotCommand.helper(in: repoRoot)
                _ = try HvfWindowsSnapshotCommand.invoke(helper, ["export-saved", source.path, resolved.output.path, config.slug])
                var saved = result(rootURL, resolved, complete: true, reason: nil)
                saved.snapshotID = id
                saved.warning = "Only the saved system disk and boot settings were exported, not memory, TPM state or data disks."
                return saved
            }
            let plan = try HvfWindowsSnapshotCommand.plan(config: engine, repoRoot: repoRoot, operation: .create)
            try checkOutput(resolved.output, engine: engine)
            // Create hashes both members into the manifest; restore verifies them before use.
            _ = try HvfWindowsSnapshotCommand.invoke(plan.executable,
                ["export", plan.disk.path, plan.vars.path, resolved.output.path, plan.vmID])
            return result(rootURL, resolved, complete: true, reason: nil)
        } catch let cancel as HvfHelperProcess.Cancelled {
            return .cancelled(cancel, command: "export", vmID: options.id, libraryPath: rootURL.path)
        } catch {
            var (reason, detail) = NativeCLISnapshotResult.reason(for: error, operation: .create, discardChanges: discardChanges)
            // An export writes only to its destination, often another drive: that one is full, not the VM's.
            if reason == HvfWindowsSnapshotModel.knownMessage(for: CocoaError(.fileWriteOutOfSpace), operation: .create) {
                reason = Self.destinationFull
            } else if options.snapshotID != nil, let detail, detail.contains("does not match the hash") || detail.contains("unusable snapshot manifest") {
                reason = "The saved snapshot failed verification. Check another snapshot before exporting."
            }
            var refused = result(rootURL, options, complete: false, reason: reason)
            refused.detail = detail
            return refused
        }
    }

    static let destinationFull = "There isn’t enough space on the drive you’re exporting to. Free up space there or choose another destination, then try again."

    private static func result(_ root: URL, _ options: NativeCLISnapshotExportOptions, complete: Bool, reason: String?) -> NativeCLISnapshotResult {
        NativeCLISnapshotResult(command: "export", vmID: options.id, libraryPath: root.path, snapshotPath: complete ? options.output.path : nil, complete: complete, unavailableReason: reason)
    }

    private static func unavailable(_ message: String) -> NativeCLIError { .unavailable(message) }

    private static func checkOutput(_ output: URL, engine: HvfEngineConfig) throws {
        guard let context = engine.libraryContext, HvfDiskGrow.bundle(config: engine) != nil else {
            throw unavailable("Check the VM’s saved storage location before exporting.")
        }
        if let reason = HvfSavedSnapshotExport.destinationRefusal(output, context: context) {
            throw unavailable(reason)
        }
    }

    private static func resolvedOutput(_ output: URL) -> URL {
        let output = output.standardizedFileURL
        var ancestor = output.deletingLastPathComponent()
        var suffix = [output.lastPathComponent]
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            suffix.insert(ancestor.lastPathComponent, at: 0)
            ancestor.deleteLastPathComponent()
        }
        var resolved = ancestor.resolvingSymlinksInPath()
        for component in suffix { resolved.appendPathComponent(component, isDirectory: true) }
        return resolved.standardizedFileURL
    }
}

struct NativeCLISnapshotExportOptions: Equatable {
    let id: String
    let output: URL
    var snapshotID: String? = nil
}
