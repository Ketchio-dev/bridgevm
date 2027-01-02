import Combine
import Foundation

/// One session's Finder drops: staged, handed to the runtime when ready, then followed through the
/// runtime's `BVAGENT DROP start|progress|done|failed <id>` lines (agent_console/file_drop.rs) to
/// a short notice. The runtime runs one drop at a time; a second one waits behind the first.
@MainActor
final class HvfFileDropQueue: ObservableObject {
    struct Notice: Equatable {
        let text: String
        let failed: Bool
        var linuxPaths: [String] = []
    }

    static let notRunningText = "Windows isn’t running, so the files weren’t copied."
    static let suspendingText = "The files weren’t copied because Windows is being suspended. Copy them again after you resume it."
    static let noGuestToolsText = "The files weren’t copied because Windows doesn’t have Guest Tools. Install Guest Tools, then copy the files again."

    @Published private(set) var notice: Notice? {
        didSet { if notice == nil, noticeWindow != nil { noticeWindow = nil } }
    }
    /// The app window that shows the notice, the last one files were dropped on. While nil, App Windows' notice panel does.
    @Published var noticeWindow: ObjectIdentifier?
    /// How long a finished drop's notice stays up.
    var finishedNoticeSeconds: TimeInterval = 8

    /// A Linux VM gets its drops another way (HvfLinuxFileDrop).
    var linux = false
    /// How long Linux's agent may be silent before its copies count as lost.
    var linuxLostSeconds: TimeInterval = 30
    private var linuxLost: Task<Void, Never>?

    private struct Job {
        let id: String
        let staging: URL
        /// Open each item in Windows once copied (Finder's Open With, a drop on the Dock icon).
        let open: Bool
        /// Then drop the items on the window at this point (guest pixels), as a drag from Explorer would.
        let at: HvfGuestPixel?
        let itemName: String?
        var staged = HvfFileDropStaging.Summary()
        /// Staged while Windows was still starting: sent at the agent's SERVICE start.
        var waiting: HvfFileDropStaging.Summary?
        var sent = false
        var started = false
        /// The user was told what a suspend does to this copy.
        var suspendWarned = false
        var files = (done: 0, total: 0)
        var bytes = (done: Int64(0), total: Int64(0))
        // Both protocols count regular files, not the folders they also transfer.
        var foldersOnly: Bool { staged.folders > 0 && staged.files == 0 }
    }

    private var earlierIssue: (message: String, count: Int, linuxPaths: [String])?
    private var jobs: [Job] = []
    private var noticeDismissal: Task<Void, Never>?
    private var refusedDrop: String?

    func isPending(_ id: String) -> Bool { jobs.contains { $0.id == id } }

    var hasPendingCopies: Bool { !jobs.isEmpty }

    /// What to tell the user instead of suspending, or nil to go ahead. The VM process ends with a suspend, and the
    /// copies with it: a folder stayed half copied on the Windows desktop without a word. Each copy is warned about
    /// once and never blocks the next Suspend, since one may not end: Windows can stop answering with the copy queued
    /// behind another request, and files can wait for Guest Tools that never start.
    func warningBeforeSuspend(paused: Bool) -> String? {
        guard jobs.contains(where: { !$0.suspendWarned }) else { return nil }
        for index in jobs.indices { jobs[index].suspendWarned = true }
        if jobs.allSatisfy({ $0.waiting != nil }) {
            return "Files are still waiting to be copied to Windows. Wait for the copy to finish, or suspend again to continue without copying them."
        }
        return "Files are still being copied to Windows. " + (paused ? "Resume the VM and wait" : "Wait")
            + " for the copy to finish, or suspend again to stop it, which can leave missing or incomplete files in Windows."
    }

    func refuse(_ text: String, itemName: String? = nil) {
        // A receipt for a copy already in flight must not look like success for this drop.
        if !jobs.isEmpty {
            refusedDrop = itemName.map { "“\($0)” wasn’t copied. Drop it again." }
                ?? "The other files weren’t copied. Drop them again."
        }
        notice = Notice(text: text, failed: true)
    }

