import Foundation
extension LibraryModel {
    /// Reads existing handles only, including removed registrations retained for control.
    func runtimeObservations(slug: String, requestedConfigurationIdentity: String?) throws
        -> [NativeRuntimeSessionObservation] {
        let records = runtimeRecords(slug: slug)
        return try records.map { record in
            let accepted = try record.sourceConfig.map { try NativeRuntimeConfigurationIdentity.digest(config: $0) }
            // This app's own run says what it started with: without the 3D stack a 3D VM starts in 2D.
            let run = record.session.ownedRunGraphics
            let threeD = run.map { $0 != .standard } ?? record.sourceConfig.map { $0.experimental3DAllowed == true }
            let graphics = threeD.map { $0 ? NativeRuntimeSessionObservation.GraphicsMode.experimental3D : .basic3DOff }
            let match: NativeRuntimeSessionObservation.ConfigurationMatch
            if let accepted, let requestedConfigurationIdentity {
                match = accepted == requestedConfigurationIdentity ? .same : .different
            } else { match = .unknown }
            let session = record.session
            var status = session.runtimeObservation().nativeStatus(acceptedDigest: accepted, match: match, acceptedGraphics: graphics)
            if status.graphicsMode == .experimental3D {
                switch run {
                case .d3d11Advertised: status.d3d11ForwardingAdvertised = true
                case .vulkanOnly: status.d3d11ForwardingAdvertised = false
                default: break
                }
            }
            if session.hasPendingRuntimeStart { status.pendingStart = true }
            // Advanced Controls can override these for the whole run, including between helpers.
            // Compare the frozen launch, not today's editor values or a new read of vm.json.
            if status.canReportAutomationPaths, !session.hasRetainedAttachment, let source = record.sourceConfig,
               let controller = session.ownedController, controller.identity == session.ownedProcessIdentity,
               controller.process === session.process, controller.runnerExit == nil, controller.process.isRunning,
               controller.process.processIdentifier == controller.identity.processID {
                let paths = HvfWindowsBackend(source, libraryRoot: rootURL), launch = controller.config
                let evidence = paths.evidenceDir
                status.standardAutomationPaths = (launch.evidenceDir == evidence || launch.evidenceDir == evidence + "/")
                    && launch.ctlFilePath == paths.ctlFilePath && launch.targetDiskPath == paths.targetDiskPath
                    && launch.uefiVarsPath == paths.uefiVarsPath
            }
            if status.canReportHelperStartup, !session.hasRetainedAttachment,
               let controller = session.ownedController, controller.identity == session.ownedProcessIdentity,
               controller.process === session.process,
               controller.activeHelperGeneration == session.helperLogGeneration {
                if controller.liveHelperGeneration != nil { status.guestBoot = session.guestBoot }
                status.virtioGPUDevicePresent = session.deviceShape.virtioGPUDevicePresent
                if !session.isLinuxGuest, !session.driveDisconnected, status.connectionState == "connected" {
                    status.lastReportedGuestToolsID = session.guestToolsID
                }
                let notice = session.audioNotice
                if !controller.config.audioEnabled { status.audioOutputStartup = .notRequested }
                else if notice.soundOff { status.audioOutputStartup = .failed }
                else { status.audioOutputStartup = notice.outputStarted ? .started : .requested }
                if status.audioOutputStartup == .started, notice.soundNotMoved {
                    status.audioOutputReplacementFailed = true
                }
            }
            if status.ownership == .owned || status.ownership == .attachedObservation {
                if session.driveDisconnected {
                    status.driveDisconnected = true
                    status.guestServiceStarted = false
                } else if session.isLinuxGuest {
                    status.guestServiceStarted = session.linuxAgentReady && !session.guestAsleep
                    if session.guestAsleep, status.canReportPause { status.guestAsleep = true }
                } else {
                    status.guestServiceStarted = session.serviceStarted
                }
            }
            // Skip disconnected drives before checking failures: that path can query Process.isRunning.
            if status.canReportPause, session.pause.holdsInput, !session.driveDisconnected,
               !session.hasPendingRuntimeMutation, session.runtimeFailureText == nil {
                status.paused = true
                if session.pause == .suspending { status.suspending = true }
            }
            return status
        }
    }
}
private extension HvfRuntimeObservation {
    func nativeStatus(acceptedDigest: String?, match: NativeRuntimeSessionObservation.ConfigurationMatch, acceptedGraphics: NativeRuntimeSessionObservation.GraphicsMode?)
        -> NativeRuntimeSessionObservation {
        let ownership: NativeRuntimeSessionObservation.Ownership
        if ownedProcessIdentity != nil { ownership = .owned }
        else if hasRetainedAttachment { ownership = .attachedObservation }
        else if lastOwnedExit != nil { ownership = .ownedExitObserved }
        else { ownership = .notObserved }
        let state: String
        switch connectionState {
        case .stopped: state = "stopped"
        case .booting: state = "booting"
        case .connected: state = "connected"
        case .stopping: state = "stopping"
        case .timedOut: state = "timedOut"
        }
        let exit = lastOwnedExit.map(NativeRuntimeExitObservation.init)
        let graphics: NativeRuntimeSessionObservation.GraphicsMode? = ownership == .owned ? acceptedGraphics : (ownership == .attachedObservation ? .unverified : nil)
        return NativeRuntimeSessionObservation(ownership: ownership,
            connectionState: ownership == .notObserved ? nil : state,
            acceptedConfigurationDigest: acceptedDigest, configurationMatch: match,
            ownedProcess: ownedProcessIdentity.map(NativeRuntimeProcessObservation.init), lastOwnedExit: exit, graphicsMode: graphics)
    }
}

/// Values already retained by the session, not a new liveness or guest-health check.
struct HvfRuntimeObservation: Equatable {
    let connectionState: HvfConnectionState
    let ownedProcessIdentity: HvfOwnedRuntimeIdentity?
    let lastOwnedExit: HvfOwnedRuntimeExit?
    let hasRetainedAttachment: Bool
}

extension HvfEngineSession {
    func runtimeObservation() -> HvfRuntimeObservation {
        HvfRuntimeObservation(connectionState: connectionState,
            ownedProcessIdentity: ownedProcessIdentity, lastOwnedExit: lastOwnedExit,
            hasRetainedAttachment: hasRetainedAttachment)
    }
}
