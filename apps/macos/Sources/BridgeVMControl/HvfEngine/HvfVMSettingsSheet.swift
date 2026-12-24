import SwiftUI

/// Uses the runtime controls and their existing save path, not a second preferences model.
struct HvfVMSettingsSheet: View {
    @ObservedObject var session: HvfEngineSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hvfCloseSheet) private var closeSheet
    var captureHeight: CGFloat = 720
    @StateObject private var draft: HvfVMSettingsDraft
    @State private var query = ""
    @FocusState private var searching: Bool

    init(session: HvfEngineSession) {
        self.session = session
        _draft = StateObject(wrappedValue: HvfVMSettingsDraft(session: session))
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<HvfEngineConfig, Value>) -> Binding<Value> {
        Binding(get: { session.config[keyPath: keyPath] }, set: { session.config[keyPath: keyPath] = $0 })
    }

    enum Destination: String, CaseIterable {
        case general, hardware, display, sharing, network, input, microphone, disk, snapshots

        var title: String { rawValue.capitalized }

        // Keep the original five navigation shortcuts even when search results replace the links.
        static let shortcuts: [(target: Self, icon: String, key: KeyEquivalent)] = [
            (.general, "gearshape", "1"), (.display, "display", "2"), (.sharing, "folder", "3"),
            (.network, "network", "4"), (.snapshots, "clock.arrow.circlepath", "5")
        ]

        private var terms: String {
            switch self {
            case .general: "VM name rename start this VM when BridgeVM opens startup all VMs keep Mac awake while Windows is running or installing sleep when the VM window closes suspend pause shut down \(ControlDisplayCloseChoice.background.title)"
            case .hardware: "memory RAM CPUs cores processors resources use defaults reset virtual disk size expand new data disks add remove storage"
            case .display: "startup resolution automatic install display driver GPU"
            case .sharing: "share a shared Mac Windows folder clipboard copy paste print to Mac open Windows links files on Mac"
            case .network: "enable networking port forwarding forwards internet"
            case .input: "keyboard Command key Windows Mac shortcuts"
            case .microphone: "use microphone audio recording"
            case .disk: "wait until each save reaches your Mac’s disk durable writes rollback storage discard changes at shutdown"
            case .snapshots: "create snapshot name restore revert delete"
            }
        }

        /// A Linux VM has no guest agent, so what needs one is not offered.
        func isShown(linux: Bool) -> Bool { !linux || ![.display, .sharing, .microphone].contains(self) }

        static func matches(_ query: String, displayTerms: String = "") -> [Self] {
            let words = query.split(whereSeparator: \.isWhitespace)
            return allCases.filter { target in
                let text = target.title + " " + target.terms + (target == .display ? " " + displayTerms : "")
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
            }
            .background(HvfSettingsDismissGuard(shouldDismiss: { validate(proxy) }))
            .focusedSceneValue(\.hvfVMSettings, { finish(proxy) })
        }
        .frame(width: 680, height: captureHeight)
        // Without a container element the sheet's identifier replaces the Done button's own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bridgevm.runtime.settings")
        .onAppear(perform: draft.didAppear)
        .onChange(of: session.config.libraryContext?.config.name) { draft.refreshName() }
        .onChange(of: draft.currentShare) { draft.refreshShare() }
        .onChange(of: draft.currentForwards) { draft.refreshForwards() }
        .onDisappear(perform: draft.didDisappear)
        .interactiveDismissDisabled()
    }

    private var matches: [Destination] {
        var display = ""
        if session.config.offersRetinaResolution && !session.config.virtioGpu3d { display += " Retina scaling" }
        if HvfHardwareCursorToggle.isShown(session.config.libraryContext?.config) {
            display += " use Mac pointer for Windows mouse cursor"
        }
        if HvfGraphics3DSetting.isShown(session) { display += " use 3D graphics experimental remove" }
        return Destination.matches(query, displayTerms: display).filter { $0.isShown(linux: session.isLinuxGuest) }
    }

    private func searchField(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 5) {
            Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                .keyboardShortcut("f", modifiers: .command)
                .accessibilityLabel("Find a setting")
            TextField("Search settings", text: $query)
                .textFieldStyle(.plain)
                .focused($searching)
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

    // Search only changes the links. The form, including unsaved fields and validation, stays mounted.
    private func navigation(_ proxy: ScrollViewProxy) -> some View {
        let filtering = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return ZStack(alignment: .leading) {
            HStack(spacing: 8) {
                ForEach(Destination.shortcuts.filter { $0.target.isShown(linux: session.isLinuxGuest) }, id: \.target) { item in
                    Button { jump(to: item.target, proxy) } label: {
                        Label(item.target.title, systemImage: item.icon)
                    }
                    .keyboardShortcut(item.key, modifiers: .command)
                    .help("\(item.target.title) settings (⌘\(String(item.key.character)))")
                    .accessibilityIdentifier("bridgevm.runtime.settings.\(item.target.rawValue)")
                }
            }
            .opacity(filtering ? 0 : 1)
            .allowsHitTesting(!filtering)
            .accessibilityHidden(filtering)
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
            HvfAllVMsSettings()
            Section("Hardware") {
                HvfResourceSetting(session: session, ramMiB: binding(\.ramMiB), cpus: binding(\.smpCpus))
                HvfDiskSizeSetting(session: session, config: session.config)
                if !session.isLinuxGuest { HvfDataDiskSettings(session: session) }
            }
            .id(Destination.hardware)
            if !session.isLinuxGuest { displayAndSharing }
            Section("Network") {
                HvfNetworkToggle(session: session, isOn: binding(\.virtioNet))
                if session.config.virtioNet {
                    HvfPortForwardSetting(session: session, text: $draft.forwards,
                        commit: { draft.commitForwards() })
                    if let message = draft.forwardsMessage { validationMessage(message) }
                }
            }
            .id(Destination.network)
            Section("Input") {
                HvfCommandKeyPicker(session: session, selection: binding(\.commandKeyMode))
            }
            .id(Destination.input)
            if !session.isLinuxGuest {
                Section("Microphone") {
                    HvfMicrophoneToggle(session: session, isOn: binding(\.microphoneEnabled))
                }
                .id(Destination.microphone)
            }
            Section("Disk") {
                HvfDurableDiskWritesToggle(session: session, isOn: binding(\.durableDiskWrites))
                HvfRollbackToggle(session: session, isOn: binding(\.rollback))
            }
            .id(Destination.disk)
            Section("Snapshots") {
                HvfWindowsSnapshotCard(config: session.config, session: session)
            }
            .id(Destination.snapshots)
        }
        .formStyle(.grouped)
        .environment(\.hvfLinuxGuest, session.isLinuxGuest)
    }

    @ViewBuilder private var displayAndSharing: some View {
        Section("Display") {
            if session.config.offersRetinaResolution && !session.config.virtioGpu3d {
                HvfRetinaResolutionToggle(session: session, setting: binding(\.retinaResolution))
                help(HvfRetinaResolutionToggle.caption(session.config.retinaResolution))
            }
            HvfGuestResolutionPicker(session: session, selection: binding(\.guestResolution))
            help("With the display driver installed, Windows adjusts its resolution to fit the window after startup.")
            HvfDisplayDriverInstallButton(session: session) { _ in HvfDisplayDriverFlag.record(session) }
            HvfHardwareCursorToggle(session: session)
            HvfGraphics3DSetting(session: session)
        }
        .id(Destination.display)
        Section("Sharing") {
            HvfSharedFolderSettings(session: session, enabled: $draft.shareEnabled,
                hostDir: $draft.host, guestDir: $draft.guest, commit: { draft.commitShare() })
            if let message = draft.shareMessage { validationMessage(message) }
            HvfClipboardSyncToggle(session: session, isOn: binding(\.clipboardSync))
            HvfGuestSharingToggles(session: session)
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
        if draft.nameMessage != nil {
            jump(to: .general, proxy)
        } else {
            jump(to: draft.shareMessage == nil ? .network : .sharing, proxy)
        }
        return false
    }

    private func finish(_ proxy: ScrollViewProxy) {
        if validate(proxy) { if let closeSheet { closeSheet() } else { dismiss() } }
    }

    static let runningNotice = "Shut down Windows to change settings that are currently unavailable."
    var runningNoticeText: String? { session.hasActiveRuntimeWork ? session.guestText(session.settingsWait(Self.runningNotice)) : nil }

    private func validationMessage(_ text: String) -> some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }

    private func help(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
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
