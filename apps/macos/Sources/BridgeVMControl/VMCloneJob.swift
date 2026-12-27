import Foundation

/// A cancel may win until we commit to preparing the new identity and publishing the copy.
final class VMCloneJob: @unchecked Sendable {
    private enum Phase { case copying, cancelled, publishing }
    private let lock = NSLock()
    private var phase = Phase.copying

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

    /// Keep copyfile’s APFS clone and sparse fallback. On a slow drive macOS calls us during
    /// each file, not just between files. Never tell it to continue past a copy error.
    func copy(from source: String, to destination: String, flags: copyfile_flags_t) -> Bool {
        guard !isCancelled, let state = copyfile_state_alloc() else { return false }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { _, stage, _, _, _, context in
            guard stage != COPYFILE_ERR, let context else { return COPYFILE_QUIT }
            let job = Unmanaged<VMCloneJob>.fromOpaque(context).takeUnretainedValue()
            return job.isCancelled ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0,
              copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque()) == 0
        else { return false }
        return withExtendedLifetime(self) { copyfile(source, destination, state, flags) == 0 && !isCancelled }
    }
}
