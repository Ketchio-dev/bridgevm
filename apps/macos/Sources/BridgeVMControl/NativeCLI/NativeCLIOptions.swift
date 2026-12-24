import Foundation

struct NativeCLIOptions: Equatable {
    enum Command: Equatable { case list, inspect(String), settings(String), setResources(String, cpuCount: Int, memoryMiB: Int), setNetwork(String, enabled: Bool), setDurableDiskWrites(String, enabled: Bool), setAutoStart(String, enabled: Bool), setRetina(String, enabled: Bool), setHardwareCursor(String, enabled: Bool), setResolution(String, mode: String), setCommandKey(String, mode: String), readiness(String), status(String), start(String), changePause(String, NativeRuntimeControlRequest.Operation), stop(String), install(String), installStatus(String), installCancel(String), snapshotList(String), snapshotCreate(String), snapshotRestore(String), snapshotExport(NativeCLISnapshotExportOptions), createWindows(NativeCLICreateWindowsOptions) }
    let command: Command
    let libraryRoot: URL
    let json: Bool
    let showHelp: Bool

    static func parse(arguments: [String], defaultLibrary: URL = VMLibrary.root) throws -> Self {
        if NativeCLISnapshotExportParser.selectsCommand(arguments) { return try NativeCLISnapshotExportParser.parse(arguments: arguments, defaultLibrary: defaultLibrary) }
        if NativeCLICreateWindowsParser.selectsCommand(arguments) { return try NativeCLICreateWindowsParser.parse(arguments: arguments, defaultLibrary: defaultLibrary) }
        var positionals: [String] = []
        var library: URL?
        var json = false
        var help = false
        var resources: [String: Int] = [:]
        var toggle: (flag: String, enabled: Bool)?
        var choice: (flag: String, mode: String)?
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--library":
                guard library == nil, index + 1 < arguments.count else {
                    throw NativeCLIError.invalid("--library requires one absolute path and may appear only once.")
                }
                index += 1
                let path = arguments[index]
                guard path.hasPrefix("/"), !(path as NSString).pathComponents.contains("..") else {
                    throw NativeCLIError.invalid("--library requires an absolute path without '..'.")
                }
                library = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            case "--resolution", "--command-key":
                let choices = argument == "--resolution" ? NativeRuntimeSettingsRequest.resolutionChoices
                    : HvfCommandKeyMode.allCases.map(\.rawValue)
                guard choice == nil, index + 1 < arguments.count, choices.contains(arguments[index + 1]) else {
                    throw NativeCLIError.invalid("Choose one \(argument) value: \(choices.joined(separator: ", ")).")
                }
                index += 1
                choice = (argument, arguments[index])
            case "--cpus", "--memory-mib":
                guard resources[argument] == nil, index + 1 < arguments.count, let value = Int(arguments[index + 1]) else {
                    throw NativeCLIError.invalid("\(argument) requires one integer and may appear only once.")
                }
                resources[argument] = value
                index += 1
            case "--network", "--durable-disk-writes", "--auto-start", "--retina", "--hardware-cursor":
                guard toggle == nil, index + 1 < arguments.count, ["on", "off"].contains(arguments[index + 1]) else {
                    throw NativeCLIError.invalid("\(argument) requires on or off and cannot be repeated or combined with another toggle.")
                }
                index += 1
                toggle = (argument, arguments[index] == "on")
            case "--json":
                guard !json else { throw NativeCLIError.invalid("--json may appear only once.") }
                json = true
            case "--help", "-h": help = true
            default:
                guard !argument.hasPrefix("-") else {
                    throw NativeCLIError.invalid("Unknown option: \(argument). Run `bridgevm app --help`.")
                }
                positionals.append(argument)
            }
            index += 1
        }
        let setting: (flag: String, command: (String, Bool) -> Command)? = switch positionals.first {
        case "set-network": ("--network", Command.setNetwork)
        case "set-durable-disk-writes": ("--durable-disk-writes", Command.setDurableDiskWrites)
        case "set-auto-start": ("--auto-start", Command.setAutoStart)
        case "set-retina": ("--retina", Command.setRetina)
        case "set-hardware-cursor": ("--hardware-cursor", Command.setHardwareCursor)
        default: nil
        }
        let modeSetting: (flag: String, command: (String, String) -> Command)? = switch positionals.first {
        case "set-resolution": ("--resolution", Command.setResolution)
        case "set-command-key": ("--command-key", Command.setCommandKey)
        default: nil
        }
        if help, setting != nil || modeSetting != nil || positionals.first == "set-resources" {
            return Self(command: .list, libraryRoot: library ?? defaultLibrary, json: json, showHelp: true)
        }
        if let (flag, command) = modeSetting {
            guard positionals.count == 2, NativeLibraryReader.isCanonicalID(positionals[1]),
                  resources.isEmpty, toggle == nil, let choice, choice.flag == flag else {
                throw NativeCLIError.invalid("Expected \(positionals[0]) ID \(flag) MODE.")
            }
            return Self(command: command(positionals[1], choice.mode),
                        libraryRoot: library ?? defaultLibrary, json: json, showHelp: false)
        }
        if let choice { throw NativeCLIError.invalid("Unexpected option: \(choice.flag).") }
        if let (flag, command) = setting {
            guard positionals.count == 2, NativeLibraryReader.isCanonicalID(positionals[1]),
                  resources.isEmpty, let toggle, toggle.flag == flag else {
                throw NativeCLIError.invalid("Expected \(positionals[0]) ID \(flag) on|off.")
            }
            return Self(command: command(positionals[1], toggle.enabled),
                        libraryRoot: library ?? defaultLibrary, json: json, showHelp: false)
        }
        if let toggle { throw NativeCLIError.invalid("Unexpected option: \(toggle.flag).") }
        if positionals.first == "set-resources" || !resources.isEmpty {
            guard positionals.count == 2, positionals[0] == "set-resources", NativeLibraryReader.isCanonicalID(positionals[1]),
                  let cpus = resources["--cpus"], let memory = resources["--memory-mib"] else {
                throw NativeCLIError.invalid("Expected set-resources ID --cpus N --memory-mib N.")
            }
            return Self(command: .setResources(positionals[1], cpuCount: cpus, memoryMiB: memory),
                        libraryRoot: library ?? defaultLibrary, json: json, showHelp: help)
        }
        return Self(command: try Command.parse(positionals: positionals, help: help), libraryRoot: library ?? defaultLibrary, json: json, showHelp: help || arguments.isEmpty)
    }
}

