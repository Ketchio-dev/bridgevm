import SwiftUI

/// The New VM form: one draft for its three choices. An import keeps its submitted draft for retry.
struct NewVMDraft {
    enum Kind: CaseIterable { case installWindows, importDisk, linux }

    var kind = Kind.installWindows {
        didSet {
            if kind == .installWindows { diskGiB = max(64, diskGiB) }
        }
    }

    /// Only an untouched name follows the selected guest. Even a blank edit is deliberate.
    var enteredName: String?
    var name: String {
        get {
            if let enteredName { return enteredName }
            if selectedSnapshot != nil, let source = snapshot?.sourceName {
                return VMLibrary.copyName(for: source, usedSlugs: usedSlugs)
            }
            let base = kind == .linux ? "Linux" : "Windows 11"
            var name = base, number = 2
            while usedSlugs.contains(VMLibrary.registrationSlug(for: name)) {
                name = "\(base) \(number)"
                number += 1
            }
            return name
        }
        set { enteredName = newValue }
    }
    /// The library's VM IDs, so an untouched name is one that Create accepts.
    var usedSlugs: Set<String> = []
    /// Choosing the same path again can mean a reconnected drive or a replacement download.
    var isoPath = "" {
        didSet {
            if isoPath != oldValue { previousEdition = nil }
            iso = nil
        }
    }
    /// Keep the pending installation’s image or the user’s own choice across same-path retries.
    var previousEdition: HvfWindowsEdition?
    private(set) var askedToReview = false
    var iso: HvfWindowsInstallISOCheck.Result? { didSet { askedToReview = false } }
    var edition: Int? {
        get {
            if let previousEdition, iso?.editions.contains(previousEdition) == true { return previousEdition.index }
            return iso?.editions.first?.index
        }
        set { previousEdition = iso?.editions.first { $0.index == newValue } }
    }
    var linuxISO: HvfWindowsInstallISOCheck.Result?
    var installerToRead: String? {
        switch kind {
        case .installWindows where !isoPath.isEmpty && iso == nil: isoPath
        case .linux where isInstallerISO && linuxISO == nil: linuxMedia
        default: nil
        }
    }
    /// The form keeps a failed inspection until the user chooses the file again.
    private func isoHint(_ problem: String) -> String {
        let linux = kind == .linux
        guard problem == HvfLinuxGuest.text(CreateFailure.isoUnreadable, linux: linux) else { return problem }
        return HvfLinuxGuest.text("BridgeVM can’t read the Windows ISO. Reconnect its drive if needed, then choose the ISO again.", linux: linux)
    }

    /// Create reopens the ISO. An edition index can mean something different on replacement media.
    mutating func confirmWindowsISO(_ current: HvfWindowsInstallISOCheck.Result) -> String? {
        let changed = current != iso
        if changed { iso = current }
        if let problem = current.problem { return isoHint(problem) }
        let selected = current.editions.first { $0.index == edition }
        if !changed && (previousEdition == nil || previousEdition == selected || askedToReview) {
            previousEdition = selected
            return nil
        }
        // A warning alone must not replace the earlier choice if the user restores the ISO.
        askedToReview = true
        if current.editions.isEmpty {
            return "BridgeVM couldn’t read the editions. Choose Create again to install the first image, or choose another ISO."
        }
        if let previousEdition, !current.editions.contains(previousEdition),
           let moved = current.editions.first(where: { $0.name == previousEdition.name }) {
            return "This ISO lists \(moved.name) as image \(moved.index) instead of image \(previousEdition.index). Check the edition, then choose Create again."
        }
        if current.editions.count == 1, let only = current.editions.first {
            return "This ISO now offers only \(only.name). Choose Create again to install it."
        }
        return "The editions on this Windows ISO changed. Check the installer and edition, then choose Create again."
    }

