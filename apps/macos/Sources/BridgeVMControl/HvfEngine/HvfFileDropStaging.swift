import Darwin
import Foundation

/// Copies dropped Finder items into a private staging folder the runtime streams to the guest
/// (file_drop.rs). The app holds the drag's access to the files, so the runtime never reads the
/// user's folders; the copy is also a snapshot that cannot change mid-transfer.
enum HvfFileDropStaging {
    struct Summary: Equatable {
        var files = 0
        var folders = 0
        var bytes: Int64 = 0
        /// APFS clones (instant, no extra space) and plain copies (another volume).
        var cloned = 0
        var copied = 0
        /// Symlinks, devices and other non-regular items, never followed.
        var skipped = 0
        var skippedVM = false
        /// Missing or unreadable items. Keep one name so the user knows what to check.
        var unreadable = 0
        var firstUnreadable: String?

        mutating func couldNotRead(_ name: String) {
            if firstUnreadable == nil { firstUnreadable = name }
            unreadable += 1
        }
    }

    /// A plain copy would leave the VM's drive less than `margin`, as SHARE_FREE_MARGIN does for copies out of Windows.
    struct NotEnoughSpace: LocalizedError {
        let missing: Int64
        var errorDescription: String? {
            let size = ByteCountFormatter.string(fromByteCount: missing, countStyle: .file)
            return "The files weren’t copied because the drive that holds this VM needs \(size) more free space."
        }
    }

    static let margin: Int64 = 2 << 30

    /// Stages regular files and folders under case-insensitively unique NFC names. Only Windows
    /// drops need Windows-safe names. Symlinks are skipped and never followed.
    static func stage(_ items: [URL], into root: URL, linux: Bool = false, free: Int64? = nil,
                      vmFolders: [String] = [],
                      clone: @escaping (String, String) -> Bool = cloneFile) throws -> Summary {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var walk = Walk(linux: linux, clone: clone)
        // Look up a VM on another drive only if a directory name might match.
        walk.vmFolders = Dictionary(grouping: vmFolders) { ($0 as NSString).lastPathComponent.lowercased() }
        // A dropped folder may contain the VM bundle (the home folder, say), and with it this
        // staging folder: skip it and its drops/ parent, by identity, or the copy feeds itself.
        for path in [root.path, root.deletingLastPathComponent().path] {
            var info = stat()
            if lstat(path, &info) == 0 { walk.excluded.insert(Identity(info)) }
        }
        var taken = Set<String>()
        for item in items {
            try copy(item.path, into: root.path, taken: &taken, walk: &walk)
        }
        let plain = walk.plain.reduce(0) { $0 + $1.bytes }, bytes = walk.summary.bytes + plain
        if linux, bytes > HvfLinuxFileDrop.maxBytes { // refused by its size: don't copy it first
            walk.summary.files += walk.plain.count
            walk.summary.bytes = bytes
            return walk.summary
        }
        // Linux's tar file is a full copy as well.
        let needed = plain + (linux ? bytes : 0)
        if needed > 0, let free, free < needed + margin { throw NotEnoughSpace(missing: needed + margin - free) }
        for file in walk.plain { try copyPlainly(file, &walk.summary) }
        return walk.summary
    }

    private struct Identity: Hashable {
        let device: Int64
        let inode: UInt64
        init(_ info: stat) {
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
        }
    }

    private struct Walk {
        let linux: Bool
        let clone: (String, String) -> Bool
        var excluded = Set<Identity>()
        var vmFolders = [String: [String]]()
        var summary = Summary()
        /// Files that could not be cloned, copied once all are known to fit.
        var plain: [Plain] = []
    }

    private struct Plain {
        let source: String, target: String
        let measured: stat
        var bytes: Int64 { measured.st_size }

        func unchanged() -> Bool {
            var now = stat()
            return lstat(source, &now) == 0 && Identity(now) == Identity(measured)
                && now.st_size == bytes && now.st_mode & S_IFMT == S_IFREG
                && now.st_mtimespec.tv_sec == measured.st_mtimespec.tv_sec
                && now.st_mtimespec.tv_nsec == measured.st_mtimespec.tv_nsec
                && now.st_ctimespec.tv_sec == measured.st_ctimespec.tv_sec
                && now.st_ctimespec.tv_nsec == measured.st_ctimespec.tv_nsec
        }
    }

