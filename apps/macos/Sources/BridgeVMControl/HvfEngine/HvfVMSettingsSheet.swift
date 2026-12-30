import SwiftUI

/// Uses the runtime controls and their existing save path, not a second preferences model.
struct HvfVMSettingsSheet: View {
    @ObservedObject var session: HvfEngineSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet
    /// Shorter on a small screen, where the bottom of a taller sheet could not be reached.
    var captureHeight: CGFloat = min(720, (NSScreen.main?.visibleFrame.height ?? 720) - 60)
    @StateObject private var draft: HvfVMSettingsDraft
    @State private var query = ""
    @State private var copySnapshot: HvfWindowsSnapshotStore.Entry?
    @FocusState private var searching: Bool

    private let initialSection: Destination?

    init(session: HvfEngineSession, initialSection: Destination? = nil) {
        self.initialSection = initialSection
        self.session = session
        _draft = StateObject(wrappedValue: HvfVMSettingsDraft(session: session))
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<HvfEngineConfig, Value>) -> Binding<Value> {
        Binding(get: { session.config[keyPath: keyPath] }, set: { session.config[keyPath: keyPath] = $0 })
    }

    enum Destination: String, CaseIterable {
        case general, hardware, disk, display, sharing, network, keyboard, snapshots, allVMs

        var title: String { self == .allVMs ? "All VMs" : rawValue.capitalized }

        // The shortcuts stay available when search results replace the links.
        static let shortcuts: [(target: Self, key: KeyEquivalent)] = [
            (.general, "1"), (.hardware, "2"), (.disk, "3"), (.display, "4"),
            (.sharing, "5"), (.network, "6"), (.keyboard, "7"), (.snapshots, "8")
        ]

        private func terms(linux: Bool) -> String {
            switch self {
            case .general: "VM name rename start this VM when BridgeVM opens startup show screen in library preview thumbnail"
            case .hardware: "memory RAM CPUs cores processors resources use defaults reset use microphone audio sound recording playback volume mute"
                + (linux ? " nested virtualization KVM EL2 experimental" : " gamepad controller joystick USB gaming camera webcam video calls")
            case .display: linux ? "startup resolution automatic firmware desktop" : "startup resolution automatic install display driver GPU second monitor"
            case .sharing: linux ? "share a shared Mac folder clipboard copy paste read-only mount systemd virtiofs \(HvfLinuxGuest.sharedFolderPath)"
                : "share a shared Mac Windows folder additional Mac folders add folder recent folder copies direction both ways one-way Mac to Windows only clipboard copy paste print to Mac open Windows links files on Mac"
            case .network: "enable networking port forwarding forwards internet network cable disconnect reconnect offline"
            case .keyboard: "Command key Windows Mac shortcuts"
            case .disk: "installer ISO new virtual disk size expand remove wait until each save reaches your Mac’s disk durable writes rollback storage discard changes at shutdown data disks add import attach export backup raw"
                + (linux ? "" : " reclaim space unused trim compact")
            case .snapshots: "create snapshot name rename verify check export backup restore revert delete new vm copy"
            case .allVMs: "keep Mac awake while a VM is running or installing Windows sleep when the VM window closes suspend pause minimized minimize restore resume after 5 minutes out of view hidden covered shut down \(ControlDisplayCloseChoice.background.title)"
            }
        }

        static func matches(_ query: String, displayTerms: String = "", linux: Bool = false) -> [Self] {
            let words = query.split(whereSeparator: \.isWhitespace)
            return allCases.filter { target in
                let text = target.title + " " + target.terms(linux: linux) + (target == .display ? " " + displayTerms : "")
                return words.allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Settings").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        if let vmName = session.config.libraryContext?.config.displayName {
                            Text(vmName).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        searchField(proxy)
                        Button("Done") { finish(proxy) }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("bridgevm.runtime.settings.done")
                    }
                    navigation(proxy)
                    if let notice = runningNoticeText {
                        Label(notice, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                Divider()
                if let library = session.library {
                    VMPreparationQuitStatus(library: library)
                }
                settingsForm
                    .onAppear {
                        guard let initialSection else { return }
                        DispatchQueue.main.async { proxy.scrollTo(initialSection, anchor: .top) }
                    }
            }
            .background(HvfSettingsDismissGuard(draft: draft, shouldDismiss: { validate(proxy) },
                                                jumpToProblem: { jumpToProblem(proxy) }))
            .focusedSceneValue(\.hvfVMSettings, { finish(proxy) })
            .onChange(of: copySnapshot) {
                guard let entry = copySnapshot else { return }
                copySnapshot = nil
                guard validate(proxy) else { return }
                let copy = NewVMDraft.fromSnapshot(entry, of: session.config)
                close()
                ControlLibraryCommands.newVM(copy)
            }
        }
        .frame(width: 680, height: captureHeight)
        // Without a container element the sheet's identifier replaces the Done button's own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bridgevm.runtime.settings")
        .onAppear(perform: draft.didAppear)
        .onChange(of: session.config.libraryContext.map { Array($0.config.name.utf8) }) { draft.refreshName() }
        .onChange(of: draft.currentShare) { draft.refreshShare() }
        .onChange(of: draft.currentForwards) { draft.refreshForwards() }
        .onDisappear(perform: draft.didDisappear)
        .interactiveDismissDisabled()
    }

