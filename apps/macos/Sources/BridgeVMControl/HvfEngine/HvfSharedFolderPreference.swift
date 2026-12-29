import Foundation

/// A library VM's Mac folder and the guest path it appears at.
struct HvfSharedFolderSelection: Equatable {
    var hostPath: String
    var guestPath: String
    var toWindowsOnly = false
}

extension VMLibrary {
    /// Destination reservation protects IDs, not folder names. Hold from the share scan through
    /// publication so concurrent creation workers in this app cannot choose the same folder.
    static let windowsShareRegistrationLock = NSRecursiveLock()
}

extension VMConfig {
    /// New registrations only: allocating a name does not touch the user's home directory.
    mutating func enableNewWindowsShare(otherRegistrations: [VMConfig],
        home: URL = FileManager.default.homeDirectoryForCurrentUser, toWindowsOnly: Bool = false) {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let safeName = cleaned == "." || cleaned == ".." ? slug : cleaned
        let parent = Self.sharedFoldersParent(home: home)
        let occupied = Set(otherRegistrations.flatMap {
            [$0.shareHostPath].compactMap { $0 } + ($0.additionalWindowsFolders ?? []).map(\.hostPath)
        }.map(Self.sharePathKey))
        var component = safeName
        var suffix = 2
        while occupied.contains(Self.sharePathKey(parent.appendingPathComponent(component, isDirectory: true).path)) {
            component = "\(safeName) \(suffix)"
            suffix += 1
        }
        // Registrations, not disk contents, own names: deleting a VM frees its folder for reuse.
        setSharedFolder(.init(hostPath: parent.appendingPathComponent(component, isDirectory: true).path,
                              guestPath: "C:\\bridgevm-share", toWindowsOnly: toWindowsOnly))
        createSharedFolderOnStart = true
    }

    /// The folder that holds new VMs' default shared folders.
    static func sharedFoldersParent(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("BridgeVM Shared Folders", isDirectory: true)
    }

    private static func sharePathKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    var shareHostPath: String? { windowsCopyFolder?.hostPath ?? sharedFolderHostPath }
    var shareGuestPath: String? { windowsCopyFolder?.guestPath ?? sharedFolderGuestPath }

    /// nil unless vm.json holds both halves. An incomplete hand-edited pair still reaches the
    /// launch config, where readiness refuses it instead of sharing anything else.
    var sharedFolder: HvfSharedFolderSelection? {
        guard let host = shareHostPath, let guest = shareGuestPath else { return nil }
        return HvfSharedFolderSelection(hostPath: host, guestPath: guest, toWindowsOnly: windowsCopyFolder != nil)
    }

    mutating func setSharedFolder(_ selection: HvfSharedFolderSelection?) {
        if selection == nil { additionalWindowsFolders = nil }
        if let selection, selection.toWindowsOnly {
            windowsCopyFolder = .init(hostPath: selection.hostPath, guestPath: selection.guestPath)
            sharedFolderHostPath = nil
            sharedFolderGuestPath = nil
        } else {
            windowsCopyFolder = nil
            sharedFolderHostPath = selection?.hostPath
            sharedFolderGuestPath = selection?.guestPath
        }
    }
}

extension HvfEngineConfig {
    static let shareUnavailableMessage = "Folder sharing is off for this start because the shared folder is unavailable. Choose the folder again in Settings."

    /// A launch-only copy: never clears or rewrites the saved preference.
    func preparingSharedFolder(diagnostic: (String) -> Void) -> HvfEngineConfig {
        var launch = self
        guard let host = shareHostDir, host.hasPrefix("/"), shareGuestDir?.isEmpty == false else { return launch }
        do {
            if libraryContext?.config.createSharedFolderOnStart == true {
                try FileManager.default.createDirectory(atPath: host, withIntermediateDirectories: true, attributes: nil)
            }
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: host, isDirectory: &directory), !directory.boolValue {
                throw CocoaError(.fileWriteFileExists)
            }
        } catch {
            launch.shareHostDir = nil
            launch.shareGuestDir = nil
            diagnostic(Self.shareUnavailableMessage)
        }
        return launch
    }

    /// The shared folder's name while its Mac folder is missing or unreachable (an unplugged drive, a
    /// deleted folder). Such a VM still starts with that same folder: the runtime shares it once it
    /// appears (HvfShareRootNotice tells the user).
    func missingShareFolder(fileManager: FileManager = .default) -> String? {
        guard let host = shareHostDir, host.hasPrefix("/"), shareGuestDir?.isEmpty == false,
              !fileManager.fileExists(atPath: host) else { return nil }
        return (host as NSString).lastPathComponent
    }
}

