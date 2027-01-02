import Foundation

struct NativeCLIOptions: Equatable {
    enum Command: Equatable { case list, windowsEditions(String), backupVerify(URL), inspect(String), settings(String), set(String, NativeRuntimeSetting), readiness(String), status(String), start(String), restart(String), changePause(String, NativeRuntimeCall.Pause), stop(String, force: Bool), install(String), installStatus(String), installCancel(String), snapshotList(String), snapshotVerify(String, snapshot: String), snapshotCreate(String, name: String? = nil), snapshotLive(String, name: String?), snapshotRestore(String, snapshot: String? = nil), snapshotRename(String, snapshot: String, name: String), snapshotExport(NativeCLISnapshotExportOptions), dataDiskList(String), dataDiskExport(String, String, URL), createWindows(NativeCLICreateWindowsOptions), importDisk(FirstRunImport.Inputs) }
    let command: Command
    let libraryRoot: URL
    let json: Bool
    let showHelp: Bool

    static func parse(arguments: [String], defaultLibrary: URL = VMLibrary.root) throws -> Self {
        if arguments.isEmpty || arguments.contains("--help") || arguments.contains("-h") {
            return Self(command: .list, libraryRoot: defaultLibrary, json: false, showHelp: true)
        }
        if NativeCLICreateWindowsParser.selectsCommand(arguments) { return try NativeCLICreateWindowsParser.parse(arguments: arguments, defaultLibrary: defaultLibrary) }
        var positionals: [String] = []
        var library: URL?
        var snapshot: String?, snapshotName: String?
        var json = false, force = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--library":
                guard library == nil, index + 1 < arguments.count else {
                    throw NativeCLIError.invalid("--library requires one absolute path and may appear only once.")
                }
                index += 1
                library = try absolute(arguments[index], label: "--library")
            case "--json":
                guard !json else { throw NativeCLIError.invalid("--json may appear only once.") }
                json = true
            case "--name" where ["snapshot-create", "snapshot-live", "snapshot-rename"].contains(positionals.first ?? ""):
                guard snapshotName == nil, index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") else {
                    throw NativeCLIError.invalid("Use --name once with a snapshot title.")
                }
                index += 1
                snapshotName = arguments[index]
            case "--snapshot" where ["snapshot-restore", "snapshot-rename", "snapshot-verify", "snapshot-export"].contains(positionals.first ?? ""):
                guard snapshot == nil, index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") else {
                    throw NativeCLIError.invalid("Use --snapshot once with an ID from snapshot-list.")
                }
                index += 1
                snapshot = arguments[index]
            case "--force" where !force && arguments.contains("stop"): force = true
            default:
                guard !argument.hasPrefix("-") else {
                    throw NativeCLIError.invalid("Unknown option: \(argument). Run `bridgevm app --help`.")
                }
                positionals.append(argument)
            }
            index += 1
        }
        let libraryRoot = library ?? defaultLibrary
        return Self(command: try Command.parse(positionals: positionals, libraryPath: libraryRoot.path, force: force, snapshot: snapshot, snapshotName: snapshotName),
                    libraryRoot: libraryRoot, json: json, showHelp: false)
    }
}

