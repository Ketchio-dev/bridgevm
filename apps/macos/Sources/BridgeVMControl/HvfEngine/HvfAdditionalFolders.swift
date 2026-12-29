import Foundation

extension HvfEngineConfig {
    var additionalWindowsFolders: [VMConfig.WindowsCopyFolder] {
        guard !linuxGuest, shareHostDir != nil, shareGuestDir != nil else { return [] }
        return libraryContext?.config.additionalWindowsFolders ?? []
    }
}

extension VMConfig.WindowsCopyFolder {
    var name: String { guestPath.components(separatedBy: "\\").last ?? guestPath }

    /// A stable destination even when the user removes another folder with the same name.
    static func make(source: URL, others: [Self]) -> Self {
        let invalid = CharacterSet(charactersIn: "\\/:*?\"<>|~").union(.controlCharacters)
        var leaf = source.lastPathComponent.components(separatedBy: invalid)
            .joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            .precomposedStringWithCanonicalMapping
        if leaf.isEmpty { leaf = "Mac" }
        let stem = leaf.components(separatedBy: ".")[0].uppercased()
        if ["CON", "PRN", "AUX", "NUL"].contains(stem) || stem.wholeMatch(of: #/(COM|LPT)[1-9]/#) != nil {
            leaf = "Mac " + leaf
        }
        let taken = Set(others.map { $0.name.lowercased() })
        var name = leaf
        var n = 2
        while taken.contains(name.lowercased()) {
            name = "\(leaf) (\(n))"
            n += 1
        }
        return Self(hostPath: source.path, guestPath: "C:\\BridgeVM Copies\\" + name)
    }
}

extension HvfSharedFolderSelection {
    /// Never let two-way sync write into a source the user picked for one-way copying.
    func conflict(with copies: [VMConfig.WindowsCopyFolder]) -> String? {
        guard !copies.isEmpty else { return nil }
        let guest = guestPath.replacingOccurrences(of: "/", with: "\\").lowercased()
        let parts = guest.split(separator: "\\")
        guard guest.wholeMatch(of: #/[a-z]:\\.*/#) != nil,
              !parts.dropFirst().contains(where: {
                  $0.hasSuffix(".") || $0.hasSuffix(" ") || $0.contains("~") || $0.contains(":")
              }) else {
            return "Enter a full Windows folder path, such as C:\\bridgevm-share, before adding copies."
        }
        for folder in copies {
            if Self.overlap(hostPath, folder.hostPath) { return Self.sameSource }
            let other = folder.guestPath.lowercased().split(separator: "\\")
            if parts.starts(with: other) || other.starts(with: parts) {
                return "Choose a Windows folder separate from the copies in C:\\BridgeVM Copies."
            }
        }
        return nil
    }

    static let sameSource = "Choose separate Mac folders. One shared folder can’t contain another."

    static func overlap(_ a: String, _ b: String) -> Bool {
        func parts(_ path: String) -> [String] {
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
                .pathComponents.map { $0.lowercased() }
        }
        let p = parts(a), q = parts(b)
        return p.starts(with: q) || q.starts(with: p)
    }
}

extension HvfEngineSession {
    func addWindowsFolder(_ url: URL) -> String? {
        guard !isLinuxGuest, let main = config.libraryContext?.config.sharedFolder else {
            return "Choose a shared folder before adding another Mac folder."
        }
        let others = config.additionalWindowsFolders
        if others.contains(where: { HvfSharedFolderSelection.overlap(url.path, $0.hostPath) }) {
            return HvfSharedFolderSelection.sameSource
        }
        let folder = VMConfig.WindowsCopyFolder.make(source: url, others: others)
        if let message = main.conflict(with: [folder]) { return message }
        return saveLibraryPreference("Additional Mac folders", publish: { VMRegistrationWriter.commit($0, to: $1) }) {
            $0.additionalWindowsFolders = others + [folder]
        }
    }

    func removeWindowsFolder(_ folder: VMConfig.WindowsCopyFolder) -> String? {
        let remaining = config.additionalWindowsFolders.filter { $0 != folder }
        return saveLibraryPreference("Additional Mac folders", publish: { VMRegistrationWriter.commit($0, to: $1) }) {
            $0.additionalWindowsFolders = remaining.isEmpty ? nil : remaining
        }
    }
}
