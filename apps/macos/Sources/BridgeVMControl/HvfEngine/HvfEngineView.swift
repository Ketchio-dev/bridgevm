import SwiftUI
#if canImport(AppKit)
import AppKit
import UniformTypeIdentifiers
#endif
struct HvfEngineView: View {
    @ObservedObject private(set) var session: HvfEngineSession
    @StateObject private var readiness = HvfRuntimeReadinessModel()
    @State private var startRefusal: String?
    @State private var showingSettings = false
    @State private var targetDiskPath = ""
    @State private var uefiVarsPath = ""
    @State private var watchdogEnabled = false
    @State private var watchdogMs = 900_000
    @State private var nvmeBufferedIO = false
    @State var vtpmRecoveryCode = ""
    @State var vtpmRecoveryPackagePath = ""
    @State var vtpmRecoveryCodeInput = ""
    @State var vtpmLifecycleMessage: String?
    @State var vtpmLifecycleError: String?
    @State var confirmVTPMRestore = false
    @State var confirmVTPMReset = false
    @State var vtpmMutationReservation: HvfRuntimeMutationReservation?
    init(session: HvfEngineSession) {
        _session = ObservedObject(wrappedValue: session)
    }
    var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Keys and commands reach only a running Windows.
                if session.connectionState != .stopped { keyboardCard }
                HvfRuntimeStatusCard(session: session, stateText: stateText,
                    stateIdentifier: HvfRuntimeAccessibilityState.identifier(pending: session.runtimePendingWorkText != nil,
                                                                             connection: session.connectionState))
                eventFeedCard
                if session.config.vtpmStateDir != nil { vtpmLifecycleCard }
                startOptionsCard
            }
            .padding(20)
        }
    }

    var body: some View {
        content
        .navigationTitle("Advanced Controls")
        .focusedSceneValue(\.hvfVMSettings, { showingSettings = true })
        .sheet(isPresented: $showingSettings) { HvfVMSettingsSheet(session: session) }
        .accessibilityIdentifier("bridgevm.windows.runtime.view")
        .onChange(of: confirmVTPMRestore) { _, shown in if !shown { releaseVTPMReservation() } }
        .onChange(of: confirmVTPMReset) { _, shown in if !shown { releaseVTPMReservation() } }
        .onDisappear { releaseVTPMReservation() }
        .onAppear {
            loadStateFromSession()
            readiness.request(configuration: currentConfig(), repoRoot: session.repoRoot)
            session.attachIfStopped()
        }
        .onChange(of: session.hasActiveRuntimeWork) { _, active in
            if active { startRefusal = nil }
        }
        .onChange(of: currentConfig()) { _, configuration in
            readiness.request(configuration: configuration, repoRoot: session.repoRoot)
        }
        .onChange(of: session.repoRoot) { _, repoRoot in
            readiness.request(configuration: currentConfig(), repoRoot: repoRoot)
        }
        .confirmationDialog(
            "Restore the recovery key for this TPM state?",
            isPresented: $confirmVTPMRestore,
            titleVisibility: .visible
        ) {
            Button("Verify and Restore") { restoreVTPMRecovery() }
            Button("Cancel", role: .cancel) { releaseVTPMReservation() }
        } message: {
            Text("BridgeVM replaces the key in Keychain only when the package was made for this VM and its key belongs to the VM’s current TPM state.")
        }
        .confirmationDialog(
            "Reset the TPM identity?",
            isPresented: $confirmVTPMReset,
            titleVisibility: .visible
        ) {
            Button("Archive State and Reset", role: .destructive) { resetVTPMIdentity() }
            Button("Cancel", role: .cancel) { releaseVTPMReservation() }
        } message: {
            Text("Windows may ask for a BitLocker recovery key, and secrets sealed to TPM measurements may require recovery. BridgeVM archives the encrypted state and device-local key before starting with a new TPM.")
        }
        .alert(
            "TPM Action Failed",
            isPresented: Binding(
                get: { vtpmLifecycleError != nil },
                set: { if !$0 { vtpmLifecycleError = nil } }
            )
        ) {
            Button("OK") { vtpmLifecycleError = nil }
        } message: {
            Text(vtpmLifecycleError ?? "Unknown error")
        }
    }

    /// The only place these can be chosen; the dashboard's Start uses the VM's saved settings.
    private var startOptionsCard: some View {
        LibraryCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("For troubleshooting. These apply only to a start from here and aren’t saved.")
                    .font(.callout).foregroundStyle(.secondary)
                pathRow("Target disk", text: $targetDiskPath)
                pathRow("UEFI variables", text: $uefiVarsPath)
                HStack {
                    Toggle("Stop the VM after", isOn: $watchdogEnabled)
                    Stepper("\(watchdogMs / 1000) seconds", value: $watchdogMs, in: 60_000...86_400_000, step: 30_000)
                        .disabled(!watchdogEnabled)
                }
                Toggle("Buffered NVMe", isOn: $nvmeBufferedIO)
                Divider()
                HvfRuntimeReadinessView(model: readiness, configuration: currentConfig(), repoRoot: session.repoRoot)
                if let startRefusal {
                    Text(startRefusal).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        .accessibilityIdentifier(HvfRuntimeAccessibilityState.failureIdentifier)
                }
                Button("Start with These Options", action: start)
                    .disabled((session.hasActiveRuntimeWork && !session.runnerDiedWithoutCleanup) || !bootConfigReady)
                    .accessibilityIdentifier("bridgevm.windows.runtime.start")
            }
            .padding(6)
        } label: {
            Label("Start with other options", systemImage: "gearshape.2")
        }
    }

    private var keyboardCard: some View {
        LibraryCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Click where you want to type in the Windows display first.")
                    .font(.callout).foregroundStyle(.secondary)
                HvfRuntimeKeyboardInput(session: session)
                HvfRuntimeSpecialKeys(session: session)
            }
            .padding(6)
        } label: {
            Label("Windows keyboard", systemImage: "keyboard")
        }
    }

    private var vtpmLifecycleCard: some View {
        LibraryCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Windows keeps BitLocker and sign-in keys in this VM’s TPM. To use the VM on another Mac, export a recovery package here and restore it there.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { vtpmRecoveryActions }
                    VStack(alignment: .leading, spacing: 8) { vtpmRecoveryActions }
                }
                .disabled(!vtpmLifecycleAvailable)
                if !vtpmRecoveryPackagePath.isEmpty {
                    Text(vtpmRecoveryPackagePath)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                    SecureField("Recovery code", text: $vtpmRecoveryCodeInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                }
                if !vtpmRecoveryCode.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Store this recovery code separately from the package.")
                            .font(.caption.bold())
                        Text(vtpmRecoveryCode)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if let vtpmLifecycleMessage {
                    Text(vtpmLifecycleMessage)
                        .font(.caption)
                        .foregroundColor(.green)
                        .textSelection(.enabled)
                }
                if !vtpmLifecycleAvailable {
                    Text("Shut down Windows before changing the TPM.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
            .padding(6)
        } label: {
            Label("TPM and recovery", systemImage: "key.horizontal")
        }
    }

    @ViewBuilder private var vtpmRecoveryActions: some View {
        HStack(spacing: 8) {
            Button("Export Package…", action: exportVTPMRecovery)
            Button("Choose Package…", action: chooseVTPMRecoveryPackage)
        }
        HStack(spacing: 8) {
            Button("Verify and Restore…") { beginVTPMConfirmation(.vtpmRecoveryRestore) }
                .disabled(vtpmRecoveryPackagePath.isEmpty || vtpmRecoveryCodeInput.isEmpty)
            Spacer(minLength: 0)
            Button("Reset TPM Identity…", role: .destructive) { beginVTPMConfirmation(.vtpmReset) }
        }
    }

    private var eventFeedCard: some View {
        LibraryCard {
            VStack(alignment: .leading, spacing: 10) {
                if let id = session.guestToolsID {
                    LabeledContent("Last reported Guest Tools ID") {
                        Text(id).monospaced().textSelection(.enabled)
                    }
                    .accessibilityIdentifier("bridgevm.runtime.events.agent-id")
                }
                if session.events.isEmpty {
                    // Not an empty 220 pt black pane.
                    Text("No Guest Tools activity yet. Messages from Guest Tools appear here while Windows runs.")
                        .font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("bridgevm.runtime.events.empty")
                } else {
                    eventFeed
                }
                if session.connectionState != .stopped {
                    let draft = session.keyboardDraft
                    HvfRuntimeGuestCommand { command in
                        session.keyboardDraft === draft && session.sendCtl(command)
                    }.id(ObjectIdentifier(draft))
                }
            }
            .padding(6)
        } label: {
            Label("Guest Tools activity", systemImage: "list.bullet.rectangle")
        }
    }

    private var eventFeed: some View {
        ScrollView {
            // One bounded selectable text in a fixed-height pane: per-event responders and an
            // ideally-sized pane measuring the whole feed each stall the main thread for seconds.
            Text(HvfEventFeedText.render(session.events))
                .font(.system(size: 11, design: .monospaced))
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            .padding(8)
        }
        .frame(height: 220)
        .background(Color(white: 0.1))
        .foregroundColor(Color(white: 0.9))
        .cornerRadius(6)
    }

    private var stateText: String {
        if let pending = session.runtimePendingWorkText { return pending }
        switch session.connectionState {
        case .stopped: return session.isSuspended ? "Suspended" : "Stopped"
        case .booting: return "Booting Windows"
        case .connected: return "Connected"
        case .stopping: return "Shutting down"
        case .timedOut: return "Connection timed out"
        }
    }

    private var bootConfigReady: Bool {
        readiness.report(configuration: currentConfig(), repoRoot: session.repoRoot)?.launchReady == true
    }

    var vtpmLifecycleAvailable: Bool { !session.hasActiveRuntimeWork }

    private func pathRow(_ label: String, text: Binding<String>) -> some View {
        HStack {
            Text(label).frame(width: 104, alignment: .leading)
            TextField("", text: text, prompt: Text("\(label) path"))
                .labelsHidden()
                .accessibilityLabel(label)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
            Button { choosePath(text: text) } label: { Image(systemName: "folder") }
            .accessibilityLabel("Choose \(label)")
            .help("Choose \(label)")
        }
    }

    private func start() {
        startRefusal = nil
        if case let .refused(reason) = session.requestGUIStart(configuration: currentConfig()) {
            startRefusal = reason; return
        }
        #if canImport(AppKit)
        HvfDisplayWindowController.present(session: session, title: session.displayTitle)
        #endif
    }

    private func currentConfig() -> HvfEngineConfig {
        var config = session.config
        config.targetDiskPath = targetDiskPath
        config.uefiVarsPath = uefiVarsPath
        config.watchdogMs = watchdogEnabled ? watchdogMs : nil
        config.nvmeBufferedIO = nvmeBufferedIO
        return config
    }

    private func loadStateFromSession() {
        let cfg = session.config
        targetDiskPath = cfg.targetDiskPath
        uefiVarsPath = cfg.uefiVarsPath
        watchdogEnabled = cfg.watchdogMs != nil
        watchdogMs = cfg.watchdogMs ?? 900_000
        nvmeBufferedIO = cfg.nvmeBufferedIO
    }

    private func choosePath(text: Binding<String>) {
        #if canImport(AppKit)
        FileSelection.choose(directories: false) { url in
            text.wrappedValue = url.path
        }
        #endif
    }

    static func defaultConfig() -> HvfEngineConfig {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let evidence = home.appendingPathComponent("BridgeVM/HVF/evidence", isDirectory: true).path
        return HvfEngineConfig(targetDiskPath: "",
                               uefiVarsPath: "",
                               evidenceDir: evidence,
                               watchdogMs: nil,
                               ramMiB: 6144,
                               smpCpus: 4,
                               clipboardSync: true,
                               shareHostDir: nil,
                               shareGuestDir: nil,
                               virtioNet: false,
                               virtioGpu3d: false,
                               nvmeBufferedIO: false,
                               ctlFilePath: "\(evidence)/bvagent.ctl")
    }
}

