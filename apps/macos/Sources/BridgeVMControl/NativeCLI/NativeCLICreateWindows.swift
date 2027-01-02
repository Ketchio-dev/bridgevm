import Foundation
import Darwin

extension NativeCLI {
    static func executeCreateWindows(_ request: NativeCLICreateWindowsOptions, _ cli: NativeCLIOptions) throws -> Int32 {
        // Before the driver download and the copy, not at install time.
        // Wrong or unreadable media is invalid input (exit 2): nothing was created.
        guard let inspected = HvfMediaFileVersion(resolving: request.isoPath) else {
            throw NativeCLIError.invalid(CreateFailure.isoUnreadable)
        }
        let editions = try NativeCLICreateWindows.editions(in: request.isoPath)
        let edition = try NativeCLICreateWindows.edition(request.edition, index: request.editionIndex, in: editions)
        let drivers: HvfWindowsDriverPayloadFetch.Prepared
        do {
            drivers = try HvfWindowsDriverPayloadFetch.prepare { percent in
                if percent % 10 == 0 { write("Downloading Windows drivers (about 95 MB, once): \(percent)%\n", to: .standardError) }
            }
        } catch {
            throw NativeCLIError.unavailable((error as? HvfWindowsDriverPayloadFetch.Failure)?.message ?? error.localizedDescription)
        }
        write("Copying the ISO into the new VM.\n", to: .standardError)
        let result = try NativeCLICreateWindows.create(request, edition: edition, drivers: drivers,
                                                       inspectedISO: inspected, libraryRoot: cli.libraryRoot)
        try output(result, json: cli.json, text: result.text(libraryRoot: cli.libraryRoot))
        return 0
    }
}

enum NativeCLICreateWindows {
    static let unreadableEditions = "BridgeVM can’t read the editions in this ISO. To install the first image, omit --edition and --edition-index."

    static func editions(in path: String) throws -> [HvfWindowsEdition] {
        let iso = HvfWindowsInstallISOCheck.inspect(isoPath: path)
        if let problem = iso.problem { throw NativeCLIError.invalid(problem) }
        return iso.editions
    }

    /// Use the WIM image number, not its position in the list. Keep the name too so Setup
    /// still checks the selected image when the ISO is mounted again.
    static func edition(_ name: String?, index: Int? = nil, in editions: [HvfWindowsEdition]) throws -> HvfWindowsEdition? {
        guard name != nil || index != nil else { return nil }
        guard !editions.isEmpty else { throw NativeCLIError.invalid(unreadableEditions) }
        if let index {
            let matches = editions.filter { $0.index == index }
            guard matches.count == 1, let image = matches.first else {
                throw NativeCLIError.invalid("This ISO has no unique image \(index). Check the numbers with windows-editions.")
            }
            return image
        }
        guard let name else { return nil }
        let matches = editions.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let label = NativeCLITextValue.escaped(name)
        guard matches.count < 2 else {
            let choices = matches.map { String($0.index) }.joined(separator: ", ")
            throw NativeCLIError.invalid("More than one image is named “\(label)”. Use --edition-index (\(choices)) or choose an image in BridgeVM’s Edition menu.")
        }
        guard let edition = matches.first else {
            let choices = editions.map { NativeCLITextValue.escaped($0.name) }.joined(separator: ", ")
            throw NativeCLIError.invalid("This ISO has no edition “\(label)”. It has: \(choices).")
        }
        return edition
    }

