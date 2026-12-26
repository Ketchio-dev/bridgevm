import SwiftUI

/// The startup resolution the user chose; nil leaves it to the firmware.
struct HvfGuestResolutionPicker: View {
    static let resolutions = ["1024x768", "1280x800", "1440x900", "1680x1050",
                              "1920x1080", "1920x1200", "2560x1440", "2560x1600"]
    /// Every mode the VMM accepts (`RESOLUTIONS` in crates/bridgevm-hvf/src/uefi_resolution.rs).
    static let firmwareModes = ["640x480", "800x600", "1024x768", "1280x720", "1280x800", "1280x1024",
                                "1366x768", "1440x900", "1600x900", "1600x1200", "1680x1050",
                                "1920x1080", "1920x1200", "2560x1440", "2560x1600"]

    /// The mode the VMM applies for a saved value, read as its `parse_resolution` reads it;
    /// nil (Automatic) for a value it ignores.
    static func firmwareMode(_ value: String?) -> String? {
        let parts = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "x", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let width = UInt32(parts[0]), let height = UInt32(parts[1]) else { return nil }
        return firmwareModes.first { $0 == "\(width)x\(height)" }
    }

    struct Entry: Hashable {
        let title: String
        let mode: String?  // nil is Automatic
    }

    /// The menu for a saved value and the mode it shows selected: Automatic, the common modes, and a
    /// mode from a hand-edited vm.json as its own entry. A value the VMM ignores shows Automatic.
    static func menu(for value: String?) -> (entries: [Entry], selected: String?) {
        let selected = firmwareMode(value)
        // Automatic leaves the firmware's own setting: a mode chosen before stays (uefi_resolution.rs).
        var entries = [Entry(title: "Automatic", mode: nil)] + resolutions.map { Entry(title: $0, mode: $0) }
        if let selected, !resolutions.contains(selected) {
            entries.append(Entry(title: "\(selected) (custom)", mode: selected))
        }
        return (entries, selected)
    }

    @ObservedObject var session: HvfEngineSession
    @Binding var selection: String?
    @State private var message: String?

    var isDisabled: Bool { !session.canChange(.machine) }

    var caption: String {
        session.isLinuxGuest
            ? "This sets only the startup resolution. Automatic keeps the firmware setting. The Linux desktop chooses its own resolution."
            : "With the display driver installed, Windows adjusts its resolution to fit the window after startup."
    }

    var body: some View {
        let menu = Self.menu(for: selection)
        VStack(alignment: .leading, spacing: 4) {
            Picker("Startup resolution", selection: Binding(get: { menu.selected }, set: update)) {
                ForEach(menu.entries, id: \.self) { Text($0.title).tag($0.mode) }
            }
            .accessibilityIdentifier("bridgevm.runtime.guest-resolution")
            Text(caption)
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(isDisabled)
        .help(session.isLinuxGuest ? caption : Self.helpText(
            followsWindow: session.config.virtioGpu2d || session.config.virtioGpu3d, persists: session.persistsLibraryPreferences))
        .settingAlert("Display resolution", $message)
    }

    /// With a virtio display (the signed display driver, or 3D) Windows follows the window after it
    /// starts, so this setting only covers boot and the time before the driver loads.
    static func helpText(followsWindow: Bool, persists: Bool) -> String {
        (followsWindow
            ? "Sets the startup resolution until the Windows display driver loads. After startup, Windows resizes to fit the window."
            : "Sets the Windows resolution on the next start. If Windows remembers an older resolution, BridgeVM adjusts it after startup. To fit the VM window, install the display driver.")
            + " Automatic keeps the resolution Windows last started with, 1280x800 for a new VM."
            + (persists ? " Changes made while the VM is stopped are saved for future starts." : "")
    }

    private func update(_ value: String?) {
        let result = session.applyGuestResolution(value)
        selection = result.value
        message = result.message
    }
}

extension HvfEngineSession {
    /// What the picker shows afterwards: vm.json's value for a library VM, plus any message.
    func applyGuestResolution(_ value: String?,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) }) -> (value: String?, message: String?) {
        guard persistsLibraryPreferences else { return (value, nil) }
        let message = saveLibraryPreference("Display resolution", machine: true, publish: publish) {
            $0.guestResolution = value
        }
        return (config.libraryContext?.config.guestResolution, message)
    }
}