extension HvfEngineView {
    /// The buttons stay enabled while the VM is suspended, so a refusal then says why.
    private func reserveVTPMMutation(_ kind: HvfRuntimeMutationKind) -> HvfRuntimeMutationReservation? {
        let reservation = session.reserveRuntimeMutation(kind: kind)
        if reservation == nil, session.isSuspended { vtpmLifecycleError = session.resumeFirstNotice }
        return reservation
    }
    func beginVTPMConfirmation(_ kind: HvfRuntimeMutationKind) {
        guard let reservation = reserveVTPMMutation(kind) else { return }
        vtpmMutationReservation = reservation
        if kind == .vtpmRecoveryRestore { confirmVTPMRestore = true }
        else { confirmVTPMReset = true }
    }
    func releaseVTPMReservation() {
        guard let reservation = vtpmMutationReservation else { return }
        vtpmMutationReservation = nil
        session.finishRuntimeMutation(reservation)
    }
    func exportVTPMRecovery() {
        #if canImport(AppKit)
        guard let reservation = reserveVTPMMutation(.vtpmRecoveryExport) else { return }
        defer { session.finishRuntimeMutation(reservation) }
        guard let keyID = reservation.configuration.vtpmKeyID,
              let statePath = reservation.configuration.vtpmStateDir else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(keyID).bridgevm-vtpm-recovery.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        guard session.validateRuntimeMutation(reservation) else { return }
        do {
            try reservation.checkEffect()
            let lifecycle = VTPMIdentityLifecycle(keyStore: KeychainVTPMStateKeyStore())
            let result = try lifecycle.exportRecovery(
                stableVMID: keyID,
                stateDirectory: URL(fileURLWithPath: statePath, isDirectory: true),
                destination: destination
            )
            vtpmRecoveryCode = result.recoveryCode
            vtpmLifecycleMessage = "Saved the recovery package."
        } catch {
            vtpmLifecycleError = error.localizedDescription
        }
        #endif
    }