    private var matches: [Destination] {
        if session.isLinuxGuest {
            let graphics = HvfGraphics3DSetting.isShown(session) ? "use 3D graphics experimental GPU Vulkan OpenGL" : ""
            return Destination.matches(query, displayTerms: graphics, linux: true)
        }
        var display = ""
        if session.config.offersRetinaResolution && !session.config.virtioGpu3d { display += " Retina scaling" }
        if session.config.libraryContext?.config.virtioDisplayDriverInstalled == true {
            display += " use Mac pointer for Windows mouse cursor"
        }
        if HvfGraphics3DSetting.isShown(session) { display += " use 3D graphics experimental remove" }
        return Destination.matches(query, displayTerms: display)
    }

    private func searchField(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 5) {
            Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel("Find a setting")
            TextField("Search settings", text: $query)
                .textFieldStyle(.plain)
                .focused($searching)
                .accessibilityLabel("Search settings")
                .accessibilityIdentifier("bridgevm.runtime.settings.search")
                .onChange(of: query) { _, value in
                    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let first = matches.first else { return }
                    // The result links can change the header height. Scroll after the form lays out again.
                    DispatchQueue.main.async {
                        if query == value { proxy.scrollTo(first, anchor: .top) }
                    }
                }
            if !query.isEmpty {
                Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("Clear settings search")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(width: 200)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
    }

    private func sectionLinks(_ proxy: ScrollViewProxy, focusable: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(Destination.shortcuts, id: \.target) { item in
                let link = Button(item.target.title) { jump(to: item.target, proxy) }
                .keyboardShortcut(item.key, modifiers: .command)
                .help("\(item.target.title) settings (⌘\(String(item.key.character)))")
                .accessibilityIdentifier("bridgevm.runtime.settings.\(item.target.rawValue)")
                if focusable { link } else { link.focusable(false) }
            }
        }
    }

