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
            case .general: "VM name rename start startup all VMs awake sleep close window suspend pause shutdown"
            case .hardware: "memory RAM CPUs cores processors virtual disk size expand data disks storage"
            case .display: "resolution Retina scaling GPU graphics driver pointer cursor mouse"
            case .sharing: "share shared folder clipboard copy paste print links files"
            case .network: "port forwarding forwards internet"
            case .input: "keyboard Command key Windows shortcuts"
            case .microphone: "audio recording"
            case .disk: "durable writes rollback storage"
            case .snapshots: "restore revert"
            }
        }

        static func matches(_ query: String, shows3D: Bool = false) -> [Self] {
            let words = query.split(whereSeparator: \.isWhitespace)
            return allCases.filter { target in
                let text = target.title + " " + target.terms + (target == .display && shows3D ? " 3D" : "")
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
        Destination.matches(query, shows3D: HvfGraphics3DSetting.isShown(session))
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
                ForEach(Destination.shortcuts, id: \.target) { item in
                    Button { proxy.scrollTo(item.target, anchor: .top) } label: {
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
                            Button(match.title) { proxy.scrollTo(match, anchor: .top) }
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
                HvfDataDiskSettings(session: session)
            }
            .id(Destination.hardware)
            Section("Display") {
                if session.config.offersRetinaResolution && !session.config.virtioGpu3d {
                    HvfRetinaResolutionToggle(session: session, setting: binding(\.retinaResolution))
                    help("Experimental: on a Retina display, Windows uses the window’s native pixels with 200% scaling. This can increase CPU usage.")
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
                HvfGuestPrintToggle(session: session)
                HvfGuestLinksToggle(session: session)
                HvfGuestFilesToggle(session: session)
            }
            .id(Destination.sharing)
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
            Section("Microphone") {
                HvfMicrophoneToggle(session: session, isOn: binding(\.microphoneEnabled))
            }
            .id(Destination.microphone)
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
    }

    private func validate(_ proxy: ScrollViewProxy) -> Bool {
        if draft.finish() { return true }
        if draft.nameMessage != nil {
            proxy.scrollTo(Destination.general, anchor: .top)
        } else {
            proxy.scrollTo(draft.shareMessage == nil ? Destination.network : .sharing, anchor: .top)
        }
        return false
    }

    private func finish(_ proxy: ScrollViewProxy) {
        if validate(proxy) { if let closeSheet { closeSheet() } else { dismiss() } }
    }

    static let runningNotice = "Shut down Windows to change settings that are currently unavailable."
    var runningNoticeText: String? { session.hasActiveRuntimeWork ? session.settingsWait(Self.runningNotice) : nil }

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
