import Foundation

struct NativeCLISetPreference: Encodable {
    let vmID: String
    /// The requested value; only `complete` confirms it.
    let setting: NativeRuntimeSetting
    /// Nil when the reply was inconclusive.
    let changed: Bool?
    let unavailableReason: String?

    var complete: Bool { unavailableReason == nil }
    var exitStatus: Int32 { complete ? 0 : (unavailableReason == "hostResourceLimit" ? 2 : 1) }

    private enum CodingKeys: String, CodingKey {
        case schema, vmID, complete, changed, unavailableReason, maximumCPUCount, memoryChoicesMiB
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode("bridgevm.app-set.v1", forKey: .schema)
        try fields.encode(vmID, forKey: .vmID)
        try fields.encode(complete, forKey: .complete)
        try fields.encodeIfPresent(changed, forKey: .changed)
        try fields.encodeIfPresent(unavailableReason, forKey: .unavailableReason)
        if unavailableReason == "hostResourceLimit" {
            try fields.encode(NativeRuntimeSetting.cpuLimit, forKey: .maximumCPUCount)
            try fields.encode(CreateVMMemoryOptions.current.choicesMiB, forKey: .memoryChoicesMiB)
        }
    }

    static func run(rootURL: URL, id: String, setting: NativeRuntimeSetting) -> Self {
        func result(_ reason: String? = nil, changed: Bool? = false) -> Self {
            Self(vmID: id.precomposedStringWithCanonicalMapping, setting: setting, changed: changed, unavailableReason: reason)
        }
        let target: NativeCLITarget
        do {
            target = try NativeCLITarget(rootURL: rootURL, id: id)
            _ = try target.status()
        } catch { return result(NativeCLITarget.reason(error)) }
        guard let digest = target.saved.digest else { return result("configurationUnavailable") }
        // As in create-linux, inspect the disc here, not on the app’s main actor or under the socket timeout.
        var request = setting
        if case let .installerISO(path?, _) = setting {
            guard target.config?.isLinux == true else { return result("unsupportedTarget") }
            guard let file = NativeRuntimeSetting.InstallerFile(path), VMLibrary.isInstallerISO(path),
                  HvfWindowsInstallISOCheck.inspect(isoPath: path, linux: true).problem == nil else {
                return result("invalidInstallerISO")
            }
            request = .installerISO(path, inspected: file)
        }
        // Never replay the mutation: after a lost response the owner may already have saved it.
        guard let outcome = try? NativeRuntimeClient.query(library: target.library,
            .set(vmID: id, savedDigest: digest, setting: request), as: NativeRuntimeSettingOutcome.self) else {
            return result("unconfirmed", changed: nil)
        }
        switch outcome {
        case .saved: return result(changed: true)
        case .unchanged: return result()
        case .unconfirmed: return result("unconfirmed", changed: nil)
        default: return result(outcome.rawValue)
        }
    }

    var text: String {
        guard let reason = unavailableReason else {
            let id = NativeCLITextValue.escaped(vmID)
            guard changed == true else { return "\(id): already set. Nothing changed.\n" }
            if case .name = setting { return "Renamed the VM. Its ID is still \(id).\n" }
            if case .toggle(.hardwareCursor, _) = setting {
                return "\(id): saved for the next start. Then restart Windows once more for it to take effect.\n"
            }
            return "\(id): saved for the next start.\n"
        }
        switch (reason, setting) {
        case ("hostResourceLimit", _):
            let choices = CreateVMMemoryOptions.current.choicesMiB.map(String.init).joined(separator: ", ")
            return "Keep the saved value or choose 1–\(NativeRuntimeSetting.cpuLimit) CPUs and memory in MiB from: \(choices).\n"
        case ("configurationUnavailable", _): return "Check the VM ID and its saved settings in BridgeVM.\n"
        case ("unsupportedTarget", .installerISO), ("unsupportedTarget", .toggle(.nestedVirtualization, _)):
            return "Choose a Linux VM that uses the BridgeVM engine.\n"
        case ("invalidInstallerISO", _): return "Choose a readable ARM64 Linux installer ISO, not a Windows or Intel/AMD installer.\n"
        case ("unsupportedTarget", .toggle(.hardwareCursor, _)):
            return "Choose an installed BridgeVM Windows VM with the VirtIO display driver.\n"
        case ("unsupportedTarget", .toggle(.retina, _)):
            return "Choose an installed BridgeVM Windows VM with the signed 2D display driver and 3D graphics off.\n"
        case ("unsupportedTarget", _): return "Choose an installed VM that uses the BridgeVM engine.\n"
        case ("suspended", .toggle(.autoStart, _)):
            return "The VM is suspended. Change automatic startup in BridgeVM Settings, or hold Option when opening BridgeVM to skip it once.\n"
        case ("suspended", _): return HvfSuspend.resumeFirst + " If Discard changes at shutdown is on, copy important files outside the VM first.\n"
        case ("mediaUnavailable", _): return "Reconnect the VM’s disk and check its boot settings.\n"
        case ("configurationChanged", _): return "Refresh the library in BridgeVM and check the saved settings.\n"
        case ("busy", _): return "Shut down the VM, close Settings and wait for other VM operations to finish.\n"
        case ("pendingSetting", _):
            return "A change from the last run hasn’t been saved. Check this VM’s settings in BridgeVM.\n"
        case ("saveRefused", _): return "Couldn’t save these settings. Check disk space and whether the VM is in use.\n"
        case ("unconfirmed", _): return "Couldn’t confirm the save. Check the VM’s settings before trying again.\n"
        default: return NativeCLIReason.sentence(reason, vmID: vmID, action: "saving settings for") + "\n"
        }
    }
}

