import SwiftUI

struct HvfWindowsInstallStatusCard: View {
    @ObservedObject var session: HvfWindowsInstallSession
    var installerForNewVM: URL? = nil
    @Environment(\.libraryWindowPresentation) private var presentation

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if session.isRunning {
                    // The stage beside it says what is running.
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Text(installerForNewVM == nil ? session.stage.label : "Windows setup drivers required").font(.headline)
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
            HvfKeepAwakeNotice(power: session.sleepPrevention, runtime: session.sleepPreventionID)
            if case let .failed(message) = session.stage {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).accessibilityHidden(true)
                    Text(message).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("bridgevm.windows.install.failure")
                }
                .font(.callout)
            }
            if let installerForNewVM {
                Text("This VM was created without setup drivers. Create a new VM with this ISO, then choose Download Drivers or select your signed Arm64 driver folder and SHA-256 manifest.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                newVM(installer: installerForNewVM)
            } else if case let .failed(failure) = session.stage, let replacement = session.replacement {
                HStack(spacing: 16) {
                    if !HvfWindowsInstallSession.retryIsUseless(failure) { controls.controlSize(.large) }
                    newVM(installer: replacement == .drivers ? URL(fileURLWithPath: session.plan.request.isoPath) : nil)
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

    @ViewBuilder private var controls: some View {
        if session.isRunning {
            Button(session.stage == .cancelling ? "Canceling…" : "Cancel") { session.cancel() }
                .disabled(!session.canCancel)
                .accessibilityIdentifier("bridgevm.windows.install.cancel")
        } else if session.stage != .done {
            Button(session.stage.primaryActionTitle) { _ = session.start() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("bridgevm.install.start")
        }
    }

    private func newVM(installer: URL?) -> some View {
        Button("New VM…") { presentation?.wrappedValue.newVM(file: installer) }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("bridgevm.windows.install.new-vm")
    }
}
