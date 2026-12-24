import Foundation

struct NativeCLISetPreference: Encodable {
    let schema: String
    let scope = "saved-configuration"
    let vmID: String
    /// Requested values; only complete confirms them. Omitted changed means the reply was inconclusive.
    let cpuCount, memoryMiB: Int?
    let networkEnabled, durableDiskWritesEnabled, startWithBridgeVM: Bool?
    let guestResolution, commandKeyMode: String?
    let retinaEnabled, hardwareCursorEnabled: Bool?
    let complete: Bool
    let changed: Bool?
    let unavailableReason: String?
    let maximumCPUCount: Int?
    let memoryChoicesMiB: [Int]?

    var exitStatus: Int32 { complete ? 0 : (unavailableReason == "hostResourceLimit" ? 2 : 1) }

    static func run(rootURL: URL, id: String, cpuCount: Int, memoryMiB: Int) -> Self {
        run(rootURL: rootURL, id: id, operation: .resources, cpuCount: cpuCount, memoryMiB: memoryMiB)
    }

    static func run(rootURL: URL, id: String, networkEnabled: Bool) -> Self {
        run(rootURL: rootURL, id: id, operation: .network, networkEnabled: networkEnabled)
    }

    static func run(rootURL: URL, id: String, durableDiskWritesEnabled: Bool) -> Self {
        run(rootURL: rootURL, id: id, operation: .durableDiskWrites, durableDiskWritesEnabled: durableDiskWritesEnabled)
    }

    static func run(rootURL: URL, id: String, startWithBridgeVM: Bool) -> Self {
        run(rootURL: rootURL, id: id, operation: .autoStart, startWithBridgeVM: startWithBridgeVM)
    }

    static func run(rootURL: URL, id: String, retinaEnabled: Bool) -> Self {
        run(rootURL: rootURL, id: id, operation: .retina, retinaEnabled: retinaEnabled)
    }

    static func run(rootURL: URL, id: String, hardwareCursorEnabled: Bool) -> Self {
        run(rootURL: rootURL, id: id, operation: .hardwareCursor, hardwareCursorEnabled: hardwareCursorEnabled)
    }

    static func run(rootURL: URL, id: String, guestResolution: String) -> Self {
        run(rootURL: rootURL, id: id, operation: .resolution, guestResolution: guestResolution)
    }

    static func run(rootURL: URL, id: String, commandKeyMode: String) -> Self {
        run(rootURL: rootURL, id: id, operation: .commandKey, commandKeyMode: commandKeyMode)
    }

    private static func run(rootURL: URL, id: String, operation: NativeRuntimeSettingsRequest.Operation,
                            cpuCount: Int? = nil, memoryMiB: Int? = nil, networkEnabled: Bool? = nil,
                            durableDiskWritesEnabled: Bool? = nil, startWithBridgeVM: Bool? = nil,
                            guestResolution: String? = nil, commandKeyMode: String? = nil,
                            retinaEnabled: Bool? = nil, hardwareCursorEnabled: Bool? = nil) -> Self {
        func result(_ reason: String? = nil, changed: Bool? = false) -> Self {
            let showChoices = operation == .resources && reason == "hostResourceLimit"
            let schema = switch operation {
            case .resources: "bridgevm.app-set-resources.v1"
            case .network: "bridgevm.app-set-network.v1"
            case .durableDiskWrites: "bridgevm.app-set-durable-disk-writes.v1"
            case .autoStart: "bridgevm.app-set-auto-start.v1"
            case .resolution: "bridgevm.app-set-resolution.v1"
            case .commandKey: "bridgevm.app-set-command-key.v1"
            case .retina: "bridgevm.app-set-retina.v1"
            case .hardwareCursor: "bridgevm.app-set-hardware-cursor.v1"
            }
            return Self(schema: schema,
                        vmID: id.precomposedStringWithCanonicalMapping, cpuCount: cpuCount, memoryMiB: memoryMiB,
                        networkEnabled: networkEnabled, durableDiskWritesEnabled: durableDiskWritesEnabled,
                        startWithBridgeVM: startWithBridgeVM, guestResolution: guestResolution,
                        commandKeyMode: commandKeyMode, retinaEnabled: retinaEnabled,
                        hardwareCursorEnabled: hardwareCursorEnabled,
                        complete: reason == nil, changed: changed, unavailableReason: reason,
                        maximumCPUCount: showChoices ? NativeRuntimeSettingsRequest.cpuLimit : nil,
                        memoryChoicesMiB: showChoices ? CreateVMMemoryOptions.current.choicesMiB : nil)
        }
        let request: NativeRuntimeSettingsRequest
        do {
            let library = try NativeRuntimeLibraryHandle.open(rootURL: rootURL, create: false)
            let saved = NativeCLIStatusConfiguration.read(library: library, id: id)
            guard let digest = saved.digest else { return result("configurationUnavailable") }
            let status = try NativeRuntimeClient.query(rootURL: rootURL, request: .init(
                schema: NativeRuntimeCodec.requestSchema, operation: "status", requestID: UUID().uuidString,
                library: library.identity, vmID: id, savedConfiguration: saved))
            request = .init(schema: operation, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: status.appInstanceID, vmID: id, savedDigest: digest,
                cpuCount: cpuCount, memoryMiB: memoryMiB, networkEnabled: networkEnabled,
                durableDiskWritesEnabled: durableDiskWritesEnabled, startWithBridgeVM: startWithBridgeVM,
                guestResolution: guestResolution, commandKeyMode: commandKeyMode,
                retinaEnabled: retinaEnabled, hardwareCursorEnabled: hardwareCursorEnabled)
        } catch {
            return result((error as? NativeRuntimeError)?.rawValue ?? "transportFailure")
        }
        // Never replay the mutation: after a lost response the owner may already have saved it.
        do {
            let outcome = try NativeRuntimeClientExchange.perform(rootURL: rootURL, identity: request.library,
                bytes: NativeRuntimeCodec.encode(request)) { data in
                let reply = try NativeRuntimeCodec.decode(NativeRuntimeSettingsResponse.self, from: data,
                                                         limit: NativeRuntimeCodec.maximumResponseBytes)
                guard reply.schema == operation.responseSchema, reply.requestID == request.requestID,
                      reply.vmID == request.vmID, NativeRuntimeCodec.validUUID(reply.appInstanceID),
                      reply.appInstanceID == request.appInstanceID || reply.outcome == .ownerChanged
                else { throw NativeRuntimeError.invalidMessage }
                return reply.outcome
            }
            switch outcome {
            case .saved: return result(changed: true)
            case .unchanged: return result()
            case .unconfirmed: return result(outcome.rawValue, changed: nil)
            default: return result(outcome.rawValue)
            }
        } catch { return result("unconfirmed", changed: nil) }
    }