extension NativeCLIOptions.Command {
    static func parse(positionals: [String], libraryPath: String, force: Bool = false, snapshot: String? = nil, snapshotName: String? = nil) throws -> Self {
        guard !force || positionals.first == "stop" else { throw NativeCLIError.invalid("--force is only for stop.") }
        if positionals == ["list"] { return .list }
        if positionals.first == "backup-verify" {
            guard positionals.count == 2 else { throw NativeCLIError.invalid("Expected backup-verify ABSOLUTE_FOLDER.") }
            return .backupVerify(try NativeCLIOptions.absolute(positionals[1], label: "Backup folder"))
        }
        if positionals.first == "windows-editions" {
            guard positionals.count == 2 else { throw NativeCLIError.invalid("Expected windows-editions ABSOLUTE_ISO_PATH.") }
            return .windowsEditions(try NativeCLICreateWindowsParser.isoPath(positionals[1]))
        }
        guard let verb = positionals.first, ["inspect", "settings", "set", "readiness", "status", "start", "restart", "pause", "resume", "suspend", "stop", "install", "install-status", "install-cancel", "snapshot-list", "snapshot-verify", "snapshot-create", "snapshot-live", "snapshot-restore", "snapshot-rename", "snapshot-export", "data-disk-list", "data-disk-export"].contains(verb) else {
            throw NativeCLIError.invalid("Unknown command. Run `bridgevm app --help`.")
        }
        guard positionals.count > 1 else {
            throw NativeCLIError.invalid("\(verb) needs a VM ID. Run `bridgevm app list\(NativeCLITextValue.libraryOption(libraryPath))` to find it.")
        }
        let id = positionals[1]
        guard NativeLibraryReader.isCanonicalID(id) else {
            throw NativeCLIError.invalid(NativeLibraryReader.notAnID(id, libraryPath: libraryPath))
        }
        if verb == "set" { return .set(id, try .parse(positionals.dropFirst(2))) }
        if verb == "data-disk-export" {
            guard positionals.count == 4, HvfDataDisks.names([positionals[2]]).first != nil else {
                throw NativeCLIError.invalid("Expected data-disk-export ID DISK_ID FOLDER. Use an exact ID from data-disk-list.")
            }
            return .dataDiskExport(id, positionals[2], try NativeCLIOptions.absolute(positionals[3], label: "FOLDER"))
        }
        if verb == "snapshot-export" {
            guard positionals.count == 3 else { throw NativeCLIError.invalid("Expected snapshot-export ID FOLDER.") }
            let output = try NativeCLIOptions.absolute(positionals[2], label: "FOLDER")
            guard output.path != "/" else { throw NativeCLIError.invalid("FOLDER must name an export directory.") }
            if snapshot == "" { throw NativeCLIError.invalid("Use --snapshot with an ID from snapshot-list.") }
            return .snapshotExport(.init(id: id, output: output, snapshotID: snapshot))
        }
        guard positionals.count == 2 else {
            throw NativeCLIError.invalid("\(verb) takes only a VM ID. Run `bridgevm app --help`.")
        }
        switch verb {
        case "inspect": return .inspect(id)
        case "settings": return .settings(id)
        case "readiness": return .readiness(id)
        case "snapshot-list": return .snapshotList(id)
        case "data-disk-list": return .dataDiskList(id)
        case "snapshot-verify":
            guard let snapshot, !snapshot.isEmpty else {
                throw NativeCLIError.invalid("Use snapshot-verify ID --snapshot SNAPSHOT_ID with an ID from snapshot-list.")
            }
            return .snapshotVerify(id, snapshot: snapshot)
        case "snapshot-create": return .snapshotCreate(id, name: snapshotName)
        case "snapshot-live": return .snapshotLive(id, name: snapshotName)
        case "snapshot-restore": return .snapshotRestore(id, snapshot: snapshot)
        case "snapshot-rename":
            guard let snapshot, !snapshot.isEmpty, let snapshotName else {
                throw NativeCLIError.invalid("Use snapshot-rename ID --snapshot SNAPSHOT_ID --name TITLE.")
            }
            return .snapshotRename(id, snapshot: snapshot, name: snapshotName)
        case "install": return .install(id)
        case "install-status": return .installStatus(id)
        case "install-cancel": return .installCancel(id)
        case "start": return .start(id)
        case "restart": return .restart(id)
        case "pause": return .changePause(id, .pause)
        case "resume": return .changePause(id, .resume)
        case "suspend": return .changePause(id, .suspend)
        case "stop": return .stop(id, force: force)
        default: return .status(id)
        }
    }
}

extension NativeCLIOptions {
    static func absolute(_ path: String, label: String) throws -> URL {
        guard path.hasPrefix("/"), !(path as NSString).pathComponents.contains("..") else {
            throw NativeCLIError.invalid("\(label) requires an absolute path without '..'.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// The library folder itself may be a symlink (VMs moved to another drive). The readers open it without
    /// following links, so it is resolved once here, as the runtime commands resolve it; entries inside it
    /// are still never followed.
    func resolvingLibrarySymlinks() -> Self {
        Self(command: command, libraryRoot: libraryRoot.standardizedFileURL.resolvingSymlinksInPath(),
             json: json, showHelp: showHelp)
    }
}