    /// The close button on a failed notice. A finished drop's notice goes by itself.
    func dismiss() {
        guard notice?.failed == true else { return }
        refusedDrop = nil
        if jobs.isEmpty { notice = nil } else { show() }
    }

    /// A new job and its staging folder below `root`. With no other job in flight, whatever an
    /// earlier run left in `root` goes first.
    func begin(in root: URL, open: Bool = false, itemName: String? = nil,
               at: HvfGuestPixel? = nil) -> (id: String, staging: URL) {
        // A fresh drop replaces a refusal, including when the user retries before the queue drains.
        refusedDrop = nil
        if jobs.isEmpty {
            earlierIssue = nil
            Self.discard(root, root: root)
            Self.sweep(beside: root)
        }
        let id = UUID().uuidString
        let staging = root.appendingPathComponent(id, isDirectory: true)
        jobs.append(Job(id: id, staging: staging, open: open, at: at, itemName: itemName))
        show()
        return (id, staging)
    }

    func staged(_ id: String, _ summary: HvfFileDropStaging.Summary, sent: Bool) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard sent else {
            return finish(index, Notice(text: "Couldn’t start the copy. Try again in a moment.", failed: true))
        }
        jobs[index].sent = true
        // The warning for waiting files doesn't cover ones left incomplete in Windows.
        if jobs[index].waiting != nil { jobs[index].suspendWarned = false }
        jobs[index].waiting = nil
        jobs[index].staged = summary
        jobs[index].files.total = summary.files
        jobs[index].bytes.total = summary.bytes
        show()
    }

    /// Staged before Windows can take the files: they wait for `waitingForWindows()`.
    func waitForWindows(_ id: String, _ summary: HvfFileDropStaging.Summary) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].waiting = summary
        show()
    }

    /// The drops waiting for Windows, in drop order. Each one then gets `staged(_:_:sent:)`.
    func waitingForWindows()
        -> [(id: String, staging: URL, open: Bool, at: HvfGuestPixel?, summary: HvfFileDropStaging.Summary)] {
        jobs.compactMap { job in job.waiting.map { (job.id, job.staging, job.open, job.at, $0) } }
    }

    /// No Guest Tools will come to take them: the drops not sent yet end, also one still being prepared
    /// (its staging then finds it gone, as after a stop).
    func guestToolsMissing() { abandon(Self.noGuestToolsText) { !$0.sent } }

    func nothingToCopy(_ id: String, summary: HvfFileDropStaging.Summary) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if summary.skippedVM {
            return finish(index, Notice(text: "VM folders stay on your Mac. Choose the documents you want to copy.", failed: true))
        }
        finish(index, Notice(text: summary.unreadable > 0
            ? "Nothing was copied." + unreadable(summary)
            : "Nothing to copy. Choose regular files or folders instead of symbolic links or special files.", failed: true))
    }

    func stagingFailed(_ id: String, _ text: String = "Couldn’t prepare the files. Check their permissions and the free space on your Mac.") {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        finish(index, Notice(text: text, failed: true))
    }

    func consume(_ event: BvAgentEvent) {
        if linux, let ended = HvfLinuxFileDrop.ended(event),
           let index = jobs.firstIndex(where: { $0.id == ended.id && $0.sent }) {
            let job = jobs[index]
            let done = HvfLinuxFileDrop.result(job.id, exit: ended.exit, amount: amount(job))
            return finish(index, Notice(text: done.text + left(job.staged), failed: done.failed || job.staged.unreadable > 0,
                                        linuxPaths: done.linuxPaths), partial: ended.exit == 3)
        }
        guard case let .unknown(raw) = event else { return }
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        if HvfGuestResetRecord.matches(line) {
            var restart = "Windows restarted before confirming the copy."
            // The notice covers every sent drop. Only quote a file count when it belongs to just one.
            let sent = jobs.filter(\.sent)
            if !linux, sent.count == 1, let files = sent.first?.files, files.done > 0 {
                restart = "Windows restarted. The last update confirmed \(files.done) of \(Self.quantity(files.total, "file"))."
            }
            return abandon(HvfLinuxGuest.text("\(restart) Check for the files in Windows before you try again.", linux: linux))
        }
        if line == "BVQGA ready" { linuxLost?.cancel() }
        if line == "BVQGA lost" {
            linuxLost?.cancel()
            linuxLost = Task { [weak self, linuxLostSeconds] in
                try? await Task.sleep(nanoseconds: UInt64(linuxLostSeconds * 1_000_000_000))
                if !Task.isCancelled { self?.abandon(HvfLinuxFileDrop.unconfirmed) }
            }
        }
        let fields = line.split(separator: " ").map(String.init)
        if linux, fields.count == 4, fields[0] == "BVQGA", fields[1] == "progress", let copied = Int64(fields[3].dropFirst(6)),
           let index = jobs.firstIndex(where: { fields[2] == $0.id + "-files" && $0.sent }) {
            jobs[index].started = true
            jobs[index].bytes.done = min(copied, jobs[index].bytes.total) // tar adds some of its own
            return show()
        }
        guard fields.count >= 4, fields[0] == "BVAGENT", fields[1] == "DROP",
              let index = jobs.firstIndex(where: { $0.id == fields[3] && $0.sent }) else { return }
        let values = Dictionary(fields.compactMap { field -> (String, String)? in
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            return pair.count == 2 ? (pair[0], pair[1]) : nil
        }, uniquingKeysWith: { _, last in last })
        // start/done carry totals (`files=N`), progress/failed carry `files=done/total`.
        let files = values["files"].flatMap(Self.counts)
        let bytes = values["bytes"].flatMap(Self.counts)
        if let files { jobs[index].files = (Int(files.done ?? (fields[2] == "done" ? files.total : 0)), Int(files.total)) }
        if let bytes { jobs[index].bytes = (bytes.done ?? (fields[2] == "done" ? bytes.total : 0), bytes.total) }
        switch fields[2] {
        case "start", "progress":
            jobs[index].started = true
            show()
        case "done":
            let job = jobs[index]
            let amount = amount(job)
            let copied = "Copied to the Windows desktop (\(amount))."
            // DROPAT runs after the copy. A placement error must not suggest copying the files again.
            var done: Notice
            switch values["placed"] {
            case "copy", "move", "link":
                done = Notice(text: "Dropped into Windows (\(amount)).", failed: false)
            case "failed":
                done = Notice(text: "\(copied) Windows couldn’t drop the items into the window. Drag them from the desktop.", failed: true)
            case "too-many":
                done = Notice(text: "\(copied) Drag the items from the desktop in smaller groups.", failed: true)
            case "old-agent":
                done = Notice(text: "\(copied) This version of Guest Tools can’t drop items into a window. Drag them from the desktop.", failed: true)
            default: // No drop target, a desktop drop, or a helper without placement results.
                done = Notice(text: copied, failed: false)
            }
            // 'opened' counts selected items, which may include folders with multiple files.
            if job.open, let opened = values["opened"] {
                if opened == "old-agent" {
                    done = Notice(text: "\(copied) This version of Guest Tools can’t open items automatically.", failed: true)
                } else if let counts = Self.counts(opened), let ok = counts.done {
                    done = ok < counts.total
                        ? Notice(text: "\(copied) Open \(Self.quantity(counts.total - ok, "remaining item")) from the desktop.", failed: true)
                        : Notice(text: "\(copied) Opened \(Self.quantity(ok, "selected item")).", failed: false)
                }
            }
            // Not copied though the user chose them: the notice stays until it is closed.
            finish(index, Notice(text: done.text + left(job.staged), failed: done.failed || job.staged.unreadable > 0))
        case "failed":
            let job = jobs[index]
            let reason = fields.count > 4 ? fields[4] : ""
            let partial = job.files.done > 0 ? " Copied \(job.files.done) of \(Self.quantity(job.files.total, "file"))." : ""
            finish(index, Notice(text: Self.failureText(reason) + partial + left(job.staged), failed: true))
        default:
            break
        }
    }

    private func amount(_ job: Job) -> String {
        if job.foldersOnly { return Self.quantity(job.staged.folders, "folder") }
        let files = linux ? job.files.total : job.files.done
        let bytes = linux ? job.bytes.total : job.bytes.done
        return "\(Self.quantity(files, "file")), \(Self.size(bytes))"
    }

    private func left(_ job: HvfFileDropStaging.Summary) -> String {
        (job.skippedVM ? " VM folders stayed on your Mac." : "")
            + (job.skipped > 0 ? " Skipped \(Self.quantity(job.skipped, "unsupported item")) (symbolic links or special files)." : "")
            + unreadable(job)
    }

    private func unreadable(_ summary: HvfFileDropStaging.Summary) -> String {
        let count = summary.unreadable
        guard let first = summary.firstUnreadable else { return "" }
        let more = count > 1 ? " and \(Self.quantity(count - 1, "other item"))" : ""
        return " Your Mac couldn’t read “\(first)”\(more). Check the selection in Finder."
    }

    /// The VM stopped: nothing is in flight any more, and no notice outlives the run.
    func reset() {
        for job in jobs { Self.discard(job.staging) }
        jobs = []
        refusedDrop = nil
        earlierIssue = nil
        if notice != nil { notice = nil }
    }

    /// A staged tree, or the whole drops folder, is renamed aside next to that folder at once and deleted
    /// off the main actor: 20,000 cloned files took 0.6 s to delete. Whatever a quit or crash leaves
    /// aside goes with the next first drop (sweep).
    /// `url` is a job's staging folder inside `root` (the drops folder), or `root` itself.
    nonisolated static func discard(_ url: URL, root: URL? = nil) {
        let root = root ?? url.deletingLastPathComponent()
        let aside = root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent).\(UUID().uuidString).discarded")
        guard rename(url.path, aside.path) == 0 else {
            if errno != ENOENT { try? FileManager.default.removeItem(at: url) }
            return
        }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: aside) }
    }

    nonisolated static func sweep(beside root: URL) {
        let parent = root.deletingLastPathComponent(), prefix = root.lastPathComponent + ".", suffix = ".discarded"
        Task.detached(priority: .utility) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
            where name.hasPrefix(prefix) && name.hasSuffix(suffix) {
                // Only discard()'s UUID-named staging directories, not similarly named files or folders.
                let id = String(name.dropFirst(prefix.count).dropLast(suffix.count))
                let folder = parent.appendingPathComponent(name)
                guard UUID(uuidString: id)?.uuidString == id,
                      NativeRuntimeFileIdentity(directoryAt: folder.path) != nil else { continue }
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    static func failureText(_ reason: String) -> String {
        switch reason {
        case "agent-too-old":
            return "This version of Guest Tools can’t receive files. Check the VM in the library for an update message before trying again."
        case "guest-error":
            return "Windows couldn’t save the files. Check free disk space and write access to the Windows desktop."
        case "stalled", "agent-restarted":
            return "Guest Tools didn’t confirm the copy. Check for the files in Windows before you try again."
        case "read-error", "staging-unreadable":
            return "The copy stopped because the Mac couldn’t read a file. Check its permissions and try again."
        default:
            return "Couldn’t copy the files. Try again."
        }
    }

    /// Copies a guest reset cut off end as failed ones do: a drop still being prepared carries them into its own
    /// final notice. Shown on its own, the restart's notice gave way to that drop's progress and “Copied…”.
    private func abandon(_ text: String, where isLost: (Job) -> Bool = \.sent) {
        let lost = jobs.filter(isLost)
        guard !lost.isEmpty else { return }
        for job in lost { Self.discard(job.staging) }
        jobs.removeAll(where: isLost)
        let result = Notice(text: text, failed: true)
        guard jobs.isEmpty else {
            for job in lost { noteEarlierIssue(job, result) }
            notice = result
            return
        }
        notice = withEarlierIssue(result)
    }

    private func finish(_ index: Int, _ result: Notice, partial: Bool = false) {
        let job = jobs.remove(at: index)
        Self.discard(job.staging)
        guard jobs.isEmpty else {
            // Queued progress replaces this notice before the user can see what was skipped.
            // A count loses where Linux saved the files or which copy must not be repeated in full.
            if earlierIssue != nil, partial || !result.linuxPaths.isEmpty {
                let name = job.itemName.map { "“\($0)”: " } ?? ""
                earlierIssue?.message += "\n" + name + result.text
                earlierIssue?.linuxPaths += result.linuxPaths
            } else if result.failed || job.staged.skipped > 0 || job.staged.skippedVM {
                noteEarlierIssue(job, result)
            }
            return show()
        }

        let final = withEarlierIssue(result)
        notice = final
        noticeDismissal?.cancel()
        guard !final.failed else { return }
        let seconds = finishedNoticeSeconds
        noticeDismissal = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.jobs.isEmpty, self.notice == final else { return }
            self.notice = nil
        }
    }

    private func noteEarlierIssue(_ job: Job?, _ result: Notice) {
        if earlierIssue != nil { earlierIssue?.count += 1; return }
        let context = job?.itemName.map { "The earlier transfer of “\($0)” needs attention." }
            ?? "An earlier transfer needs attention."
        earlierIssue = ("\(context) \(result.text)", 1, result.linuxPaths)
    }

    private func withEarlierIssue(_ result: Notice) -> Notice {
        if let refusedDrop {
            self.refusedDrop = nil
            if earlierIssue != nil {
                earlierIssue?.message += "\n" + refusedDrop
            } else {
                noteEarlierIssue(nil, Notice(text: refusedDrop, failed: true))
            }
        }
        guard let issue = earlierIssue else { return result }
        earlierIssue = nil
        let others = issue.count > 1 ? " Review \(Self.quantity(issue.count - 1, "other transfer")) as well." : ""
        return Notice(text: "\(result.text)\n\(issue.message)\(others)", failed: true,
                      linuxPaths: result.linuxPaths + issue.linuxPaths)
    }

    private func show() {
        // Drops stage concurrently. A later drop can be copying while the first is still preparing.
        guard let job = jobs.first(where: \.started) ?? jobs.first(where: \.sent) ?? jobs.first else { return }
        let waiting = jobs.count > 1 ? " · \(jobs.count - 1) queued" : ""
        let text: String
        if job.waiting != nil {
            text = "The copy starts when Windows is ready…"
        } else if !job.sent {
            text = "Preparing to copy…"
        } else if job.foldersOnly {
            text = "Copying to \(linux ? "Linux" : "Windows") · \(amount(job))…"
        } else if linux, job.started {
            text = "Copying to Linux · \(Self.quantity(job.files.total, "file")) · \(Self.size(job.bytes.done)) / \(Self.size(job.bytes.total))"
        } else if linux {
            text = "Copying to Linux · \(amount(job))…"
        } else if !job.started {
            text = "Starting the copy to Windows…"
        } else {
            text = "Copying to Windows · \(job.files.done) of \(Self.quantity(job.files.total, "file")) · "
                + "\(Self.size(job.bytes.done)) / \(Self.size(job.bytes.total))"
        }
        notice = Notice(text: text + waiting, failed: false)
    }

    /// `done/total`, or a bare total.
    private static func counts(_ value: String) -> (done: Int64?, total: Int64)? {
        let parts = value.split(separator: "/").map { Int64($0) }
        switch parts.count {
        case 1: return parts[0].map { (nil, $0) }
        case 2: return parts[0].flatMap { done in parts[1].map { (done, $0) } }
        default: return nil
        }
    }

    private static func quantity(_ count: some BinaryInteger, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    private static func size(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