    func chooseVTPMRecoveryPackage() {
        #if canImport(AppKit)
        guard let reservation = reserveVTPMMutation(.vtpmRecoveryRestore) else { return }
        defer { session.finishRuntimeMutation(reservation) }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            vtpmRecoveryPackagePath = url.path
            vtpmLifecycleMessage = nil
        }
        #endif
    }

    func restoreVTPMRecovery() {
        guard let reservation = vtpmMutationReservation, reservation.kind == .vtpmRecoveryRestore else { return }
        vtpmMutationReservation = nil // The executing operation now owns the reservation through return.
        defer { session.finishRuntimeMutation(reservation) }
        guard session.validateRuntimeMutation(reservation),
              let keyID = reservation.configuration.vtpmKeyID,
              let statePath = reservation.configuration.vtpmStateDir else { return }
        do {
            try reservation.checkEffect()
            let lifecycle = VTPMIdentityLifecycle(keyStore: KeychainVTPMStateKeyStore())
            try lifecycle.restoreRecovery(
                stableVMID: keyID,
                stateDirectory: URL(fileURLWithPath: statePath, isDirectory: true),
                packageURL: URL(fileURLWithPath: vtpmRecoveryPackagePath),
                recoveryCode: vtpmRecoveryCodeInput
            )
            vtpmRecoveryCodeInput = ""
            vtpmLifecycleMessage = "Restored the TPM key to your keychain."
        } catch {
            vtpmLifecycleError = error.localizedDescription
        }
    }

    func resetVTPMIdentity() {
        guard let reservation = vtpmMutationReservation, reservation.kind == .vtpmReset else { return }
        vtpmMutationReservation = nil // The executing operation now owns the reservation through return.
        defer { session.finishRuntimeMutation(reservation) }
        guard session.validateRuntimeMutation(reservation),
              let keyID = reservation.configuration.vtpmKeyID,
              let statePath = reservation.configuration.vtpmStateDir else { return }
        do {
            try reservation.checkEffect()
            let lifecycle = VTPMIdentityLifecycle(keyStore: KeychainVTPMStateKeyStore())
            let result = try lifecycle.resetIdentity(
                stableVMID: keyID,
                stateDirectory: URL(fileURLWithPath: statePath, isDirectory: true)
            )
            vtpmLifecycleMessage = result.archivedStatePath == nil ? "Reset the TPM."
                : "Reset the TPM. BridgeVM kept a copy of the old TPM data in the VM’s folder."
        } catch {
            vtpmLifecycleError = error.localizedDescription
        }
    }

}