    var text: String {
        guard let reason = unavailableReason else {
            if let startWithBridgeVM {
                let choice = startWithBridgeVM ? "on" : "off"
                let status = changed == true ? "saved" : "unchanged"
                return "\(NativeCLITextValue.escaped(vmID)): automatic start when BridgeVM opens is \(choice) (\(status)).\n"
            }
            if let hardwareCursorEnabled {
                let choice = hardwareCursorEnabled ? "on" : "off"
                let status = changed == true ? "saved" : "unchanged"
                return "\(NativeCLITextValue.escaped(vmID)): Use Mac pointer for Windows: \(choice) (\(status)).\n"
                    + "After Guest Tools updates the 2D display driver setting, restart Windows for it to take effect.\n"
            }
            let value: String
            if let networkEnabled { value = "networking \(networkEnabled ? "on" : "off")" }
            else if let durableDiskWritesEnabled { value = "durable disk writes \(durableDiskWritesEnabled ? "on" : "off")" }
            else if let retinaEnabled { value = "experimental Retina resolution \(retinaEnabled ? "on" : "off")" }
            else if let guestResolution { value = "startup resolution \(guestResolution)" }
            else if let commandKeyMode {
                value = commandKeyMode == "mac" ? "Command key: Mac shortcuts" : "Command key: Windows key"
            }
            else if let cpuCount, let memoryMiB { value = "\(cpuCount) CPUs, \(memoryMiB) MiB" }
            else { return "" }
            return "\(NativeCLITextValue.escaped(vmID)): \(value) for the next start (\(changed == true ? "saved" : "unchanged")).\n"
        }
        switch reason {
        case "hostResourceLimit":
            let choices = CreateVMMemoryOptions.current.choicesMiB.map(String.init).joined(separator: ", ")
            return "Keep the saved value or choose 1–\(NativeRuntimeSettingsRequest.cpuLimit) CPUs and memory in MiB from: \(choices).\n"
        case "configurationUnavailable": return "Check the VM ID and its saved settings in BridgeVM.\n"
        case "unsupportedTarget" where hardwareCursorEnabled != nil:
            return "Choose an installed BridgeVM Windows VM with the VirtIO display driver.\n"
        case "unsupportedTarget" where retinaEnabled != nil:
            return "Choose an installed BridgeVM Windows VM with the signed 2D display driver and 3D graphics off.\n"
        case "unsupportedTarget": return "Choose an installed Windows VM that uses the BridgeVM engine.\n"
        case "suspended" where startWithBridgeVM != nil:
            return "Windows is suspended. Change automatic startup in BridgeVM Settings, or hold Option when opening BridgeVM to skip it once.\n"
        case "suspended": return HvfSuspend.resumeFirst + "\n"
        case "mediaUnavailable": return "Reconnect the VM’s disk and check its boot settings.\n"
        case "configurationChanged": return "Refresh the library in BridgeVM and check the saved settings.\n"
        case "busy": return "Shut down Windows, close Settings and wait for other VM operations to finish.\n"
        case "pendingSetting" where commandKeyMode != nil || retinaEnabled != nil || hardwareCursorEnabled != nil:
            return "A change from the last run hasn’t been saved. Check this VM’s settings in BridgeVM.\n"
        case "pendingSetting": return "An automatic startup change hasn’t been saved. Check this VM’s settings in BridgeVM.\n"
        case "saveRefused": return "Couldn’t save these settings. Check disk space and whether the VM is in use.\n"
        case "unconfirmed": return "Couldn’t confirm the save. Check the VM’s settings before trying again.\n"
        default: return NativeCLIReason.sentence(reason, vmID: vmID, action: "saving settings for") + "\n"
        }
    }
}