    static func create(_ request: NativeCLICreateWindowsOptions, edition: HvfWindowsEdition? = nil, drivers: HvfWindowsDriverPayloadFetch.Prepared,
                       inspectedISO: HvfMediaFileVersion? = nil, libraryRoot: URL) throws -> NativeCLICreateWindowsOutput {
        if let refusal = VMLibrary.storageLocationRefusal(request.storageDir, libraryRoot: libraryRoot) {
            throw NativeCLIError.unavailable(refusal)
        }
        let saved = try requireCreated(VMLibrary.createWindowsHVFInstall(name: request.name, isoPath: request.isoPath, edition: edition,
            diskGiB: request.diskGiB, drivers: drivers, inspectedISO: inspectedISO, storageDir: request.storageDir,
            width: request.resolution.width, height: request.resolution.height,
            guestResolution: request.resolution.text, memMiB: request.memoryMiB, cpuCount: request.cpuCount,
            networkEnabled: request.networkEnabled, shareClipboard: request.shareClipboard,
            shareFolder: request.shareFolder, shareToWindowsOnly: request.shareToWindowsOnly, libraryRoot: libraryRoot))
        return NativeCLICreateWindowsOutput(id: saved.slug.precomposedStringWithCanonicalMapping, displayName: saved.displayName,
            backendKind: saved.backendKind, bootMode: saved.bootMode ?? "", installPending: true,
            cpuCount: request.cpuCount, memoryMiB: request.memoryMiB, diskGiB: request.diskGiB,
            resolution: request.resolution.text, networkEnabled: request.networkEnabled)
    }

    static func requireCreated(_ outcome: HVFCreationOutcome?) throws -> VMConfig {
        switch outcome {
        case .created(let config): return config
        case .publishedButUnsynced(let config, _):
            throw NativeCLIError.unavailable("VM files and registration were preserved, but durable saving was not confirmed. Do not recreate; inspect the library entry: \(config.slug)")
        case .refused(let message):
            throw NativeCLIError.unavailable(message)
        case nil:
            throw NativeCLIError.unavailable(WindowsFileFailureFeedback.publication)
        }
    }
}

struct NativeCLICreateWindowsOutput: Encodable, Equatable {
    let schema = "bridgevm.app-create-windows.v3"
    let id: String
    let displayName: String
    let backendKind: String
    let bootMode: String
    let installPending: Bool
    let cpuCount: Int
    let memoryMiB: Int
    let diskGiB: Int
    let resolution: String
    let networkEnabled: Bool

    func text(libraryRoot: URL) -> String {
        "Created \(displayName) (\(id)): \(cpuCount) CPUs, \(memoryMiB) MiB memory, \(diskGiB) GiB disk, \(resolution).\n"
            + "Next, with BridgeVM open for this library: bridgevm app install \(NativeCLITextValue.target(id, libraryPath: libraryRoot.path))\n"
    }
}

struct NativeCLICreateWindowsOptions: Equatable {
    struct Resolution: Equatable {
        let width: Int
        let height: Int
        var text: String { "\(width)x\(height)" }
    }

    let name: String
    let isoPath: String
    let diskGiB: Int
    let memoryMiB: Int
    let cpuCount: Int
    let resolution: Resolution
    let networkEnabled: Bool
    var edition: String?
    var editionIndex: Int?
    var shareClipboard = true
    var shareFolder = true
    var shareToWindowsOnly = false
    var storageDir: URL?

    static let diskChoices = [64, 96, 128, 256, 512]
    static let memoryChoices = [2_048, 4_096, 6_144, 8_192, 12_288, 16_384, 24_576, 32_768]
    static let resolutions = [
        "1280x800": Resolution(width: 1280, height: 800),
        "1440x900": Resolution(width: 1440, height: 900),
        "1920x1080": Resolution(width: 1920, height: 1080),
        "2560x1440": Resolution(width: 2560, height: 1440),
    ]
}

enum NativeCLICreateWindowsParser {
    private static let commands = ["create-windows", "create-linux", "import-windows", "import-linux"]

    static func selectsCommand(_ arguments: [String]) -> Bool {
        var skipValue = false
        for argument in arguments {
            if skipValue { skipValue = false; continue }
            if argument == "--library" { skipValue = true; continue }
            if argument == "--json" { continue }
            return commands.contains(argument)
        }
        return false
    }