    // Search only changes the links. The form, including unsaved fields and validation, stays mounted.
    private func navigation(_ proxy: ScrollViewProxy) -> some View {
        let filtering = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return ZStack(alignment: .leading) {
            // Hidden behind the results, for ⌘1 to ⌘8; Tab must not stop on what can't be seen.
            if filtering { sectionLinks(proxy, focusable: false).opacity(0).allowsHitTesting(false).accessibilityHidden(true) }
            else { sectionLinks(proxy, focusable: true) }
            if filtering {
                let results = matches
                if results.isEmpty {
                    Text("No matching settings").foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), alignment: .leading)]) {
                        ForEach(results, id: \.self) { match in
                            Button(match.title) { jump(to: match, proxy) }
                                .accessibilityIdentifier("bridgevm.runtime.settings.result.\(match.rawValue)")
                        }
                    }
                }
            }
        }
        .buttonStyle(.accessoryBar)
    }

    var settingsForm: some View {
        Form {
            HvfStartCloseSettings(session: session, draft: draft)
                .id(Destination.general)
            Section("Hardware") {
                HvfResourceSetting(session: session, ramMiB: binding(\.ramMiB), cpus: binding(\.smpCpus))
                HvfPlaybackVolume(session: session, audio: session.audioNotice)
                microphoneToggle
                if session.isLinuxGuest {
                    nestedVirtualizationToggle
                } else {
                    HvfSettingToggle(title: "Add a USB camera to Windows", id: "camera", isOn: session.config.cameraEnabled,
                        caption: "Experimental. Windows sees a black picture until you choose Virtual Machine › Connect Mac Camera. Pausing or restarting disconnects it.",
                        enabled: session.canChange(.machine)) { session.applyCameraToggle($0).message }
                    HvfSettingToggle(title: "Use a gamepad in Windows", id: "gamepad", isOn: session.config.gamepadEnabled,
                        caption: "Experimental. Connect a controller to your Mac and click the VM display. Windows sees a USB gamepad. Games that require XInput may not recognize it.",
                        enabled: session.canChange(.machine)) { session.applyGamepadToggle($0).message }
                }
            }
            .id(Destination.hardware)
            Section("Disk") {
                HvfDiskSizeSetting(session: session, config: session.config)
                if !session.isLinuxGuest && session.persistsLibraryPreferences {
                    HvfDiskReclaimSetting(session: session, disk: session.diskSyncNotice)
                }
                if session.isLinuxGuest { HvfInstallerISOSetting(session: session) }
                HvfDataDiskSettings(session: session)
                durableWritesToggle
                rollbackToggle
            }
            .id(Destination.disk)
            displayAndSharing
            Section("Network") {
                networkToggle
                if session.config.virtioNet {
                    if session.vmmControlAvailable {
                        HvfNetworkCable(session: session, notice: session.portForwardNotice)
                    }
                    HvfPortForwardSetting(session: session, text: $draft.forwards,
                        commit: { draft.commitForwards() })
                    if let message = draft.forwardsMessage { validationMessage(message) }
                }
            }
            .id(Destination.network)
            Section("Keyboard") {
                HvfCommandKeyPicker(session: session, selection: binding(\.commandKeyMode))
            }
            .id(Destination.keyboard)
            Section("Snapshots") {
                HvfWindowsSnapshotCard(config: session.config, session: session) { copySnapshot = $0 }
            }
            .id(Destination.snapshots)
            HvfAllVMsSettings()
                .id(Destination.allVMs)
        }
        .formStyle(.grouped)
        .environment(\.hvfLinuxGuest, session.isLinuxGuest)
    }

    @ViewBuilder private var sharedFolder: some View {
        HvfSharedFolderSettings(session: session, enabled: $draft.shareEnabled,
            hostDir: $draft.host, guestDir: $draft.guest, toWindowsOnly: $draft.toWindowsOnly, commit: { draft.commitShare() })
        if let message = draft.shareMessage { validationMessage(message) }
    }

    @ViewBuilder private var displayAndSharing: some View {
        Section("Display") {
            HvfGuestResolutionPicker(session: session, selection: binding(\.guestResolution))
            if !session.isLinuxGuest {
                if session.config.offersRetinaResolution && !session.config.virtioGpu3d { retinaToggle }
                if session.config.libraryContext?.config.virtioDisplayDriverInstalled == true { macPointerToggle }
                if session.config.offersRetinaResolution { secondDisplayToggle }
                HvfDisplayDriverInstallButton(session: session) { _ in HvfDisplayDriverFlag.record(session) }
            }
            HvfGraphics3DSetting(session: session)
        }
        .id(Destination.display)
        Section("Sharing") {
            sharedFolder
            clipboardToggle
            if !session.isLinuxGuest, session.persistsLibraryPreferences {
                printToggle
                linksToggle
                filesToggle
            }
        }
        .id(Destination.sharing)
    }

    private func jump(to destination: Destination, _ proxy: ScrollViewProxy) {
        // A deliberate jump or validation error takes precedence over pending search navigation.
        query = ""
        proxy.scrollTo(destination, anchor: .top)
    }

    private func validate(_ proxy: ScrollViewProxy) -> Bool {
        if draft.finish() { return true }
        jumpToProblem(proxy)
        return false
    }

    private func jumpToProblem(_ proxy: ScrollViewProxy) {
        if draft.nameMessage != nil {
            jump(to: .general, proxy)
        } else {
            jump(to: draft.shareMessage == nil ? .network : .sharing, proxy)
        }
    }

    private func finish(_ proxy: ScrollViewProxy) {
        if validate(proxy) { close() }
    }

    private func close() {
        if let closeSheet { closeSheet() } else { dismiss() }
    }

    static let runningNotice = "Shut down Windows to change settings that are currently unavailable."
    var runningNoticeText: String? {
        if session.hasActiveRuntimeWork { return session.guestText(session.settingsWait(Self.runningNotice)) }
        return session.isSuspended ? session.resumeFirstNotice : nil
    }

    private func validationMessage(_ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

struct HvfVMSettingsActionKey: FocusedValueKey {
    typealias Value = () -> Void
}
extension FocusedValues {
    var hvfVMSettings: (() -> Void)? {
        get { self[HvfVMSettingsActionKey.self] }
        set { self[HvfVMSettingsActionKey.self] = newValue }
    }
}