extension NativeRuntimeSetting {
    /// The NAME=VALUE arguments of `set`: one setting, or cpus and memory-mib together.
    static func parse(_ arguments: some Sequence<String>) throws -> Self {
        var values: [String: String] = [:]
        for argument in arguments {
            let pair = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard pair.count == 2, !pair[1].isEmpty, values.updateValue(pair[1], forKey: pair[0]) == nil else {
                throw NativeCLIError.invalid("Expected NAME=VALUE once per setting. Settings:\n\(usage)")
            }
        }
        if values.count == 2, let cpus = values["cpus"].flatMap(Int.init), let memory = values["memory-mib"].flatMap(Int.init) {
            return .resources(cpuCount: cpus, memoryMiB: memory)
        }
        if values.count == 1, let (name, value) = values.first {
            if name == "name" {
                guard let trimmed = VMLibrary.normalizedDisplayName(value) else { throw NativeCLIError.invalid(HvfEngineSession.invalidVMName) }
                return .name(trimmed)
            }
            if name == "port-forwards" {
                if value == "none" { return .portForwards(nil) }
                guard let rules = HvfPortForwards.parse(value), !rules.isEmpty,
                      !HvfPortForwards.repeatsMacPort(rules), rules.allSatisfy({ $0.host >= HvfPortForwards.firstOpenMacPort }) else {
                    throw NativeCLIError.invalid("Use Mac:guest TCP ports such as 8080:80,2222:22, each Mac port once from 1024 up, or none to clear all rules.")
                }
                return .portForwards(HvfPortForwards.text(rules))
            }
            if name == "installer-iso" {
                if value == "none" { return .installerISO(nil) }
                return .installerISO(try NativeCLICreateWindowsParser.isoPath(value, linux: true))
            }
            if let toggle = Toggle(rawValue: name), ["on", "off"].contains(value) { return .toggle(toggle, value == "on") }
            if name == "resolution", resolutionChoices.contains(value) { return .resolution(value) }
            if name == "command-key", HvfCommandKeyMode(rawValue: value) != nil { return .commandKey(value) }
        }
        throw NativeCLIError.invalid("Set one of these at a time:\n\(usage)")
    }

    static let usage = """
          name=NAME                  Rename the VM without changing its ID or files.
          cpus=N memory-mib=N        Always together.
          network=on|off
          port-forwards=8080:80,2222:22
                                     Replace all TCP rules (127.0.0.1 only).
          port-forwards=none         Clear all rules. Does not change network=on|off.
          installer-iso=/absolute/path.iso
                                     Linux only. Keep the ARM64 installer ISO in place.
          installer-iso=none         Detach the Linux installer without deleting it.
          resolution=MODE            At startup: \(resolutionChoices.prefix(5).joined(separator: ", ")),
                                     \(resolutionChoices.dropFirst(5).joined(separator: ", ")).
          retina=on|off              Experimental: native pixels at 200%. Off later sets 100%.
          command-key=mac|windows    What the Command key does in the VM.
          hardware-cursor=on|off     On: the Mac draws the pointer.
          auto-start=on|off          Start or resume this VM when BridgeVM opens.
          nested-virtualization=on|off
                                     Experimental Linux KVM on supported Macs. Disables Suspend and live snapshots.
          durable-disk-writes=on|off Slower. Off can lose the last second of writes
                                     if the Mac loses power.
    """
}
