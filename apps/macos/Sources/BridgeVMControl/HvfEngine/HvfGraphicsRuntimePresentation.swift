import Foundation

enum HvfGraphicsRuntimePresentation: Equatable {
    case nextLaunchBasic
    case nextLaunchExperimental
    case runningBasic
    case runningExperimental
    case runningUnverified

    /// `ownedRun3D` is the graphics of the run this app started, nil when the running Windows is
    /// another process's (attached, external): its mode is then unknown, whatever is saved.
    static func classify(running: Bool, ownedRun3D: Bool?, saved3D: Bool?) -> Self {
        guard running else {
            return saved3D == true ? .nextLaunchExperimental : .nextLaunchBasic
        }
        guard let ownedRun3D else { return .runningUnverified }
        return ownedRun3D ? .runningExperimental : .runningBasic
    }

    /// The dashboard line under the VM's state. The standard display (3D off) is every VM's default
    /// and gets no line; experimental 3D and an unknown mode are called out.
    var label: String? {
        switch self {
        case .nextLaunchBasic, .runningBasic: return nil
        case .nextLaunchExperimental: return "Experimental 3D from the next start"
        case .runningExperimental: return "Experimental 3D"
        case .runningUnverified: return "Graphics mode unknown"
        }
    }
}

extension HvfEngineSession {
    /// Whether the Windows this app started, and that is still running, has experimental 3D: asked for,
    /// and the VMM did not fall back to the standard display.
    var ownedRunExperimental3D: Bool? {
        guard let controller = ownedController, controller.process.isRunning else { return nil }
        return controller.config.virtioGpu3d && !graphics3DFellBack
    }
}