/// New VMs have a dedicated default; existing registrations are never migrated. A saved folder
/// that is missing at launch is still the one shared once it appears; no other folder is substituted for it.
extension HvfEngineSession {
    var defaultShareGuestDir: String { isLinuxGuest ? HvfLinuxGuest.sharedFolderPath : "C:\\bridgevm-share" }

    var sharedFolderPath: String? {
        guard let host = config.shareHostDir, host.hasPrefix("/"), config.shareGuestDir?.isEmpty == false else { return nil }
        return host
    }

    var canOpenWindowsShare: Bool {
        guard case .connected = connectionState else { return false }
        return !isLinuxGuest && sharedFolderPath != nil && guestOpenShare && serviceStarted && !pause.holdsInput
    }

    func revealSharedFolder(at path: String) -> String? {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else {
            return "The shared folder “\((path as NSString).lastPathComponent)” is unavailable. Check the Mac folder path or reconnect its drive."
        }
        revealInFinder(URL(fileURLWithPath: path, isDirectory: true))
        return nil
    }

    /// vm.json's pair for a library VM after the attempt (the selection itself otherwise), plus any message.
    func applySharedFolderSelection(_ selection: HvfSharedFolderSelection?,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) })
        -> (selection: HvfSharedFolderSelection?, message: String?) {
        guard persistsLibraryPreferences else {
            config.shareHostDir = selection?.hostPath
            config.shareGuestDir = selection?.guestPath
            config.shareToWindowsOnly = selection?.toWindowsOnly == true
            return (selection, nil)
        }
        let message = saveSharedFolderPreference(selection, publish: publish)
        return (config.libraryContext?.config.sharedFolder, message)
    }

    /// nil stops sharing. Like launch, a selection may name a Mac folder that is missing for now (a new
    /// VM's default before its first start, an unplugged drive); a path to a file is refused.
    func saveSharedFolderPreference(_ selection: HvfSharedFolderSelection?,
        publish: RegistrationPublish = { VMRegistrationWriter.commit($0, to: $1) },
        home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        guard persistsLibraryPreferences else { return nil }
        if let selection {
            if let message = selection.conflict(with: config.additionalWindowsFolders) { return message }
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: selection.hostPath, isDirectory: &isDirectory)
            guard selection.hostPath.hasPrefix("/"), !exists || isDirectory.boolValue,
                  !selection.guestPath.trimmingCharacters(in: .whitespaces).isEmpty else {
                return isLinuxGuest ? "Enter the full path to a Mac folder."
                    : "Enter the full path to a Mac folder and a destination path in Windows."
            }
        }
        // A folder in BridgeVM's own Shared Folders folder (a new VM's default, saved again after sharing
        // was turned off and on) is still created at start; a folder the user chose elsewhere never is.
        let ownFolder = selection.map {
            URL(fileURLWithPath: $0.hostPath).deletingLastPathComponent().standardizedFileURL.path
                == VMConfig.sharedFoldersParent(home: home).standardizedFileURL.path
        } ?? false
        return saveLibraryPreference("Shared folder", publish: publish) {
            if $0.shareHostPath != selection?.hostPath { $0.createSharedFolderOnStart = ownFolder ? true : nil }
            $0.setSharedFolder(selection)
        }
    }

    /// Runtime-view Start launches only what vm.json holds, so a typed but unsaved pair is
    /// saved first. Returns nil when the start may proceed, otherwise why it may not.
    func saveSharedFolderBeforeStart(_ visible: HvfSharedFolderSelection?) -> String? {
        guard persistsLibraryPreferences, let saved = config.libraryContext?.config,
              visible?.hostPath != saved.shareHostPath || visible?.guestPath != saved.shareGuestPath
                || (visible?.toWindowsOnly == true) != (saved.windowsCopyFolder != nil) else { return nil }
        let result = applySharedFolderSelection(visible)
        guard result.selection == visible else {
            return result.message ?? "Couldn’t save the shared folder. Check the folder settings and try starting again."
        }
        return result.message
    }
}