extension NativeCLIOptions.Command {
    static func parse(positionals: [String], help: Bool) throws -> Self {
        if positionals.isEmpty || positionals == ["list"] { return .list }
        guard let verb = positionals.first, ["inspect", "settings", "readiness", "status", "start", "pause", "resume", "suspend", "stop", "install", "install-status", "install-cancel", "snapshot-list", "snapshot-create", "snapshot-restore"].contains(verb),
              positionals.count == 2 || (help && positionals.count == 1) else {
            throw NativeCLIError.invalid("Expected a supported command and a VM ID. Run `bridgevm app --help`.")
        }
        let id = positionals.count == 2 ? positionals[1] : ""
        guard (help && id.isEmpty && positionals.count == 1) || NativeLibraryReader.isCanonicalID(id) else {
            throw NativeCLIError.invalid(NativeLibraryReader.notAnID(id))
        }
        return make(verb: verb, id: id)
    }
}

extension NativeCLIOptions.Command {
    static func make(verb: String, id: String) -> Self {
        selected(verb: verb, id: id)
    }
}

extension NativeCLIOptions.Command {
    static func selected(verb: String, id: String) -> Self {
        switch verb {
        case "inspect": return .inspect(id)
        case "settings": return .settings(id)
        case "readiness": return .readiness(id)
        case "snapshot-list": return .snapshotList(id)
        case "install", "install-status", "install-cancel", "snapshot-create", "snapshot-restore":
            return lifecycle(verb: verb, id: id)
        case "start": return .start(id)
        case "pause": return .changePause(id, .pause)
        case "resume": return .changePause(id, .resume)
        case "suspend": return .changePause(id, .suspend)
        case "stop": return .stop(id)
        default: return .status(id)
        }
    }
}

extension NativeCLIOptions.Command {
    static func lifecycle(verb: String, id: String) -> Self {
        switch verb {
        case "install": return .install(id)
        case "install-status": return .installStatus(id)
        case "install-cancel": return .installCancel(id)
        case "snapshot-create": return .snapshotCreate(id)
        default: return .snapshotRestore(id)
        }
    }
}

extension NativeCLIOptions {
    /// The library folder itself may be a symlink (VMs moved to another drive). The readers open it without
    /// following links, so it is resolved once here, as the runtime commands resolve it; entries inside it
    /// are still never followed.
    func resolvingLibrarySymlinks() -> Self {
        Self(command: command, libraryRoot: libraryRoot.standardizedFileURL.resolvingSymlinksInPath(),
             json: json, showHelp: showHelp)
    }
}
