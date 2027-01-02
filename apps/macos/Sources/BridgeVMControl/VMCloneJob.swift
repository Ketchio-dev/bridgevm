import Foundation

/// A cancel may win until we commit to preparing the new identity and publishing the copy.
final class VMCloneJob: @unchecked Sendable {
    private enum Phase { case copying, cancelled, publishing }
    private let lock = NSLock()
    private var phase = Phase.copying
    let omittedSnapshots: String?

    init(omittingSnapshotsIn bundle: URL? = nil) {
        omittedSnapshots = bundle.map { HvfWindowsSnapshotStore.directory(bundle: $0).path }
    }

    var isCancelled: Bool { lock.withLock { phase == .cancelled } }
    var canCancel: Bool { lock.withLock { phase == .copying } }

    func cancel() {
        lock.withLock { if phase == .copying { phase = .cancelled } }
    }

    func beginPublication() -> Bool {
        lock.withLock {
            guard phase == .copying else { return false }
            phase = .publishing
            return true
        }
    }

    /// Only the synchronous copyfile call and its callbacks use this context.
    private final class Copy {
        let job: VMCloneJob
        let total: off_t
        let progress: ((Int) -> Void)?
        var lastPercent = 0

        init(_ job: VMCloneJob, source: String, progress: ((Int) -> Void)?) {
            self.job = job
            self.progress = progress
            var info = stat()
            total = progress != nil && stat(source, &info) == 0 ? info.st_size : 0
        }

        func report(_ state: copyfile_state_t) {
            var bytes: off_t = 0
            guard let progress, total > 0, copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &bytes) == 0 else { return }
            let percent = min(99, Int(Double(bytes) / Double(total) * 100))
            if percent > lastPercent { lastPercent = percent; progress(percent) }
        }
    }

    /// Keep copyfile’s APFS clone and sparse fallback. On a slow drive macOS calls us during
    /// each file, not just between files. Never tell it to continue past a copy error.
    func copy(from source: String, to destination: String, flags: copyfile_flags_t, progress: ((Int) -> Void)? = nil) -> Bool {
        guard !isCancelled, let state = copyfile_state_alloc() else { return false }
        defer { copyfile_state_free(state) }
        let copy = Copy(self, source: source, progress: progress)
        let callback: copyfile_callback_t = { what, stage, state, path, _, context in
            guard stage != COPYFILE_ERR, let context else { return COPYFILE_QUIT }
            let copy = Unmanaged<Copy>.fromOpaque(context).takeUnretainedValue()
            let job = copy.job
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state { copy.report(state) }
            if job.isCancelled { return COPYFILE_QUIT }
            if what == COPYFILE_RECURSE_DIR, stage == COPYFILE_START, let skip = job.omittedSnapshots,
               let path, String(cString: path) == skip { return COPYFILE_SKIP }
            return COPYFILE_CONTINUE
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(copy).toOpaque()) == 0
        else { return false }
        guard withExtendedLifetime(copy, { copyfile(source, destination, state, flags) == 0 && !isCancelled }) else { return false }
        guard omittedSnapshots != nil else { return true }
        // copyfile may create an empty directory before reporting COPYFILE_START. Never publish
        // a duplicate with history when the user explicitly left it out.
        let snapshots = HvfWindowsSnapshotStore.directory(bundle: URL(fileURLWithPath: destination))
        var info = stat()
        if lstat(snapshots.path, &info) != 0 { return errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFDIR && (try? FileManager.default.contentsOfDirectory(atPath: snapshots.path))?.isEmpty == true
    }
}