    static func parse(arguments: [String], defaultLibrary: URL,
                      hostCPU: Int = ProcessInfo.processInfo.activeProcessorCount,
                      hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory) throws -> NativeCLIOptions {
        var name: String?, iso: String?, edition: String?, editionIndex: Int?, library: URL?
        var command: String?, diskPath: String?, varsPath: String?, storageDir: URL?
        // The Create sheet's recommendation: 6 GiB, or 4 GiB on an 8 GiB Mac.
        let maximumCPUs = max(1, hostCPU - 1)
        var cpus = min(VMResourceLimits.defaultCPU, maximumCPUs)
        let hostMemory = CreateVMMemoryOptions(hostBytes: hostMemoryBytes)
        var disk = 64, memory = hostMemory.recommendedMiB
        var resolution = NativeCLICreateWindowsOptions.resolutions["1440x900"]!
        var json = false, index = 0
        var seen = Set<String>()
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case _ where command == nil && commands.contains(argument): command = argument
            case "--disk" where command == "import-windows" || command == "import-linux": diskPath = try value(argument, arguments, index: &index, seen: &seen)
            case "--vars" where command == "import-windows" || command == "import-linux": varsPath = try value(argument, arguments, index: &index, seen: &seen)
            case "--iso" where command == "create-windows" || command == "create-linux": iso = try value(argument, arguments, index: &index, seen: &seen)
            case "--edition" where command == "create-windows": edition = try value(argument, arguments, index: &index, seen: &seen)
            case "--edition-index" where command == "create-windows": editionIndex = try integer(argument, arguments, index: &index, seen: &seen)
            case "--disk-gib" where command == "create-windows" || command == "create-linux": disk = try integer(argument, arguments, index: &index, seen: &seen)
            case "--memory-mib": memory = try integer(argument, arguments, index: &index, seen: &seen)
            case "--cpus": cpus = try integer(argument, arguments, index: &index, seen: &seen)
            case "--resolution" where command == "create-windows":
                let text = try value(argument, arguments, index: &index, seen: &seen)
                guard let selected = NativeCLICreateWindowsOptions.resolutions[text] else {
                    throw NativeCLIError.invalid("Unsupported --resolution value.")
                }
                resolution = selected
            case "--location":
                let path = try value(argument, arguments, index: &index, seen: &seen)
                storageDir = try NativeCLIOptions.absolute(path, label: argument).resolvingSymlinksInPath()
            case "--library":
                let path = try value(argument, arguments, index: &index, seen: &seen)
                guard absolute(path) else { throw NativeCLIError.invalid("--library requires an absolute path without '..'.") }
                library = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            case "--json": try once(argument, seen: &seen); json = true
            case "--no-network", "--no-clipboard", "--no-shared-folder": try once(argument, seen: &seen)
            case "--share-to-windows" where command == "create-windows" || command == "import-windows":
                try once(argument, seen: &seen)
            case "--fetch-drivers" where command == "create-windows": break // scripts for 0.1 pass it; every VM gets the drivers now
            default:
                guard !argument.hasPrefix("-"), name == nil else {
                    throw NativeCLIError.invalid("Unknown or duplicate \(command ?? "Windows") argument. Run `bridgevm app --help`.")
                }
                name = argument
            }
            index += 1
        }
        guard let command else { throw NativeCLIError.invalid("Expected create-windows, create-linux, import-windows or import-linux.") }
        guard let name, VMLibrary.normalizedVMName(name) == name else {
            throw NativeCLIError.invalid("Enter a short VM name without surrounding whitespace or control characters.")
        }
        if let refusal = VMLibrary.storageLocationRefusal(storageDir, libraryRoot: library ?? defaultLibrary) {
            throw NativeCLIError.invalid(refusal)
        }
        if let editionIndex {
            guard editionIndex > 0 else { throw NativeCLIError.invalid("--edition-index needs a positive image number from windows-editions.") }
            guard edition == nil else { throw NativeCLIError.invalid("Use either --edition or --edition-index, not both.") }
        }
        let installingLinux = command == "create-linux"
        let toWindowsOnly = seen.contains("--share-to-windows")
        if toWindowsOnly && seen.contains("--no-shared-folder") {
            throw NativeCLIError.invalid("Choose either --share-to-windows or --no-shared-folder.")
        }
        let sizes = installingLinux ? NewVMDraft.linuxDiskSizes : NativeCLICreateWindowsOptions.diskChoices
        guard sizes.contains(disk) else {
            let choices = sizes.map(String.init).joined(separator: ", ")
            throw NativeCLIError.invalid("Choose a supported --disk-gib value (\(choices)).")
        }
        // Preserve explicit create-windows overrides. New imports use the same choices as New VM.
        let memoryChoices = command == "create-windows" ? NativeCLICreateWindowsOptions.memoryChoices : hostMemory.choicesMiB
        guard memoryChoices.contains(memory) else {
            let choices = memoryChoices.map(String.init).joined(separator: ", ")
            throw NativeCLIError.invalid("Choose a supported --memory-mib value (\(choices)).")
        }
        guard (1...maximumCPUs).contains(cpus) else {
            throw NativeCLIError.invalid("--cpus must be between 1 and \(maximumCPUs) on this Mac.")
        }
        if command != "create-windows" {
            let linux = installingLinux || command == "import-linux"
            if installingLinux { diskPath = try isoPath(iso, linux: true) }
            guard let diskPath, absolute(diskPath), varsPath.map(absolute) ?? true else {
                throw NativeCLIError.invalid("Use --disk and optional --vars with absolute paths without '..'.")
            }
            let inputs = FirstRunImport.Inputs(displayName: name, diskPath: diskPath, varsPath: varsPath ?? "",
                vtpmStateDir: nil, memMiB: memory, cpuCount: cpus, linux: linux, expectsInstaller: installingLinux, diskGiB: disk, storageDir: storageDir,
                networkEnabled: !seen.contains("--no-network"), shareClipboard: !seen.contains("--no-clipboard"),
                shareFolder: !linux && !seen.contains("--no-shared-folder"), shareToWindowsOnly: toWindowsOnly)
            return .init(command: .importDisk(inputs), libraryRoot: library ?? defaultLibrary, json: json, showHelp: false)
        }
        let request = NativeCLICreateWindowsOptions(name: name, isoPath: try isoPath(iso), diskGiB: disk,
            memoryMiB: memory, cpuCount: cpus, resolution: resolution, networkEnabled: !seen.contains("--no-network"),
            edition: edition, editionIndex: editionIndex, shareClipboard: !seen.contains("--no-clipboard"), shareFolder: !seen.contains("--no-shared-folder"),
            shareToWindowsOnly: toWindowsOnly, storageDir: storageDir)
        return .init(command: .createWindows(request), libraryRoot: library ?? defaultLibrary,
                     json: json, showHelp: false)
    }

    private static func value(_ flag: String, _ arguments: [String], index: inout Int,
                              seen: inout Set<String>) throws -> String {
        try once(flag, seen: &seen)
        guard index + 1 < arguments.count else { throw NativeCLIError.invalid("\(flag) requires one value.") }
        index += 1
        return arguments[index]
    }

    private static func integer(_ flag: String, _ arguments: [String], index: inout Int,
                                seen: inout Set<String>) throws -> Int {
        guard let result = Int(try value(flag, arguments, index: &index, seen: &seen)) else {
            throw NativeCLIError.invalid("\(flag) requires an integer.")
        }
        return result
    }

    private static func once(_ key: String, seen: inout Set<String>) throws {
        guard seen.insert(key).inserted else { throw NativeCLIError.invalid("Duplicate option: \(key).") }
    }

    private static func absolute(_ path: String) -> Bool {
        path.hasPrefix("/") && !(path as NSString).pathComponents.contains("..")
    }

    static func isoPath(_ iso: String?, linux: Bool = false) throws -> String {
        let system = linux ? "Linux" : "Windows"
        guard let iso, absolute(iso) else {
            throw NativeCLIError.invalid("Provide an absolute path to the \(system) installer ISO without '..'.")
        }
        var metadata = stat()
        guard lstat(iso, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isReadableFile(atPath: iso) else {
            throw NativeCLIError.invalid("Choose a readable \(system) installer ISO file, not a link.")
        }
        return iso
    }
}