    /// The user's own Windows drivers. Left empty, Create downloads them.
    var driverFolder = ""
    var driverManifest = ""
    var showsOwnDrivers = false
    /// Never pair a Linux disk with the Windows import’s boot settings and TPM.
    var windowsDisk = ""
    // A typed path passes through incomplete values. Only compare the final choice with the original disk.
    private(set) var editingWindowsDisk: String?
    var typedWindowsDisk: String {
        get { editingWindowsDisk ?? windowsDisk }
        set { editingWindowsDisk = newValue }
    }
    var replacingWindowsDisk: Bool {
        !windowsDisk.isEmpty && !windowsDisk.utf8.elementsEqual(typedWindowsDisk.utf8)
    }
    /// The Windows picker may finish after switching guest cards.
    var selectedWindowsDisk: String {
        get { typedWindowsDisk }
        set { chooseWindowsDisk(newValue) }
    }
    @discardableResult
    mutating func chooseWindowsDisk(_ path: String) -> Bool {
        editingWindowsDisk = path
        let clear = replacingWindowsDisk && (!varsPath.isEmpty || !vtpmPath.isEmpty)
        if replacingWindowsDisk {
            varsPath = ""
            vtpmPath = ""
            recovery = RecoveryFiles()
            if clear {
                originalVMFilesOpened = true
                originalFilesCleared = true
            }
        }
        windowsDisk = path
        editingWindowsDisk = nil
        return clear
    }
    // Intermediate keystrokes hide the variables; retyping the same disk brings them back.
    private(set) var linuxVariables = (disk: "", path: "")
    var linuxVarsPath: String {
        get { linuxVariables.disk.utf8.elementsEqual(linuxMedia.utf8) ? linuxVariables.path : "" }
        set { linuxVariables = (linuxMedia, newValue) }
    }
    var linuxMedia = "" {
        didSet {
            isInstallerISO = VMLibrary.isInstallerISO(linuxMedia)
            linuxISO = nil
            if isInstallerISO { linuxVarsPath = "" }
        }
    }
    var selectedLinuxMedia: String {
        get { linuxMedia }
        set {
            linuxMedia = newValue
            finishTypingLinuxMedia()
        }
    }
    mutating func finishTypingLinuxMedia() {
        if !linuxVariables.disk.utf8.elementsEqual(linuxMedia.utf8) { linuxVarsPath = "" }
    }
    var importsLinuxDisk: Bool { kind == .linux && !linuxMedia.isEmpty && !isInstallerISO }
    var diskPath: String {
        get { kind == .linux ? linuxMedia : typedWindowsDisk }
        set { if kind == .linux { selectedLinuxMedia = newValue } else { chooseWindowsDisk(newValue) } }
    }
    private(set) var isInstallerISO = false
    var varsPath = "" { didSet { originalFilesCleared = false } }
    var vtpmPath = "" { didSet { originalFilesCleared = false } }
    /// Clearing and retyping the same folder restores its drafts. A different folder never uses them.
    struct RecoveryFiles {
        var folder = "", package = "", code = ""
    }
    private(set) var recovery = RecoveryFiles()
    private var matchingRecovery: RecoveryFiles {
        let folder = FirstRunImportVTPMValidation.trimmed(vtpmPath) ?? ""
        return recovery.folder.utf8.elementsEqual(folder.utf8) ? recovery : RecoveryFiles(folder: folder)
    }
    var vtpmPackagePath: String {
        get { matchingRecovery.package }
        set { recovery = matchingRecovery; recovery.package = newValue }
    }
    var vtpmCodePath: String {
        get { matchingRecovery.code }
        set { recovery = matchingRecovery; recovery.code = newValue }
    }
    /// The user opened the collapsed UEFI variables and TPM group (NewVMImportFields).
    var originalVMFilesOpened = false
    private(set) var originalFilesCleared = false
    var storageDir: URL?
    var memMiB = CreateVMMemoryOptions.current.recommendedMiB
    static let maximumCPUs = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
    static let windowsDiskSizes = [64, 96, 128, 256, 512, 1024, 2048]
    static let linuxDiskSizes = [16, 32] + windowsDiskSizes
    var cpuCount = min(VMResourceLimits.defaultCPU, Self.maximumCPUs)
    var diskGiB = 64
    var network = true
    var shareClipboard = true
    var shareFolder = true
    var shareToWindowsOnly = false

