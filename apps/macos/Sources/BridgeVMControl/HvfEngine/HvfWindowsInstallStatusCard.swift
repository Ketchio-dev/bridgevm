import SwiftUI

struct HvfWindowsInstallStatusCard: View {
    @ObservedObject var session: HvfWindowsInstallSession
    let config: VMConfig
    @Environment(\.libraryWindowPresentation) private var presentation

    // v0.1.2 create-windows without --fetch-drivers saved the ISO but no setup drivers.
    private var installerWithoutDrivers: Bool {
        guard session.stage == .idle else { return false }
        let files = session.plan.files, fm = FileManager.default
        guard session.plan.request.isoPath == files.iso.path,
              !fm.fileExists(atPath: files.earlierTransaction.path),
              !fm.fileExists(atPath: files.drivers.path), !fm.fileExists(atPath: files.driverManifest.path),
              VMLibrary.isReadableRegularFile(files.iso.path) else { return false }
        return true
    }

    /// Why Start Installation begins again. Each attempt creates the evidence folder, and it outlives the
    /// media a cancelled or failed one drops; a VM that never reached setup has neither folder.
    private var restartNotice: String? {
        let files = session.plan.files, fm = FileManager.default
        guard session.stage == .idle, !files.isInterrupted, !installerWithoutDrivers else { return nil }
        if fm.fileExists(atPath: files.earlierTransaction.path) {
            return "Windows setup was interrupted in an earlier version of BridgeVM. Choosing Start Installation starts setup over."
        }
        return fm.fileExists(atPath: files.evidence.path)
            ? "An earlier Windows setup didn’t finish. Choosing Start Installation starts setup over." : nil
    }

    var body: some View {
        let needsSave = session.stage == .idle && session.plan.files.isInterrupted
        let driverlessInstaller = !needsSave && installerWithoutDrivers
        let stageLabel = needsSave ? "Windows is installed" : session.stage.label
        let controls = installControls(needsSave ? HvfWindowsInstallStage.finishSaving : session.stage.primaryActionTitle)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if session.isRunning {
                    // The stage beside it says what is running.
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Text(driverlessInstaller ? "Windows setup drivers required" : stageLabel).font(.headline)
                    .accessibilityIdentifier("bridgevm.windows.install.stage")
                Spacer(minLength: 4)
                if let startedAt = session.startedAt, session.isRunning {
                    HStack(spacing: 4) {
                        Image(systemName: "clock").accessibilityHidden(true)
                        Text(startedAt, style: .timer).monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Elapsed time")
                    .accessibilityValue(Text(startedAt, style: .timer))
                }
            }
            if let current = session.stage.installationStep {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(HvfWindowsInstallStage.steps.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 5) {
                            Capsule().fill(index <= current ? Color.accentColor : Color.secondary.opacity(0.25))
                                .frame(height: 4)
                            Text(HvfWindowsInstallStage.steps[index])
                                .font(.caption).fontWeight(index == current ? .semibold : .regular)
                                .foregroundStyle(index == current ? .primary : .secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Step \(current + 1) of \(HvfWindowsInstallStage.steps.count)")
                .accessibilityValue(HvfWindowsInstallStage.steps[current])
            }
            if session.stage == .preparingSource, let activity = session.sourceActivity {
                Text(activity)
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("bridgevm.windows.install.source-activity")
            }
            HvfKeepAwakeNotice(power: session.sleepPrevention, runtime: session.id)
            if case let .failed(message) = session.stage {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).accessibilityHidden(true)
                    Text(message).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("bridgevm.windows.install.failure")
                }
                .font(.callout)
            } else if session.stage == .cancelled {
                Text(session.plan.files.isInterrupted
                     ? "Windows is installed. Choose Try Again to finish saving the VM."
                     : "Choose Try Again to start Setup over.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let restartNotice {
                Text(restartNotice)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if driverlessInstaller {
                Text("This VM has no setup drivers. Choose New VM to reuse this ISO and let BridgeVM download the drivers.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                newVM(reuseISO: true)
            } else if case let .failed(failure) = session.stage, let replacement = session.replacement {
                HStack(spacing: 16) {
                    if !HvfWindowsInstallSession.retryIsUseless(failure) { controls.controlSize(.large) }
                    newVM(reuseISO: replacement == .drivers)
                    if replacement == .installer {
                        Link("Download from Microsoft", destination: CreateWindowsInstallFields.windowsISODownload)
                    }
                }
            } else {
                controls.controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .modifier(LibraryCardSurface())
    }

    @ViewBuilder private func installControls(_ actionTitle: String) -> some View {
        if session.isRunning {
            Button(session.stage == .cancelling ? "Canceling…" : "Cancel") { session.cancel() }
                .disabled(!session.canCancel)
                .accessibilityIdentifier("bridgevm.windows.install.cancel")
        } else if session.stage != .done {
            Button(actionTitle) { _ = session.start() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("bridgevm.install.start")
        }
    }

    private func newVM(reuseISO: Bool) -> some View {
        Button("New VM…") { presentation?.wrappedValue.replaceWindowsSetup(config, installer: session.plan.request, reuseISO: reuseISO) }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("bridgevm.windows.install.new-vm")
    }
}
