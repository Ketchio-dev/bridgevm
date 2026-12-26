import SwiftUI

/// Settings › Display's experimental 3D: the per-VM "Use 3D graphics (experimental)" choice (vm.json
/// `experimental3DAllowed`, applied at the next start like the other per-VM settings), and the guest's
/// 3D driver. viogpudo and viogpu3d both bind the 1AF4:1050 device, so installing the 3D driver turns
/// 3D on from the next start, and removing it puts viogpudo back and turns 3D off. Windows prefers
/// viogpu3d (the newer driver date) wherever it is installed, so turning 3D off alone leaves the 2D
/// device on a driver that cannot start there, and Windows on its basic display.
struct HvfGraphics3DSetting: View {
    @ObservedObject var session: HvfEngineSession
    @State private var message: String?
    @State private var working: String?
    @State private var result: (text: String, ok: Bool)?

    static let explanation = "Experimental. Windows uses an open-source GPU driver, and some apps may draw incorrectly. Changes apply the next time you start this VM. After installing the 3D driver, choose Remove 3D Driver to go back to the standard display driver; turning this off alone leaves Windows with a basic display."
    static let linuxExplanation = "Experimental. Vulkan apps in Linux use your Mac’s GPU, if Linux has Mesa’s Vulkan drivers. OpenGL apps and the desktop may draw incorrectly. With this on, you can’t suspend the VM or take a snapshot while it runs. Changes apply the next time you start this VM."
    static let installHelp = "Windows downloads the open-source, Microsoft-signed GPU driver from GitHub (\(HvfDisplayDriverInstall.Driver.viogpu3d.size)), checks that it’s the expected file, and installs it."
    static let removeHelp = "Windows removes the 3D driver and goes back to the standard display driver."

    /// Shown where this copy of BridgeVM can run 3D, and wherever 3D is on, so that it can be turned off.
    static func isShown(_ session: HvfEngineSession) -> Bool {
        session.config.virtioGpu3d || HvfGraphics3DStack.available(repoRoot: session.repoRoot)
    }

