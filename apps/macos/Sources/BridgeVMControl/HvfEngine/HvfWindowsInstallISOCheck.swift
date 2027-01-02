import Foundation

/// Create looks inside the chosen file the way scripts/build-hvf-windows-scripted-source.sh does at
/// Start (an Arm installer has efi/boot/bootaa64.efi), so an x64 ISO or a file that isn't a disc image
/// is refused before it is copied and sealed into a new VM.
enum HvfWindowsInstallISOCheck {
    static let notDiskImage =
        "This file isn’t a Windows installer disc image. Choose the Windows 11 for Arm ISO from Microsoft."
    static let notArm64 = "This ISO isn’t Windows 11 for Arm. Choose the Windows 11 for Arm ISO from Microsoft."
    static let windowsInLinux = "This is a Windows ISO. Choose Install Windows or use a Linux ISO for ARM64."
    static let noWindows = "This ISO has no Windows to install. Choose the Windows 11 for Arm ISO from Microsoft."

    /// `problem` is the sentence to show, or nil for a Windows for Arm installer; then `editions` is what it holds.
    struct Result: Equatable, Sendable {
        var problem: String?
        var editions: [HvfWindowsEdition] = []
    }

    static func problem(isoPath: String) -> String? { inspect(isoPath: isoPath).problem }

    /// It attaches the image, so call it off the main thread.
    static func inspect(isoPath: String, linux: Bool = false) -> Result {
        // A file that can't be read (its drive was ejected, say) gets Create's own sentence for that.
        guard VMLibrary.isReadableRegularFile(isoPath) else { return Result(problem: HvfLinuxGuest.text(CreateFailure.isoUnreadable, linux: linux)) }
        // Attaching a file that is already open in Finder fails: read the user's own mount.
        if let mounts = mountsOfOpenImage(isoPath) { return inspect(mounts: mounts, linux: linux) }
        // Disk Arbitration wants a mount point the user owns: the user's temporary folder, as the script.
        let mountRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridgevm-iso-check-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: mountRoot, withIntermediateDirectories: true)) != nil else {
            return Result()
        }
        defer { rmdir(mountRoot.path) }
        let attach = hdiutil(["attach", "-readonly", "-nobrowse", "-noverify", "-noautoopen",
                              "-mountrandom", mountRoot.path, "-plist", isoPath])
        let entities = attach.status == 0 ? plist(attach.output)?["system-entities"] as? [[String: Any]] : nil
        guard let mounts = entities.map({ $0.compactMap { $0["mount-point"] as? String } }) else { return Result(problem: linux ? nil : notDiskImage) }
        let result = inspect(mounts: mounts, linux: linux)
        // Detach what this check attached (also an image that mounted nothing), never the user's own mount.
        if entities != nil, mounts.allSatisfy({ $0.contains("/\(mountRoot.lastPathComponent)/") }),
           let device = entities?.compactMap({ $0["dev-entry"] as? String }).min(by: { $0.count < $1.count }),
           hdiutil(["detach", device, "-quiet"]).status != 0 {
            _ = hdiutil(["detach", device, "-force", "-quiet"])
        }
        return result
    }

    private static func inspect(mounts: [String], linux: Bool) -> Result {
        guard let mount = mounts.first(where: { find("efi/boot/bootaa64.efi", in: $0) != nil }) else {
            guard linux else { return Result(problem: notArm64) }
            // Some Linux images keep their boot files in a separate EFI image. Don't reject an unknown layout.
            if mounts.contains(where: { find("efi/boot/bootx64.efi", in: $0) != nil }) {
                return Result(problem: "This ISO is for Intel or AMD PCs. Choose a Linux ISO for ARM64 (aarch64).")
            }
            return Result()
        }
        guard let image = find("sources/install.wim", in: mount) ?? find("sources/install.esd", in: mount) else {
            return Result(problem: linux ? nil : noWindows)
        }
        if linux { return Result(problem: windowsInLinux) }
        return Result(editions: HvfWindowsEdition.read(image))
    }

    /// An attached image can have no mounted volume. Never detach another process's image.
    static func mountsOfOpenImage(_ path: String) -> [String]? {
        var file = stat()
        guard stat(path, &file) == 0,
              let images = plist(hdiutil(["info", "-plist"]).output)?["images"] as? [[String: Any]] else { return nil }
        for image in images {
            var other = stat()
            guard let imagePath = image["image-path"] as? String, stat(imagePath, &other) == 0,
                  other.st_dev == file.st_dev, other.st_ino == file.st_ino else { continue }
            // Finder can replace the download while its old volume stays mounted. hdiutil still
            // prints the same path for that volume, so check which file the helper actually holds.
            guard let pid = image["hdid-pid"] as? pid_t, pid > 0,
                  HvfMediaSourceHolder.holders(of: path).contains(pid) else { continue }
            return (image["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["mount-point"] as? String }
        }
        return nil
    }

    private static func plist(_ data: Data) -> [String: Any]? {
        try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private static func find(_ path: String, in mountPoint: String) -> URL? {
        var item = URL(fileURLWithPath: mountPoint, isDirectory: true)
        for name in path.split(separator: "/") {
            guard let next = (try? FileManager.default.contentsOfDirectory(at: item, includingPropertiesForKeys: nil))?
                .first(where: { $0.lastPathComponent.lowercased() == name }) else { return nil }
            item = next
        }
        return item
    }

    private static func hdiutil(_ arguments: [String]) -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, Data()) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}
