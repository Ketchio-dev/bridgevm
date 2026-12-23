import Foundation

struct NativeCLISetResources: Encodable {
    let schema = "bridgevm.app-set-resources.v1"
    let scope = "saved-configuration"
    let vmID: String
    /// Requested values; only complete confirms them. Omitted changed means the reply was inconclusive.
    let cpuCount, memoryMiB: Int
    let complete: Bool
    let changed: Bool?
    let unavailableReason: String?

    var exitStatus: Int32 { complete ? 0 : (unavailableReason == "hostResourceLimit" ? 2 : 1) }

    static func run(rootURL: URL, id: String, cpuCount: Int, memoryMiB: Int) -> Self {
        func result(_ reason: String? = nil, changed: Bool? = false) -> Self {
            Self(vmID: id.precomposedStringWithCanonicalMapping, cpuCount: cpuCount, memoryMiB: memoryMiB,
                 complete: reason == nil, changed: changed, unavailableReason: reason)
        }
        guard NativeRuntimeResourcesRequest.supported(cpuCount: cpuCount, memoryMiB: memoryMiB) else {
            return result("hostResourceLimit")
        }
        let request: NativeRuntimeResourcesRequest
        do {
            let library = try NativeRuntimeLibraryHandle.open(rootURL: rootURL, create: false)
            let saved = NativeCLIStatusConfiguration.read(library: library, id: id)
            guard let digest = saved.digest else { return result("configurationUnavailable") }
            let status = try NativeRuntimeClient.query(rootURL: rootURL, request: .init(
                schema: NativeRuntimeCodec.requestSchema, operation: "status", requestID: UUID().uuidString,
                library: library.identity, vmID: id, savedConfiguration: saved))
            request = .init(schema: NativeRuntimeResourcesRequest.schemaID, requestID: UUID().uuidString,
                library: library.identity, appInstanceID: status.appInstanceID, vmID: id, savedDigest: digest,
                cpuCount: cpuCount, memoryMiB: memoryMiB)
        } catch {
            return result((error as? NativeRuntimeError)?.rawValue ?? "transportFailure")
        }
        // Never replay the mutation: after a lost response the owner may already have saved it.
        do {
            let outcome = try NativeRuntimeClientExchange.perform(rootURL: rootURL, identity: request.library,
                bytes: NativeRuntimeCodec.encode(request)) { data in
                let reply = try NativeRuntimeCodec.decode(NativeRuntimeResourcesResponse.self, from: data,
                                                         limit: NativeRuntimeCodec.maximumResponseBytes)
                guard reply.schema == NativeRuntimeResourcesResponse.schemaID, reply.requestID == request.requestID,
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
            return "\(vmID): \(cpuCount) CPUs, \(memoryMiB) MiB for the next start (\(changed == true ? "saved" : "unchanged")).\n"
        }
        switch reason {
        case "hostResourceLimit":
            let choices = CreateVMMemoryOptions.current.choicesMiB.map(String.init).joined(separator: ", ")
            return "Use the CPU count offered by Create on this Mac and choose memory in MiB from: \(choices).\n"
        case "configurationUnavailable": return "Check the VM ID and its saved settings in BridgeVM.\n"
        case "unsupportedTarget": return "Choose an installed Windows VM that uses the BridgeVM engine.\n"
        case "suspended": return HvfSuspend.resumeFirst + "\n"
        case "mediaUnavailable": return "Reconnect the VM’s disk and check its boot settings.\n"
        case "configurationChanged": return "Refresh the library in BridgeVM and check the saved settings.\n"
        case "busy", "saveRefused": return "Shut down Windows, close Settings and check the VM in BridgeVM.\n"
        case "unconfirmed": return "Couldn’t confirm the save. Check the VM’s settings before trying again.\n"
        default: return NativeCLIReason.sentence(reason, vmID: vmID, action: "saving settings for") + "\n"
        }
    }
}