    var body: some View {
        if Self.isShown(session) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Use 3D graphics (experimental)", isOn: Binding(get: { session.config.virtioGpu3d }, set: update))
                    .accessibilityIdentifier("bridgevm.runtime.experimental-3d")
                    .disabled(!session.canChange(.machine))
                Text(session.isLinuxGuest ? Self.linuxExplanation : Self.explanation).font(.caption).foregroundStyle(.secondary)
                if !session.isLinuxGuest { driver }
            }
            .settingAlert("3D graphics", $message)
        }
    }

    @ViewBuilder private var driver: some View {
        HStack {
            Button("Install 3D Driver", action: install)
                .accessibilityIdentifier("bridgevm.runtime.3d-driver.install")
                .help(Self.installHelp)
            Button("Remove 3D Driver", action: remove)
                .accessibilityIdentifier("bridgevm.runtime.3d-driver.remove")
                .help(Self.removeHelp)
        }
        .disabled(working != nil || HvfDisplayDriverInstall.unavailableReason(session) != nil)
        Text(Self.installHelp).font(.caption).foregroundStyle(.secondary)
        if let working {
            Text(working).font(.caption).foregroundStyle(.secondary)
        } else if let result {
            Text(result.text).font(.caption).foregroundColor(result.ok ? .green : .orange).textSelection(.enabled)
        } else if let reason = HvfDisplayDriverInstall.unavailableReason(session) {
            Text(reason).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func update(_ enabled: Bool) {
        message = session.applyExperimental3DToggle(enabled).message
    }

    private func install() {
        let session = session, driver = HvfDisplayDriverInstall.Driver.viogpu3d
        working = "Windows is downloading and installing the 3D driver (\(driver.size)). You can keep using the VM."
        result = nil
        HvfDisplayDriverInstall.start(driver, session: session, runner: { await HvfDisplayDriverInstall.runInGuest($0, session: session, timeout: $1) },
                                      hardwareCursor: false, clock: { session.guestNow() },
                                      onInstalled: { _ in HvfDisplayDriverFlag.record3D(true, session) }) { outcome in
            working = nil
            let next = outcome.takesEffect && session.persistsLibraryPreferences
                ? " 3D graphics turns on the next time you start this VM." : ""
            result = (outcome.message + next, outcome.takesEffect)
        }
    }

    private func remove() {
        let session = session
        working = "Windows is removing the 3D driver."
        result = nil
        Task { @MainActor in
            let outcome = await HvfGraphics3DDriverRemoval.run(session)
            working = nil
            result = (outcome.message, outcome.confirmed)
        }
    }
}

extension HvfEngineSession {
    /// What the toggle shows afterwards, vm.json's value for a library VM, plus any refusal. Both
    /// choices are saved (`false`, as new VMs have it), so a VM made before stays as it was until changed.
    func applyExperimental3DToggle(_ enabled: Bool,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (isOn: Bool, message: String?) {
        guard persistsLibraryPreferences else {
            config.virtioGpu3d = enabled
            return (enabled, nil)
        }
        let previous = config.libraryContext?.config.experimental3DAllowed
        let message = saveLibraryPreference("3D graphics", machine: true, publish: publish) {
            $0.experimental3DAllowed = enabled
            $0.waitingDisplayDriver?.use3D = nil
        }
        // A write that couldn't be confirmed is in vm.json too; a refused one changed nothing.
        if message == nil || config.libraryContext?.config.experimental3DAllowed != previous {
            HvfDisplayDriverFlag.drop3D(self)
        }
        return (config.virtioGpu3d, message)
    }

    /// A missing stack, failed renderer, or Vulkan-only run despite requesting Direct3D.
    var graphics3DNotice: String? {
        guard config.virtioGpu3d, let controller = ownedController,
              graphics3DNoticeDismissedRun != controller.identity.token else { return nil }
        if !controller.config.virtioGpu3d { return HvfGraphics3DStack.unavailableNotice }
        switch graphics3DStatus {
        case .requested, .d3d11Advertised: return nil
        case .vulkanOnly:
            return "BridgeVM offered Vulkan but not Direct3D 11; shut down Windows and start the VM again to retry Direct3D 11 forwarding."
        case .standard: return HvfGraphics3DStack.fallbackNotice
        }
    }
}

/// Remove 3D Driver: one agent command (Windows PowerShell 5.1, ASCII) that deletes every driver
/// package whose INF adds the viogpu3d service (`pnputil /delete-driver oemNN.inf /uninstall /force`;
/// INFs are matched by content, which no Windows language changes), stops and deletes the vgpusrv
/// service that INF adds, then installs viogpudo again from the driver store, or lets Windows pick
/// the basic display when viogpudo was never installed. Prints one `BVDRIVER result=<removed|absent|failed>`.
enum HvfGraphics3DDriverRemoval {
    enum Outcome: Equatable {
        case removed, absent, failed, unconfirmed

        var confirmed: Bool { self == .removed || self == .absent }

        var message: String {
            switch self {
            case .removed: return "Removed the 3D driver. Windows uses the standard display from the next start."
            case .absent: return "Windows doesn’t have the 3D driver. It uses the standard display from the next start."
            case .failed: return "Couldn’t remove the 3D driver. Choose Remove 3D Driver again when Windows is idle."
            case .unconfirmed: return "BridgeVM couldn’t confirm whether the 3D driver was removed. Check the display adapter in Device Manager when Windows reconnects."
            }
        }
    }

    static let script = #"""
        $ErrorActionPreference = 'Stop'
        function Format-Result([string]$Result, [string]$Detail) { 'BVDRIVER result=' + $Result + ' detail=' + (($Detail -replace '\s+', ' ').Trim()) }
        try {
          $packages = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'INF') -Filter 'oem*.inf' | Where-Object { [IO.File]::ReadAllText($_.FullName) -match '(?im)^\s*AddService\s*=\s*\#(HvfDisplayDriverInstall.Driver.viogpu3d.service)\s*,' })
          if ($packages.Count -eq 0) { Format-Result 'absent' 'no \#(HvfDisplayDriverInstall.Driver.viogpu3d.service) driver package'; exit }
          Stop-Service -Name vgpusrv -Force -ErrorAction SilentlyContinue
          foreach ($package in $packages) {
            $output = & pnputil.exe /delete-driver $package.Name /uninstall /force | Out-String
            if (@(0, 3010) -notcontains $LASTEXITCODE) { throw ('pnputil /delete-driver ' + $package.Name + ' exit ' + $LASTEXITCODE + ': ' + $output) }
          }
          if (Get-Service -Name vgpusrv -ErrorAction SilentlyContinue) { & sc.exe delete vgpusrv | Out-Null }
          $store = @(Get-ChildItem -Path (Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository\\#(HvfDisplayDriverInstall.Driver.viogpudo.inf)_*') -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
          if ($store.Count -gt 0) {
            $output = & pnputil.exe /add-driver (Join-Path $store[0].FullName '\#(HvfDisplayDriverInstall.Driver.viogpudo.inf)') /install | Out-String
            $detail = 'viogpudo pnputil exit ' + $LASTEXITCODE
          } else {
            $output = & pnputil.exe /scan-devices | Out-String
            $detail = 'no viogpudo in the driver store'
          }
          Format-Result 'removed' ((@($packages | ForEach-Object { $_.Name }) -join ',') + '; ' + $detail)
        } catch { Format-Result 'failed' $_.Exception.Message }
        """#

    static let command = HvfDisplayDriverInstall.encodedPowerShell(script)

    /// Only a confirmed removal or absence turns off 3D graphics at the next start.
    @MainActor static func run(_ session: HvfEngineSession, runner: HvfDisplayDriverInstall.Runner? = nil) async -> Outcome {
        guard !Task.isCancelled, HvfDisplayDriverInstall.unavailableReason(session) == nil else { return .unconfirmed }
        let boot = session.guestBoot
        let send = runner ?? { await HvfDisplayDriverInstall.runInGuest($0, session: session, timeout: $1) }
        let reply = await send(command, 180)
        // A buffered result can arrive after the service disconnects, even on the same boot.
        guard !Task.isCancelled, session.guestBoot == boot, HvfDisplayDriverInstall.unavailableReason(session) == nil,
              reply.code != -1 else { return .unconfirmed }
        let outcome = Self.outcome(output: reply.output)
        if outcome.confirmed { HvfDisplayDriverFlag.record3D(false, session) }
        return outcome
    }

    static func outcome(output: String) -> Outcome {
        let line = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("BVDRIVER result=") } ?? ""
        let status = line.dropFirst("BVDRIVER result=".count).prefix { !$0.isWhitespace }
        switch status {
        case "removed": return .removed
        case "absent": return .absent
        default:
            NSLog("3D driver removal failed in Windows: %@", line.isEmpty ? String(output.suffix(300)) : line)
            return .failed
        }
    }
}
