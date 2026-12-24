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

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { nil }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Key.self)
        try fields.encode("bridgevm.app-set-\(setting.name).v1", forKey: Key("schema"))
        try fields.encode("saved-configuration", forKey: Key("scope"))
        try fields.encode(vmID, forKey: Key("vmID"))
        switch setting {
        case let .resources(cpus, memory):
            try fields.encode(cpus, forKey: Key("cpuCount"))
            try fields.encode(memory, forKey: Key("memoryMiB"))
        case let .toggle(toggle, on): try fields.encode(on, forKey: Key(toggle.jsonField))
        case .resolution(let mode): try fields.encode(mode, forKey: Key("guestResolution"))
        case .commandKey(let mode): try fields.encode(mode, forKey: Key("commandKeyMode"))
        }
        try fields.encode(complete, forKey: Key("complete"))
        try fields.encodeIfPresent(changed, forKey: Key("changed"))
        try fields.encodeIfPresent(unavailableReason, forKey: Key("unavailableReason"))
        if unavailableReason == "hostResourceLimit" {
            try fields.encode(NativeRuntimeSetting.cpuLimit, forKey: Key("maximumCPUCount"))
            try fields.encode(CreateVMMemoryOptions.current.choicesMiB, forKey: Key("memoryChoicesMiB"))
        }
    }

    static func run(rootURL: URL, id: String, setting: NativeRuntimeSetting) -> Self {
        func result(_ reason: String? = nil, changed: Bool? = false) -> Self {
            Self(vmID: id.precomposedStringWithCanonicalMapping, setting: setting, changed: changed, unavailableReason: reason)
        }
        let request: NativeRuntimeSettingsRequest
        do {
            let target = try NativeCLITarget(rootURL: rootURL, id: id)
            guard let digest = target.saved.digest else { return result("configurationUnavailable") }
            request = .init(library: target.library.identity, appInstanceID: try target.status().appInstanceID,
                            vmID: id, savedDigest: digest, setting: setting)
        } catch {
            return result(NativeCLITarget.reason(error))
        }
        // Never replay the mutation: after a lost response the owner may already have saved it.
        guard let outcome = try? NativeRuntimeClient.query(rootURL: rootURL, request: request).outcome else {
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
            let id = NativeCLITextValue.escaped(vmID), status = changed == true ? "saved" : "unchanged"
            let value: String
            switch setting {
            case .toggle(.autoStart, let on):
                return "\(id): automatic start when BridgeVM opens is \(on ? "on" : "off") (\(status)).\n"
            case .toggle(.hardwareCursor, let on):
                return "\(id): Use Mac pointer for Windows: \(on ? "on" : "off") (\(status)).\n"
                    + "After Guest Tools updates the 2D display driver setting, restart Windows for it to take effect.\n"
            case .toggle(.network, let on): value = "networking \(on ? "on" : "off")"
            case .toggle(.durableDiskWrites, let on): value = "durable disk writes \(on ? "on" : "off")"
            case .toggle(.retina, let on): value = "experimental Retina resolution \(on ? "on" : "off")"
            case .resolution(let mode): value = "startup resolution \(mode)"
            case .commandKey(let mode): value = "Command key: \(mode == "mac" ? "Mac shortcuts" : "Windows key")"
            case let .resources(cpus, memory): value = "\(cpus) CPUs, \(memory) MiB"
            }
            return "\(id): \(value) for the next start (\(status)).\n"
        }
        switch (reason, setting) {
        case ("hostResourceLimit", _):
            let choices = CreateVMMemoryOptions.current.choicesMiB.map(String.init).joined(separator: ", ")
            return "Keep the saved value or choose 1–\(NativeRuntimeSetting.cpuLimit) CPUs and memory in MiB from: \(choices).\n"
        case ("configurationUnavailable", _): return "Check the VM ID and its saved settings in BridgeVM.\n"
        case ("unsupportedTarget", .toggle(.hardwareCursor, _)):
            return "Choose an installed BridgeVM Windows VM with the VirtIO display driver.\n"
        case ("unsupportedTarget", .toggle(.retina, _)):
            return "Choose an installed BridgeVM Windows VM with the signed 2D display driver and 3D graphics off.\n"
        case ("unsupportedTarget", _): return "Choose an installed Windows VM that uses the BridgeVM engine.\n"
        case ("suspended", .toggle(.autoStart, _)):
            return "Windows is suspended. Change automatic startup in BridgeVM Settings, or hold Option when opening BridgeVM to skip it once.\n"
        case ("suspended", _): return HvfSuspend.resumeFirst + "\n"
        case ("mediaUnavailable", _): return "Reconnect the VM’s disk and check its boot settings.\n"
        case ("configurationChanged", _): return "Refresh the library in BridgeVM and check the saved settings.\n"
        case ("busy", _): return "Shut down Windows, close Settings and wait for other VM operations to finish.\n"
        case ("pendingSetting", _):
            return "A change from the last run hasn’t been saved. Check this VM’s settings in BridgeVM.\n"
        case ("saveRefused", _): return "Couldn’t save these settings. Check disk space and whether the VM is in use.\n"
        case ("unconfirmed", _): return "Couldn’t confirm the save. Check the VM’s settings before trying again.\n"
        default: return NativeCLIReason.sentence(reason, vmID: vmID, action: "saving settings for") + "\n"
        }
    }
}

extension NativeRuntimeSetting {
    /// `name` and `values` are the command's `set-<name>` and its `--flag value` pairs.
    static func parse(name: String, values: [String: String]) throws -> Self {
        if name == "resources" {
            guard values.count == 2, let cpus = values["--cpus"].flatMap(Int.init),
                  let memory = values["--memory-mib"].flatMap(Int.init) else {
                throw NativeCLIError.invalid("Expected set-resources ID --cpus N --memory-mib N.")
            }
            return .resources(cpuCount: cpus, memoryMiB: memory)
        }
        let toggle = Toggle(rawValue: name)
        let choices = toggle != nil ? ["on", "off"] : name == "resolution" ? resolutionChoices
            : HvfCommandKeyMode.allCases.map(\.rawValue)
        guard values.count == 1, let value = values["--" + name], choices.contains(value) else {
            throw NativeCLIError.invalid("Expected set-\(name) ID --\(name) \(choices.joined(separator: "|")).")
        }
        if let toggle { return .toggle(toggle, value == "on") }
        return name == "resolution" ? .resolution(value) : .commandKey(value)
    }

    static let names = ["resources", "resolution", "command-key"] + Toggle.allCases.map(\.rawValue)
}

extension NativeRuntimeSetting.Toggle {
    var jsonField: String {
        switch self {
        case .network: return "networkEnabled"
        case .durableDiskWrites: return "durableDiskWritesEnabled"
        case .autoStart: return "startWithBridgeVM"
        case .retina: return "retinaEnabled"
        case .hardwareCursor: return "hardwareCursorEnabled"
        }
    }
}
