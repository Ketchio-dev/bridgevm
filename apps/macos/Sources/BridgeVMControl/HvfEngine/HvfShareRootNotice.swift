import Combine
import Foundation

/// Informational log-derived feedback; it never authorizes a filesystem action.
@MainActor
final class HvfShareRootNotice: ObservableObject {
    @Published private(set) var isBlocked = false
    @Published private(set) var needsReopen = false
    @Published private(set) var launchUnavailable = false
    @Published private(set) var stopped: HvfShareStop?
    /// The runtime holds every change while the guest folder's listing is over its limit.
    @Published private(set) var paused: HvfSharePaused?
    /// Files the runtime left out for being over the size limit, this run.
    @Published private(set) var tooLarge: HvfShareTooLarge?
    /// Windows files left on the guest because the Mac had too little space for them, until they
    /// arrive.
    @Published private(set) var lowSpace: HvfShareWaitingFiles?
    /// Why the Mac refused the last file from Windows, until one arrives again.
    @Published private(set) var writeRefused: HvfShareWriteRefused?
    /// Mac files Windows refused, which the runtime sends again, until they reach Windows.
    @Published private(set) var putFailed: HvfShareWaitingFiles?
    /// The last Mac names reported as ones Windows can't keep apart, until one of them syncs.
    @Published private(set) var aliased: [String]?
    /// The shared folder's name when its Mac folder was missing at Start: the VM started with the share,
    /// and the runtime shares the folder once it appears (`root-state ready`). A guest restart clears it;
    /// the next boot reports a still missing folder as blocked.
    @Published private(set) var missingFolder: String?
    /// OPENSHARE with a number is safe only once these Guest Tools have listed that folder.
    @Published private(set) var listedCopies: Set<Int> = []
    @Published private var blockedCopies: Set<Int> = []
    @Published private var pausedCopies: [Int: String] = [:]
    @Published private var recoveredCopies: [String] = []
    private var omittedOlderCopies = false
    var lastRecoveredCopy: String? { recoveredCopies.first }

    var recoveredCopyNotice: (text: String, help: String)? {
        guard let first = lastRecoveredCopy else { return nil }
        if recoveredCopies.count == 1 { return ("Both versions were kept. The Windows copy is named:", first) }
        let title = omittedOlderCopies
            ? "Both versions were kept. Recent Windows copies (older reports not shown):"
            : "Both versions were kept. The Windows copies are named:"
        return (title, recoveredCopies.joined(separator: "\n"))
    }

    func consume(_ event: BvAgentEvent) {
        if case .ready = event, !listedCopies.isEmpty { listedCopies = [] }
        // A whole file's arrival; a large one logs this line too.
        if case let .shareEvent(.guestToHost, name, _, _) = event { synced(name); return arrived(name) }
        if case let .shareEvent(.hostToGuest, name, _, _) = event {
            synced(name)
            if let putFailed, putFailed.isWaiting(for: name) { self.putFailed = putFailed.arrived(name) }
            return
        }
        guard case let .unknown(raw) = event else { return }
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        switch line {
        case _ where line.hasPrefix("BVAGENT COPYFOLDER "): consumeCopy(line)
        case _ where line.hasPrefix("BVAGENT re-READY"): if !listedCopies.isEmpty { listedCopies = [] }
        case HvfEngineConfig.shareUnavailableMessage: launchUnavailable = true; missingFolder = nil
        case _ where HvfGuestResetRecord.matches(line):
            // Sharing turned off at Start stays off for the run (the same manifest starts a recreated VMM),
            // and only the app said so, once: a new boot keeps it.
            let offForThisStart = launchUnavailable
            reset()
            if offForThisStart { launchUnavailable = true }
        case "BVAGENT SHARE open-files stale": needsReopen = true
        case "BVAGENT SHARE open-files closed": needsReopen = false
        case "BVAGENT SHARE root-state blocked": update(true)
        case "BVAGENT SHARE root-state ready":
            update(false)
            if missingFolder != nil { missingFolder = nil }
        case "BVAGENT SHARE resumed": if paused != nil { paused = nil }
        default:
            if let copy = Self.recoveredCopy(in: line) {
                let others = recoveredCopies.filter { $0 != copy }
                if others.count == 3 { omittedOlderCopies = true }
                recoveredCopies = [copy] + others.prefix(2)
            } else if stopped == nil, let stop = HvfShareStop(line: line) {
                stopped = stop
            } else if let pause = HvfSharePaused(line: line) {
                if paused != pause { paused = pause }
            } else if let skip = HvfShareTooLarge.skip(in: line) {
                tooLarge = HvfShareTooLarge(count: (tooLarge?.count ?? 0) + 1, last: skip.name,
                                            limit: skip.limit, fromWindows: skip.fromWindows)
            } else if let refusal = HvfShareWriteRefused(line: line) {
                if writeRefused != refusal { writeRefused = refusal }
            } else if let name = HvfShareWaitingFiles.lowSpaceName(in: line) {
                lowSpace = lowSpace?.reported(name) ?? HvfShareWaitingFiles(name)
            } else if let name = HvfShareWaitingFiles.putErrorName(in: line) {
                putFailed = putFailed?.reported(name) ?? HvfShareWaitingFiles(name)
            } else if let names = HvfShareAlias.names(in: line) {
                if aliased != names { aliased = names }
            } else if let file = BvAgentEvent.shareFile(in: line, after: "BVAGENT SHARE transfer-done guest->host ") {
                arrived(file.name)
            } else if line.hasSuffix(" mac-changed"), let kept = line.wholeMatch(of: #/BVAGENT SHARE skip (.+) mac-changed/#) {
                // A Windows copy saved beside the Mac original reports this instead of guest->host.
                // The conflict line has only the leaf; this line names the full relative path.
                arrived(String(kept.1))
            }
        }
    }