    static func new(_ kind: Kind, file: URL?) -> Self {
        var draft = Self()
        draft.kind = kind
        if let file { if kind == .installWindows { draft.isoPath = file.path } else { draft.diskPath = file.path } }
        return draft
    }

    private(set) var snapshot: (entry: HvfWindowsSnapshotStore.Entry, sourceName: String?, kind: Kind)?
    var selectedSnapshot: HvfWindowsSnapshotStore.Entry? {
        guard let snapshot, kind == snapshot.kind, diskPath.utf8.elementsEqual(snapshot.entry.url.path.utf8) else { return nil }
        return snapshot.entry
    }

    /// Choosing a different source keeps the new VM's name and location,
    /// and replaces the previous disk, boot files and sharing choices together.
    mutating func useSnapshot(_ entry: HvfWindowsSnapshotStore.Entry, of vm: HvfEngineConfig) {
        var copy = Self.fromSnapshot(entry, of: vm)
        copy.usedSlugs = usedSlugs
        copy.enteredName = enteredName
        copy.storageDir = storageDir
        self = copy
    }

    /// An independent import of the saved disk and boot settings, using the
    /// same verified copy as an exported backup. Never copy active shares.
    static func fromSnapshot(_ entry: HvfWindowsSnapshotStore.Entry, of vm: HvfEngineConfig) -> Self {
        var draft = new(vm.linuxGuest ? .linux : .importDisk, file: entry.url)
        draft.snapshot = (entry, vm.libraryContext?.config.name, draft.kind)
        let cpus = entry.hardware?.cpus ?? vm.smpCpus
        let memory = entry.hardware?.memoryMiB ?? vm.ramMiB
        if (1...maximumCPUs).contains(cpus) { draft.cpuCount = cpus }
        if CreateVMMemoryOptions.current.choicesMiB.contains(memory) { draft.memMiB = memory }
        draft.network = false
        draft.shareClipboard = false
        draft.shareFolder = false
        return draft
    }

    /// Open on request or for a UEFI or TPM path, and kept open while one is set, so the form never
    /// hides a file it imports. Recovery files kept without a TPM folder are not imported.
    var showsOriginalVMFiles: Bool {
        get { originalVMFilesOpened || !varsPath.isEmpty || !vtpmPath.isEmpty }
        set { originalVMFilesOpened = newValue || !varsPath.isEmpty || !vtpmPath.isEmpty }
    }

    /// Choices that write a new disk the user can size.
    var createsDisk: Bool { kind == .installWindows || kind == .linux && isInstallerISO }

    /// What the form still needs, in the order it asks; nil when Create can run.
    var hint: String? {
        switch kind {
        case .installWindows where isoPath.isEmpty: return "Choose a Windows 11 Arm ISO to continue."
        case .installWindows where driverFolder.isEmpty != driverManifest.isEmpty:
            return driverFolder.isEmpty ? "Choose the driver folder to continue." : "Choose the SHA-256 manifest to continue."
        case .importDisk where diskPath.isEmpty: return "Choose the Windows disk to continue."
        case .linux where diskPath.isEmpty: return "Choose a Linux installer ISO or disk to continue."
        default: break
        }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter a name to create this VM." }
        if installerToRead != nil { return "Reading the ISO…" }
        if kind == .installWindows, let problem = iso?.problem { return isoHint(problem) }
        if kind == .linux, let problem = linuxISO?.problem { return isoHint(problem) }
        if kind == .importDisk, !replacingWindowsDisk, FirstRunImportVTPMValidation.trimmed(vtpmPath) != nil,
           case .failure(let missing) = FirstRunImportVTPMValidation.recoveryFiles(package: vtpmPackagePath, code: vtpmCodePath) {
            return missing.description
        }
        return nil
    }

    var ready: Bool {
        hint == nil && VMLibrary.normalizedVMName(name) != nil
    }

