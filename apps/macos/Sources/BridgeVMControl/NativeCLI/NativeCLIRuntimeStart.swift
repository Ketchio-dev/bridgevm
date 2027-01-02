import Foundation

struct NativeCLIRuntimeStart: Encodable {
    let schema = "bridgevm.app-start.v2"
    let scope = "app-owned-runtime-start"
    let vmID: String
    let libraryPath: String
    let appInstanceID: String?
    let operationID: String
    let started: Bool
    let observation: NativeRuntimeStartObservation?
    let unavailableReason: String?

    /// Sends only the VM ID; the app starts that VM's current saved configuration.
    static func run(rootURL: URL, id: String) -> Self {
        let operationID = UUID()
        var libraryPath = rootURL.path, appInstanceID: String?
        var observation: NativeRuntimeStartObservation?, failure: String?
        do {
            let target = try NativeCLITarget(rootURL: rootURL, id: id)
            libraryPath = target.library.identity.canonicalPath
            let app = try target.status().appInstanceID
            appInstanceID = app
            (observation, failure) = NativeCLIWaiter.wait(seconds: 30, query: {
                try NativeRuntimeClient.query(library: target.library, .start(vmID: id, operationID: operationID, appInstanceID: app))
            }, ended: { observation in
                switch observation.phase {
                case .preparing, .awaitingStartup: return nil
                case .started: return .success(())
                case .failed: return .failure(.init(reason: observation.failure ?? "startupFailed"))
                }
            })
        } catch { failure = NativeCLITarget.reason(error) }
        return Self(vmID: id, libraryPath: libraryPath, appInstanceID: appInstanceID, operationID: operationID.uuidString,
                    started: failure == nil, observation: observation, unavailableReason: failure)
    }
}

/// Text names the result in plain words; run tokens, PIDs, operation IDs and the scope stay in --json.
extension NativeCLIRuntimeStart {
    var text: String {
        // Started means the VM is running, not that the guest has finished booting.
        var lines = [started ? "Started \(vmID). The guest OS may still be starting up."
                             : "Couldn’t confirm that \(vmID) started."]
        if !started, let status = observation?.phase.cliStatus { lines.append("Status: \(status)") }
        if let unavailableReason {
            lines.append(NativeCLIReason.sentence(unavailableReason, vmID: vmID, action: "starting", libraryPath: libraryPath))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension NativeRuntimeStartObservation.Phase {
    /// Where an unfinished start got to; a finished one is named by the result line.
    var cliStatus: String? {
        switch self {
        case .preparing: return "Preparing"
        case .awaitingStartup: return "Starting"
        case .started, .failed: return nil
        }
    }
}

/// Repeats a start or a stop until it ends. The app does each only once.
enum NativeCLIWaiter {
    struct Failure: Error { let reason: String }

    /// The last observation, and why the wait failed.
    static func wait<Observation>(seconds: TimeInterval,
                                  now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                  pause: () -> Void = { Thread.sleep(forTimeInterval: 0.1) },
                                  query: () throws -> NativeRuntimeReply<Observation>,
                                  ended: (Observation) -> Result<Void, Failure>?) -> (Observation?, String?) {
        let deadline = now() + seconds
        var last: Observation?
        while now() < deadline {
            do {
                let reply = try query()
                guard let observation = reply.observation else { return (last, reply.reason ?? "refused") }
                guard now() < deadline else { break }
                last = observation
                switch ended(observation) {
                case .success?: return (observation, nil)
                case let .failure(failure)?: return (observation, failure.reason)
                case nil: break
                }
            } catch NativeRuntimeError.timedOut, NativeRuntimeError.transportFailure {
                // The app was busy: ask again.
            } catch { return (last, NativeCLITarget.reason(error)) }
            pause()
        }
        return (last, "deadlineExceeded")
    }
}
