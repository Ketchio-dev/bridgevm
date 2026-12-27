import AVFoundation

/// macOS's answer to this app's microphone access, as the setting needs it.
enum HvfMicrophoneStatus: Equatable {
    case authorized, undetermined, denied
}

/// macOS's microphone permission for this app, behind a protocol so that no test
/// reaches it: only the user turning the setting on, or starting a VM with it on, may make macOS ask.
protocol HvfMicrophonePermission {
    var status: HvfMicrophoneStatus { get }
    /// Lets macOS ask the user; `completion` runs on the main actor.
    func requestAccess(_ completion: @escaping @MainActor (Bool) -> Void)
}

struct HvfSystemMicrophonePermission: HvfMicrophonePermission {
    var status: HvfMicrophoneStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .notDetermined: return .undetermined
        default: return .denied // denied or restricted
        }
    }

    func requestAccess(_ completion: @escaping @MainActor (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in completion(granted) }
        }
    }
}

/// Why a VM whose microphone setting is on still records silence. The VM starts either way.
enum HvfMicrophoneNotice {
    static let denied = "Windows has no microphone because macOS denied access. Allow BridgeVM in System Settings > Privacy & Security > Microphone, then shut down the VM if it’s running and start it again."
    static let undetermined = "Windows has no microphone yet. macOS asks for access the next time you start this VM from BridgeVM."
    static let restart = "macOS now allows the microphone. Shut down the VM and start it again so Windows gets it."

    /// `runHasMicrophone`: what the current run started with (nil while no run of this app's is going). Windows'
    /// microphone is fixed at the start, so the notice follows that, not a permission changed since.
    static func text(_ status: HvfMicrophoneStatus, runHasMicrophone: Bool?) -> String? {
        switch runHasMicrophone {
        case true?: return nil
        case false? where status == .authorized: return restart
        default: return text(status)
        }
    }

    static func text(_ status: HvfMicrophoneStatus) -> String? {
        switch status {
        case .authorized: return nil
        case .denied: return denied
        case .undetermined: return undetermined
        }
    }
}

extension HvfEngineSession {
    /// While the VM's microphone setting is on but macOS has not allowed access.
    func microphoneNotice(_ permission: any HvfMicrophonePermission = HvfSystemMicrophonePermission()) -> String? {
        guard config.microphoneEnabled,
              let notice = HvfMicrophoneNotice.text(permission.status, runHasMicrophone: ownedController?.microphone) else { return nil }
        return config.rollback && ownedController?.microphone == false ? notice + " " + HvfRollback.shutdownWarning : notice
    }
}