    /// Nil for a Windows installation, which has its own ISO check.
    var importInputs: FirstRunImport.Inputs? {
        guard kind != .installWindows else { return nil }
        let windows = kind == .importDisk
        let tpm = windows && !replacingWindowsDisk ? FirstRunImportVTPMValidation.trimmed(vtpmPath) : nil
        let variables = importsLinuxDisk ? linuxVarsPath : (windows && !replacingWindowsDisk ? varsPath : "")
        return FirstRunImport.Inputs(displayName: name, diskPath: diskPath, varsPath: variables,
            vtpmStateDir: tpm, vtpmRecoveryPackagePath: tpm == nil ? nil : vtpmPackagePath,
            vtpmRecoveryCodePath: tpm == nil ? nil : vtpmCodePath, memMiB: memMiB, cpuCount: cpuCount,
            linux: !windows, expectsInstaller: !windows && isInstallerISO, diskGiB: diskGiB, storageDir: storageDir, networkEnabled: network,
            shareClipboard: shareClipboard, shareFolder: windows && shareFolder,
            shareToWindowsOnly: windows && shareFolder && shareToWindowsOnly)
    }
}

extension NewVMDraft.Kind {
    var title: String {
        switch self {
        case .installWindows: return "Install Windows"
        case .importDisk: return "Import a Disk"
        case .linux: return "Linux (Experimental)"
        }
    }
    var symbol: String {
        switch self {
        case .installWindows: return "opticaldisc"
        case .importDisk: return "externaldrive"
        case .linux: return "terminal"
        }
    }
    var summary: String {
        switch self {
        case .installWindows: return "Set up a new Windows 11 Arm VM."
        case .importDisk: return "Use a disk that already has Windows 11 Arm."
        case .linux: return "Install ARM64 Linux, or use a disk that already has it."
        }
    }
    var formats: String {
        switch self {
        case .installWindows: return "Windows 11 Arm ISO"
        case .importDisk: return "RAW, QCOW2, VDI, VHD, VHDX, VMDK or Parallels"
        case .linux: return "ARM64 ISO, RAW, QCOW2, VDI, VHD or VMDK"
        }
    }
    var identifier: String {
        switch self {
        case .installWindows: return "install"
        case .importDisk: return "import"
        case .linux: return "linux"
        }
    }

    /// The two Windows cards open forms, never start a VM. Route a misplaced ISO
    /// or a recognized disk without guessing that an arbitrary file is a RAW disk.
    @MainActor
    func welcomeDrop(_ urls: [URL]) -> (kind: Self, file: URL)? {
        if let file = droppedFile(urls) { return (self, file) }
        switch self {
        case .importDisk:
            if let file = Self.installWindows.droppedFile(urls) { return (.installWindows, file) }
        case .installWindows:
            if let file = Self.importDisk.droppedFile(urls),
               HvfBackupFolder(file.path) != nil || HvfParallelsDisk.isNamed(by: file.path)
                || HvfImportedDiskFormat.detect(path: file.path) != nil { return (.importDisk, file) }
        case .linux: break
        }
        return nil
    }

    /// The one file dropped on this choice, if it takes that kind of file.
    @MainActor
    func droppedFile(_ urls: [URL]) -> URL? {
        guard let url = FileSelection.singleLocalURL(urls) else { return nil }
        if HvfBackupFolder(url.path) != nil { return self == .installWindows ? nil : url }
        if HvfParallelsDisk.isNamed(by: url.path) { return self == .importDisk ? url : nil }
        guard VMLibrary.isReadableRegularFile(url.path) else { return nil }
        if self == .linux { return url }
        // RAW disks need no filename extension; an installer image is known by its name or its ISO 9660 descriptor.
        let iso = url.pathExtension.lowercased() == "iso" || VMLibrary.isInstallerISO(url.path)
        return iso == (self == .installWindows) ? url : nil
    }

    var rejection: String {
        switch self {
        case .installWindows: return "Drop one Windows installer ISO here."
        case .importDisk: return "Drop one disk with Windows installed here. For a Windows ISO, use Install Windows."
        case .linux: return "Drop one ARM64 Linux ISO or disk here."
        }
    }
}
