import Foundation

/// Only saved choices. Never encode VMConfig itself or build a launch configuration here.
struct NativeCLISettings: Encodable {
    let schema = "bridgevm.app-settings.v1"
    let scope = "saved-configuration"
    let vmID: String
    let backendKind: String
    let memoryMiB, cpuCount: Int?
    let displayWidth, displayHeight: Int
    let guestResolution, commandKeyMode: String?
    let installPending, startWithBridgeVM, secondDisplayEnabled: Bool?
    let gamepadEnabled: Bool?
    let nestedVirtualizationEnabled: Bool?
    let cameraEnabled: Bool?
    let libraryScreenPreviewEnabled: Bool
    let experimental3DAllowed, virtioDisplayDriverInstalled, hardwareCursor, retinaResolution: Bool?
    let microphoneEnabled, networkEnabled, clipboardSyncEnabled: Bool?
    /// A saved pair only; neither folder is checked for availability.
    let sharedFolderConfigured: Bool
    let sharedFolderDirection: String?
    let additionalMacFolderCount: Int?
    let dataDiskCount, portForwardCount: Int?
    /// In the form `set port-forwards=` takes, which replaces the whole list.
    let portForwards: String?
    let installerISOConfigured: Bool?
    let durableDiskWritesEnabled, rollbackEnabled: Bool?
    let printToMac, openGuestFilesOnMac, openGuestLinksOnMac: Bool?

    init(rootURL: URL, id: String) throws {
        let saved: VMConfig
        do { saved = try NativeLibraryReader.readConfig(rootURL: rootURL, id: id) } catch let error as NativeCLIError {
            throw error
        } catch {
            // The ID is right; the file is damaged.
            throw NativeCLIError.unavailable("Cannot read this VM’s vm.json: \(error.localizedDescription)")
        }
        vmID = saved.slug.precomposedStringWithCanonicalMapping
        backendKind = saved.engineKind.rawValue
        memoryMiB = saved.memMiB
        cpuCount = saved.cpuCount
        displayWidth = saved.displayWidth
        displayHeight = saved.displayHeight
        guestResolution = HvfGuestResolutionPicker.firmwareMode(saved.guestResolution)
        commandKeyMode = saved.commandKeyMode.flatMap(HvfCommandKeyMode.init(rawValue:))?.rawValue
        installPending = saved.installPending
        startWithBridgeVM = saved.startWithBridgeVM
        secondDisplayEnabled = saved.secondDisplayEnabled
        gamepadEnabled = saved.gamepadEnabled
        nestedVirtualizationEnabled = saved.isLinux ? saved.nestedVirtualizationEnabled : nil
        cameraEnabled = saved.cameraEnabled
        libraryScreenPreviewEnabled = saved.libraryScreenPreview != nil
        experimental3DAllowed = saved.experimental3DAllowed
        virtioDisplayDriverInstalled = saved.virtioDisplayDriverInstalled
        hardwareCursor = saved.hardwareCursor
        retinaResolution = saved.retinaResolution
        microphoneEnabled = saved.microphoneEnabled
        networkEnabled = saved.networkEnabled
        clipboardSyncEnabled = saved.clipboardSyncEnabled
        sharedFolderConfigured = saved.sharedFolder != nil
        sharedFolderDirection = saved.sharedFolder.map {
            saved.isLinux ? "mac-to-linux" : ($0.toWindowsOnly ? "mac-to-windows" : "both-ways")
        }
        let hvf = saved.engineKind == .hvfEngine
        additionalMacFolderCount = hvf && !saved.isLinux && saved.sharedFolder != nil
            ? (saved.additionalWindowsFolders?.count ?? 0) : nil
        dataDiskCount = hvf ? HvfDataDisks.names(saved.dataDisks).count : nil
        let forwards = hvf ? HvfPortForwards.saved(saved.portForwards) : []
        portForwardCount = hvf ? forwards.count : nil
        portForwards = forwards.isEmpty ? nil : HvfPortForwards.text(forwards)
        installerISOConfigured = hvf && saved.isLinux ? saved.isoPath != nil : nil
        durableDiskWritesEnabled = saved.durableDiskWritesEnabled
        rollbackEnabled = saved.rollbackEnabled
        printToMac = saved.printToMac
        openGuestFilesOnMac = saved.openGuestFilesOnMac
        openGuestLinksOnMac = saved.openGuestLinksOnMac
    }

    private var devices: String {
        guard let dataDiskCount, let portForwardCount else { return "" }
        var lines = "  Data disks: \(dataDiskCount)\n  Port forwards: \(portForwardCount)\(portForwards.map { " (\($0))" } ?? "")\n"
        if let installerISOConfigured { lines += "  Installer ISO configured: \(installerISOConfigured ? "yes" : "no")\n" }
        if let count = additionalMacFolderCount, count > 0 { lines += "  Additional Mac folders copied to Windows: \(count)\n" }
        return lines
    }

    var text: String {
        "Saved settings for \(NativeCLITextValue.escaped(vmID)) (not live):\n" +
        "  CPUs: \(cpuCount.map(String.init) ?? "not set")\n" +
        "  Memory (MiB): \(memoryMiB.map(String.init) ?? "not set")\n" +
        (backendKind == BackendKind.hvfEngine.rawValue
            ? "  Startup resolution: \(guestResolution ?? "firmware setting")\n"
            : "  Display: \(displayWidth)x\(displayHeight)\n") +
        devices + "  Shared folder configured: \(sharedFolderDirection.map { "yes (\($0))" } ?? "no")\n" +
        (rollbackEnabled == true ? "  Discard changes at shutdown: on. Copy important files outside the VM before shutdown.\n" : "") +
        "Use --json for all reported settings.\n"
    }
}
