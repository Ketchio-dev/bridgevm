import Foundation
import Combine

/// Polled status of one library VM: rows, the dashboard and the library's
/// delete/duplicate/move guards read it. Starting, stopping and changing a
/// Windows VM go through its HvfEngineSession, never through this model.
@MainActor
final class ControlModel: ObservableObject {
    @Published var running = false
    @Published var statusNote = ""

    let config: VMConfig
    let backend: VMBackend
    var timer: Timer?
    var refreshGeneration: UInt64 = 0
    var tick = 0
    private var idleCheckDue = false
    /// Whether anyone can see the rows. No window yet counts as seen.
    var libraryVisible: () -> Bool = { ControlLibraryWindow.window?.occlusionState.contains(.visible) ?? true }

    init(config: VMConfig, backend: VMBackend? = nil, startsAutomatically: Bool = true) {
        self.config = config
        self.backend = backend ?? config.makeBackend()
        if startsAutomatically {
            refreshStatus()
            startPolling()
        }
    }

    deinit { timer?.invalidate() }
}

extension ControlModel {
    func startPolling() {
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollTick() }
        }
        timer?.tolerance = 0.3 // lets macOS fire it with other wake-ups
    }

    /// Running VMs refresh every 3s; idle VMs every ~12s. Idle VMs rarely change
    /// except via in-app actions, which refresh on their own — polling them
    /// hard just spins `pgrep` subprocesses and drains battery for nothing. While the
    /// library is closed, minimized or covered they wait until it is seen again.
    func pollTick() {
        tick &+= 1
        if tick % 4 == 0 { idleCheckDue = true }
        guard running || idleCheckDue && libraryVisible() else { return }
        idleCheckDue = false
        refreshStatus()
    }

    func refreshStatus() {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let backend = self.backend
        Task.detached {
            let running = backend.isRunning()
            await MainActor.run {
                guard self.refreshGeneration == generation else { return }
                self.applyRuntimeStatus(running: running)
            }
        }
    }

    /// Assigns only a change: each assignment republishes the model to the library rows and the dashboard.
    func applyRuntimeStatus(running: Bool) {
        guard self.running != running else { return }
        self.running = running
        statusNote = running ? "Running" : "VM exited"
    }
}