    /// An APFS clone, or false (another volume, or no clone support) without leaving a file.
    static func cloneFile(_ source: String, _ target: String) -> Bool {
        copyfile(source, target, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0
    }

    private static func copy(_ source: String, into parent: String, taken: inout Set<String>,
                             walk: inout Walk) throws {
        let leaf = (source as NSString).lastPathComponent
        var info = stat()
        guard leaf != ".DS_Store" else { return }
        // Linux skips Windows name repair, so the leaf must be a single ordinary path component.
        if walk.linux, leaf.isEmpty || leaf == "." || leaf == ".." || leaf.contains("/") || source.utf8.contains(0) {
            walk.summary.skipped += 1
            return
        }
        guard lstat(source, &info) == 0 else { return walk.summary.couldNotRead(leaf) }
        guard !walk.excluded.contains(Identity(info)) else { return }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFDIR, let matches = walk.vmFolders[leaf.lowercased()] {
            var vm = stat()
            for path in matches where stat(path, &vm) == 0 && Identity(vm) == Identity(info) {
                walk.summary.skippedVM = true
                return
            }
        }
        guard kind == S_IFDIR || kind == S_IFREG else {
            walk.summary.skipped += 1
            return
        }
        let base = walk.linux ? leaf.precomposedStringWithCanonicalMapping : HvfFileDropNames.windowsName(leaf)
        let name = HvfFileDropNames.unique(base, isDirectory: kind == S_IFDIR, linux: walk.linux, taken: &taken)
        let target = (parent as NSString).appendingPathComponent(name)
        if kind == S_IFDIR {
            let children: [String]
            do {
                children = try FileManager.default.contentsOfDirectory(atPath: source).sorted()
            } catch let error as CocoaError where error.code == .fileReadNoPermission || error.code == .fileReadNoSuchFile {
                return walk.summary.couldNotRead(leaf)
            }
            guard mkdir(target, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            walk.summary.folders += 1
            var inner = Set<String>()
            for child in children {
                try copy((source as NSString).appendingPathComponent(child), into: target,
                         taken: &inner, walk: &walk)
            }
            return
        }
        // Cloning a Finder-locked file would make the staging copy impossible to discard.
        if info.st_flags & UInt32(UF_IMMUTABLE) == 0, walk.clone(source, target) {
            walk.summary.cloned += 1
            walk.summary.files += 1
            walk.summary.bytes += Int64(info.st_size)
        } else if access(source, R_OK) != 0 {
            walk.summary.couldNotRead(leaf)
        } else {
            walk.plain.append(Plain(source: source, target: target, measured: info))
        }
    }

    /// Another volume (or a file system without clones): a plain data copy.
    private static func copyPlainly(_ file: Plain, _ summary: inout Summary) throws {
        // Measuring the rest of a large drop can take long enough for this file
        // to outgrow the space we checked. Don't send a copy made during a save.
        let name = (file.source as NSString).lastPathComponent
        guard file.unchanged() else { return summary.couldNotRead(name) }
        unlink(file.target)
        let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
        guard copyfile(file.source, file.target, nil, flags) == 0 else {
            let code = errno
            unlink(file.target)
            if code == EACCES || code == EPERM || code == ENOENT {
                return summary.couldNotRead(name)
            }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        guard file.unchanged() else {
            guard unlink(file.target) == 0 else { throw DurableFile.posixError() }
            return summary.couldNotRead(name)
        }
        summary.copied += 1
        summary.files += 1
        summary.bytes += file.bytes
    }
}

/// Windows-safe names for dropped files. The guest agent refuses any other name (bvagent.ps1
/// `Test-DropName`), so staging repairs them: NFC (Finder often stores Hangul decomposed), `_` for
/// characters Windows forbids, no trailing dots or spaces, and `_` before a reserved device name.
enum HvfFileDropNames {
    private static let forbidden = CharacterSet(charactersIn: "<>:\"/\\|?*")
        .union(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(0x1F)))
    private static let reserved: Set<String> = Set(["CON", "PRN", "AUX", "NUL"]
        + ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].flatMap { ["COM\($0)", "LPT\($0)"] })

    static func windowsName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            scalars.append(forbidden.contains(scalar) ? "_" : scalar)
        }
        var cleaned = String(scalars)
        while let last = cleaned.last, last == "." || last == " " { cleaned.removeLast() }
        if cleaned.isEmpty { return "_" }
        // Windows matches the part before the first dot, ignoring trailing spaces: "con .txt" is CON.
        var stem = Substring(cleaned.split(separator: ".", omittingEmptySubsequences: false).first ?? "")
        while stem.last == " " { stem.removeLast() }
        return reserved.contains(stem.uppercased()) ? "_" + cleaned : cleaned
    }

    /// `name`, else `name (2).ext`, `name (3).ext`... (`name (2)` for a folder): the first that
    /// `taken` does not already hold after fitting it to the destination's component limit.
    static func unique(_ name: String, isDirectory: Bool, linux: Bool = false, taken: inout Set<String>) -> String {
        // APFS and NTFS allow 255 UTF-16 units; Linux counts UTF-8 bytes instead.
        func length(_ text: String) -> Int { linux ? text.utf8.count : text.utf16.count }
        let dot = isDirectory ? nil : name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 }
        var stem = dot.map { String(name[..<$0]) } ?? name
        var ext = dot.map { String(name[$0...]) } ?? ""
        var suffix = ""
        var number = 2
        while true {
            // If the extension leaves no room for a stem, shorten the whole name like a folder.
            if length(ext) + suffix.utf8.count >= 255 { stem = name; ext = "" }
            var candidate = stem + suffix + ext
            while length(candidate) > 255 {
                stem.removeLast() // one whole character, including any combining marks
                if stem.isEmpty { stem = "_" }
                candidate = stem + suffix + ext
                if !linux, suffix.isEmpty { candidate = windowsName(candidate) }
            }
            if candidate == "." || candidate == ".." { candidate = "_" }
            // APFS treats e.g. Greek ς and σ as the same, unlike lowercased().
            if taken.insert(candidate.folding(options: .caseInsensitive, locale: nil)).inserted { return candidate }
            suffix = " (\(number))"
            number += 1
        }
    }
}
