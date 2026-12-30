import SwiftUI
#if arch(arm64)
import Hypervisor
#endif

/// One on/off row of the Settings sheet: the switch, what it does, and an alert when a change wasn't saved.
/// `apply` is the session's save for that setting; it returns the message.
struct HvfSettingToggle: View {
    let title: String
    let id: String
    let isOn: Bool
    var caption: String?
    var enabled = true
    let apply: @MainActor (Bool) -> String?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(title, isOn: Binding(get: { isOn }, set: { message = apply($0) }))
                .accessibilityIdentifier("bridgevm.runtime." + id)
                .disabled(!enabled)
            if let caption {
                HvfGuestText(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .settingAlert(title, $message)
    }
}

/// The sheet's plain switches. What each one saves is in HvfSessionPreferences.
extension HvfVMSettingsSheet {
    var networkToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Enable networking", id: "network", isOn: session.config.virtioNet,
            caption: "Windows uses your Mac’s network connection.",
            enabled: session.canChange(.machine)) { session.applyNetworkToggle($0).message }
    }

    var microphoneToggle: HvfSettingToggle {
        let permission = HvfSystemMicrophonePermission()
        return HvfSettingToggle(title: "Use microphone", id: "microphone", isOn: session.config.microphoneEnabled,
            caption: session.microphoneNotice(permission) ?? "When enabled, Windows can record from your Mac’s default microphone.",
            enabled: session.canChange(.saved)) { [session] in
            // The caption says it if the user refuses macOS's question.
            session.applyMicrophoneToggle($0, permission: permission) { _ in }.message
        }
    }

    private static let supportsNestedVirtualization: Bool = {
        #if arch(arm64)
        if #available(macOS 15, *) {
            var supported = false
            return hv_vm_config_get_el2_supported(&supported) == HV_SUCCESS && supported
        }
        #endif
        return false
    }()

    var nestedVirtualizationToggle: HvfSettingToggle {
        let supported = Self.supportsNestedVirtualization
        let on = session.config.nestedVirtualization
        return HvfSettingToggle(title: "Enable nested virtualization (experimental)", id: "nested-virtualization",
            isOn: on, caption: supported
                ? "Run Arm virtual machines with KVM inside Linux. You can pause this VM. Shut it down to take a snapshot or turn this off to use Suspend."
                : "This Mac can’t run KVM inside Linux. The VM will start without nested virtualization.",
            enabled: (supported || on) && session.canChange(.machine)) { session.applyNestedVirtualizationToggle($0).message }
    }

    var durableWritesToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Wait until each save reaches your Mac’s disk", id: "durable-disk-writes",
            isOn: session.config.durableDiskWrites, caption: Self.durableWritesCaption(session.config.durableDiskWrites),
            enabled: session.canChange(.saved)) { session.applyDurableDiskWritesToggle($0).message }
    }

    /// Only flushes change, not every write, so this speaks of Windows asking to save its changes.
    static func durableWritesCaption(_ on: Bool) -> String {
        on ? "When Windows asks to save changes, it waits for your Mac to write them to disk. This reduces the risk of data loss if your Mac loses power, but saves can take longer."
            : "BridgeVM keeps writes in order. Windows can continue before changes reach your Mac’s disk. If your Mac loses power, you may lose about the last second of saved changes."
    }

    var rollbackToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Discard changes at shutdown", id: "rollback", isOn: session.config.rollback,
            caption: session.config.rollback
                ? "When Windows shuts down, its disk goes back to how it was at the start, including files saved in Windows. Restarting Windows keeps changes."
                    + (session.isLinuxGuest ? "" : " Shared folders and data disks aren’t affected.")
                    + (session.isLinuxGuest && session.config.installerISO != nil ? " Turn this off before installing Linux or shutdown will discard the installation." : "")
                : "Windows keeps its changes.",
            enabled: session.canChange(.machine)) { session.applyRollbackToggle($0).message }
    }

    var retinaToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Retina resolution", id: "retina-resolution", isOn: session.config.retinaResolution == true,
            caption: Self.retinaCaption(session.config.retinaResolution),
            enabled: session.canChange(.live)) { session.applyRetinaResolutionToggle($0).message }
    }

    var secondDisplayToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Second display", id: "second-display", isOn: session.config.secondDisplay,
            caption: "Experimental: Windows gets a second monitor in a window of its own, which you can move to another Mac display.",
            enabled: session.canChange(.machine)) { session.applySecondDisplayToggle($0).message }
    }

    static func retinaCaption(_ setting: Bool?) -> String {
        switch setting {
        case nil:
            return "Experimental: sharper text on a Retina display. Can use more CPU."
        case true?:
            return "Experimental: Windows uses 200% scaling on a Retina display. Older apps may look blurry until you reopen them. Can use more CPU."
        case false?:
            return "Windows uses 100% scaling. Turn this on for sharper text on a Retina display. Experimental; can use more CPU."
        }
    }

    var macPointerToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Use Mac pointer for Windows", id: "hardware-cursor", isOn: session.guestHardwareCursorWanted,
            caption: session.config.rollback
                ? "Your Mac draws the Windows pointer. With Discard changes at shutdown on, you may need to restart Windows once after each fresh start for this setting to take effect."
                : "Your Mac draws the Windows pointer, so it follows your mouse immediately. After a change, start Windows and restart it once.",
            enabled: session.canChange(.saved)) { session.applyHardwareCursorToggle($0).message }
    }

    var clipboardToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Share clipboard", id: "clipboard", isOn: session.config.clipboardSync,
            caption: (session.isLinuxGuest ? "Copied text syncs both ways if Linux has spice-vdagent." : "The clipboard syncs both ways.")
                + " Turning sharing back on can send your Mac’s current clipboard to Windows.",
            enabled: session.canChange(.live)) { session.applyClipboardSyncToggle($0).message }
    }

    var printToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Print to Mac", id: "print-to-mac", isOn: session.printToMacWanted,
            caption: "When enabled, printing to Mac (BridgeVM) in Windows opens the Mac print dialog.",
            enabled: session.canChange(.live)) { session.applyPrintToggle($0).message }
    }

    var linksToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Open Windows links on Mac", id: "guest-links", isOn: session.guestLinksWanted,
            caption: "Web links open in your Mac’s default browser. In Windows Settings > Apps > Default apps, choose BridgeVM as your browser.",
            enabled: session.canChange(.live)) { session.applyGuestLinksToggle($0).message }
    }

    var filesToggle: HvfSettingToggle {
        HvfSettingToggle(title: "Open Windows files on Mac", id: "guest-files", isOn: session.guestFilesWanted,
            caption: "Adds Open on Mac to the menu for files in Windows (in Windows 11, under Show more options). A file outside the shared folder opens as a copy in your Downloads folder.",
            enabled: session.canChange(.live)) { session.applyGuestFilesToggle($0).message }
    }
}
