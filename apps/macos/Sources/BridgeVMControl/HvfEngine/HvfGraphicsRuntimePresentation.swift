import Foundation

/// Renderer startup, not a claim that Windows or a particular app uses the GPU.
enum HvfGraphics3DStatus {
    case requested, d3d11Advertised, vulkanOnly, standard

    /// The final capsets describe what the VM offers, not whether DXMT loaded.
    /// Later log traffic can't promote a fallback; only a recreated VMM tries again.
    func reported(_ line: String) -> Self? {
        if line.hasPrefix(HvfGraphics3DStack.fallbackPrefix) { return .standard }
        guard self == .requested else { return nil }
        switch line.trimmingCharacters(in: .newlines) {
        case "virtio-gpu: D3D11 forwarding advertised": return .d3d11Advertised
        case "virtio-gpu: D3D11 forwarding not advertised; Vulkan only": return .vulkanOnly
        default: return nil
        }
    }
}

enum HvfGraphicsRuntimePresentation: Equatable {
    case nextLaunchBasic
    case nextLaunchExperimental
    case running(HvfGraphics3DStatus)
    case runningUnverified

    /// Another process's run is unknown whatever is saved.
    static func classify(running: Bool, ownedRun: HvfGraphics3DStatus?, saved3D: Bool?) -> Self {
        // The owned process can already be running while the library's observation is stale.
        if let ownedRun { return .running(ownedRun) }
        if running { return .runningUnverified }
        return saved3D == true ? .nextLaunchExperimental : .nextLaunchBasic
    }

    var label: String? {
        switch self {
        case .nextLaunchBasic, .running(.standard): return nil
        case .nextLaunchExperimental: return "Experimental 3D from the next start"
        case .running(.requested): return "Experimental 3D requested"
        case .running(.d3d11Advertised): return "Experimental 3D · Direct3D 11 forwarding offered to Windows"
        case .running(.vulkanOnly): return "Experimental 3D · Only Vulkan offered to Windows"
        case .runningUnverified: return "Graphics mode unknown"
        }
    }
}

extension HvfEngineSession {
    var ownedRunGraphics: HvfGraphics3DStatus? {
        guard let controller = ownedController, controller.process.isRunning else { return nil }
        return controller.config.virtioGpu3d ? graphics3DStatus : .standard
    }
}