    private func consumeCopy(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 3)
        guard parts.count == 4, let number = Int(parts[2]), number > 0 else { return }
        let event = parts[3]
        switch event {
        case "listed": listedCopies.insert(number)
        case "root-state blocked": blockedCopies.insert(number)
        case "root-state ready": blockedCopies.remove(number)
        case "resumed": pausedCopies[number] = nil
        case "invalid": pausedCopies[number] = "Check that the folders in Settings › Sharing are separate."
        case "paused needs-keepcopy":
            listedCopies.remove(number)
            pausedCopies[number] = "Let Guest Tools finish updating in Windows."
        case _ where event.hasPrefix("paused windows-folder-unreadable"):
            pausedCopies[number] = "Check that Windows can open this folder."
        case _ where event.hasPrefix("paused too-many-"):
            pausedCopies[number] = "Shorten file names or move some files out of the Windows folder."
        default: break
        }
    }

    func copyNotice(_ folders: [VMConfig.WindowsCopyFolder]) -> (text: String, help: String)? {
        for (index, folder) in folders.enumerated() {
            let number = index + 1
            if blockedCopies.contains(number) {
                return ("Reconnect the Mac folder “\(folder.name)” to resume copying.", folder.hostPath)
            }
            if let action = pausedCopies[number] {
                return ("Copying “\(folder.name)” is paused. \(action)", folder.guestPath)
            }
        }
        return nil
    }

    /// The leaf name reported by whichever side kept the Windows edit.
    /// Additional folders can keep identical names. Include their Windows root.
    private static func recoveredCopy(in line: String) -> String? {
        // Guest Tools can keep a sibling in Windows during a PUT, before the next sync to the Mac.
        let guest = "BVAGENT SHARE guest-copy "
        if line.hasPrefix(guest) {
            let fields = line.dropFirst(guest.count).split(separator: " ", maxSplits: 1)
            guard let encoded = fields.first else { return nil }
            guard encoded.utf8.count <= 1024, let bytes = Data(base64Encoded: String(encoded)),
                  let leaf = String(data: bytes, encoding: .utf8), !leaf.isEmpty, leaf != ".", leaf != "..",
                  !leaf.contains("/"), !leaf.contains("\\"), !leaf.contains(":"), hvfShareShowable(leaf[...]) else { return nil }
            if fields.count == 2, fields[1].hasPrefix("root=") {
                let root = fields[1].dropFirst("root=".count)
                if !root.isEmpty, hvfShareShowable(root) { return "\(leaf)  ·  \(root)" }
            }
            return leaf
        }
        let prefix = "BVAGENT SHARE conflict kept-mac="
        guard line.hasPrefix(prefix) else { return nil }
        let names = line.dropFirst(prefix.count)
        guard !names.contains("/"), !names.contains("\\"), hvfShareShowable(names) else { return nil }

        // A literal separator normally occurs in both names. But conflict_name in
        // host_destination.rs can cut any number of them off the end of a long stem.
        // A cut copy fills 255 bytes, less at most three for a UTF-8 scalar boundary.
        let separator = " windows-copy="
        let pieces = names.components(separatedBy: separator)
        let half = pieces.count / 2
        guard half > 0, !pieces.prefix(half).joined(separator: separator).isEmpty else { return nil }
        let copy = pieces.suffix(half).joined(separator: separator)
        if pieces.count.isMultiple(of: 2), copy.utf8.count <= 255 {
            return copy.isEmpty ? nil : copy
        }
        // Only one separator can end 252–255 bytes from the end of the line.
        let tail = String(decoding: names.utf8.suffix(255 + separator.utf8.count), as: UTF8.self)
        guard let split = tail.range(of: separator) else { return nil }
        let shortened = tail[split.upperBound...]
        guard shortened.utf8.count >= 252, shortened.contains(" (Windows copy") else { return nil }
        return String(shortened)
    }

    /// The file the too-large notice names was synced after all, or one of the names
    /// Windows couldn't keep apart was (a rename ended the hold), so that notice is stale.
    private func synced(_ name: String) {
        if tooLarge?.last == name { tooLarge = nil }
        if aliased?.contains(name) == true { aliased = nil }
    }

    /// `name` reached the Mac. Every synced file says so: only a waiting one changes the notice.
    private func arrived(_ name: String) {
        if writeRefused != nil { writeRefused = nil }
        guard let lowSpace, lowSpace.isWaiting(for: name) else { return }
        self.lowSpace = lowSpace.arrived(name)
    }

    /// A new run or boot generation; at Start, `missingFolder` names a shared folder missing then.
    func reset(missingFolder folder: String? = nil) {
        if !listedCopies.isEmpty { listedCopies = [] }
        if !blockedCopies.isEmpty { blockedCopies = [] }
        if !pausedCopies.isEmpty { pausedCopies = [:] }
        if needsReopen { needsReopen = false }
        if launchUnavailable { launchUnavailable = false }
        if missingFolder != folder { missingFolder = folder }
        update(false)
        if stopped != nil { stopped = nil }
        if paused != nil { paused = nil }
        if tooLarge != nil { tooLarge = nil }
        omittedOlderCopies = false
        if !recoveredCopies.isEmpty { recoveredCopies = [] }
        if lowSpace != nil { lowSpace = nil }
        if writeRefused != nil { writeRefused = nil }
        if putFailed != nil { putFailed = nil }
        if aliased != nil { aliased = nil }
    }

    private func update(_ blocked: Bool) {
        guard isBlocked != blocked else { return }
        isBlocked = blocked
    }
}
