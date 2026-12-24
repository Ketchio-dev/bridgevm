import Foundation

struct NativeCLIOptions: Equatable {
    enum Command: Equatable { case list, inspect(String), settings(String), set(String, NativeRuntimeSetting), readiness(String), status(String), start(String), changePause(String, NativeRuntimeControlRequest.Operation), stop(String), install(String), installStatus(String), installCancel(String), snapshotList(String), snapshotCreate(String), snapshotRestore(String), snapshotExport(NativeCLISnapshotExportOptions), createWindows(NativeCLICreateWindowsOptions) }
    let command: Command
    let libraryRoot: URL
    let json: Bool
    let showHelp: Bool

    static func parse(arguments: [String], defaultLibrary: URL = VMLibrary.root) throws -> Self {
        if NativeCLICreateWindowsParser.selectsCommand(arguments) { return try NativeCLICreateWindowsParser.parse(arguments: arguments, defaultLibrary: defaultLibrary) }
        var positionals: [String] = []
        var library: URL?
        var json = false
        var help = false
        var values: [String: String] = [:]
        let valueFlags = ["--cpus", "--memory-mib"] + NativeRuntimeSetting.names.map { "--" + $0 }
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
            case _ where valueFlags.contains(argument):
                guard values[argument] == nil, index + 1 < arguments.count else {
                    throw NativeCLIError.invalid("\(argument) requires one value and may appear only once.")
                }
                index += 1
                values[argument] = arguments[index]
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
        if let verb = positionals.first, let name = NativeRuntimeSetting.names.first(where: { verb == "set-" + $0 }) {
            if help { return Self(command: .list, libraryRoot: library ?? defaultLibrary, json: json, showHelp: true) }
            guard positionals.count == 2, NativeLibraryReader.isCanonicalID(positionals[1]) else {
                throw NativeCLIError.invalid("Expected \(verb) and one VM ID. Run `bridgevm app --help`.")
            }
            return Self(command: .set(positionals[1], try .parse(name: name, values: values)),
                        libraryRoot: library ?? defaultLibrary, json: json, showHelp: false)
        }
        if let flag = values.keys.first { throw NativeCLIError.invalid("Unexpected option: \(flag).") }
        return Self(command: try Command.parse(positionals: positionals, help: help), libraryRoot: library ?? defaultLibrary, json: json, showHelp: help || arguments.isEmpty)
    }
}

extension NativeCLIOptions.Command {
    static func parse(positionals: [String], help: Bool) throws -> Self {
        if positionals.isEmpty || positionals == ["list"] || (help && positionals.first == "snapshot-export") { return .list }
        if positionals.first == "snapshot-export" {
            guard positionals.count == 3 else { throw NativeCLIError.invalid("Expected snapshot-export ID OUTPUT. Use --cli --help.") }
            guard NativeLibraryReader.isCanonicalID(positionals[1]) else {
                throw NativeCLIError.invalid(NativeLibraryReader.notAnID(positionals[1]))
            }
            let output = try NativeCLIOptions.absolute(positionals[2], label: "OUTPUT")
            guard output.path != "/" else { throw NativeCLIError.invalid("OUTPUT must name an export directory.") }
            return .snapshotExport(.init(id: positionals[1], output: output))
        }
        guard let verb = positionals.first, ["inspect", "settings", "readiness", "status", "start", "pause", "resume", "suspend", "stop", "install", "install-status", "install-cancel", "snapshot-list", "snapshot-create", "snapshot-restore"].contains(verb),
              positionals.count == 2 || (help && positionals.count == 1) else {
            throw NativeCLIError.invalid("Expected a supported command and a VM ID. Run `bridgevm app --help`.")
        }
        let id = positionals.count == 2 ? positionals[1] : ""
        guard (help && id.isEmpty && positionals.count == 1) || NativeLibraryReader.isCanonicalID(id) else {
            throw NativeCLIError.invalid(NativeLibraryReader.notAnID(id))
        }
        switch verb {
        case "inspect": return .inspect(id)
        case "settings": return .settings(id)
        case "readiness": return .readiness(id)
        case "snapshot-list": return .snapshotList(id)
        case "snapshot-create": return .snapshotCreate(id)
        case "snapshot-restore": return .snapshotRestore(id)
        case "install": return .install(id)
        case "install-status": return .installStatus(id)
        case "install-cancel": return .installCancel(id)
        case "start": return .start(id)
        case "pause": return .changePause(id, .pause)
        case "resume": return .changePause(id, .resume)
        case "suspend": return .changePause(id, .suspend)
        case "stop": return .stop(id)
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
