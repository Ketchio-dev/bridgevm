import Foundation
import SwiftUI

/// Windows pauses only once a write finds the drive with its disk full (HvfGuestPause); this warns
/// before. The session's poll reads that drive's free space at most every `interval` while Windows
/// runs. Below `threshold` one dismissible sentence shows, once per run, gone when space comes back.
@MainActor
final class HvfLowSpaceNotice: ObservableObject {
    nonisolated static let threshold: Int64 = 5_000_000_000
    static let interval: TimeInterval = 30
    @Published private(set) var text: String?
    private var warnedDrive: String?
    private var shown = false
    private var checkedAt: TimeInterval?

    private(set) var reading: Task<Void, Never>?

    /// A volume capacity query can take longer than a display frame. Input also polls the
    /// session, so do all the filesystem work away from the main actor.
    func refresh(now: TimeInterval, session: HvfEngineSession) {
        guard reading == nil, checkedAt.map({ now - $0 >= Self.interval }) ?? true else { return }
        checkedAt = now
        let path = session.config.targetDiskPath, available = session.freeSpace
        reading = Task { [weak self, weak session] in
            guard !Task.isCancelled, self != nil, session != nil else { return }
            let (free, drive) = await Task.detached(priority: .utility) {
                let disk = URL(fileURLWithPath: path, isDirectory: false).resolvingSymlinksInPath()
                let free = available(disk)
                return (free, (free ?? Self.threshold) < Self.threshold ? HvfVMDrive.name(of: disk) : nil)
            }.value
            guard !Task.isCancelled, let self else { return }
            reading = nil
            guard let free, let session, session.canCheckSpace, session.config.targetDiskPath == path else { return }
            update(free: free, drive: drive, running: session.pause == .running)
        }
    }

    /// A paused VM can clear an old warning but never gains a new one.
    func update(free: Int64, drive: String?, running: Bool) {
        if free >= Self.threshold {
            if text != nil { text = nil }
        } else if !running {
            return // paused: left as it is until Windows runs again
        } else if !shown || text != nil { // dismissed, or space came back: not again this run
            shown = true
            warnedDrive = drive
            text = Self.text(free: free, drive: warnedDrive)
        }
    }

    /// A data disk can fill a different drive than the one we warned about.
    func pausedForFullDrive(_ drive: String?) {
        if text != nil, drive == warnedDrive { dismiss() }
    }

    func dismiss() { text = nil }
    func reset() {
        reading?.cancel()
        reading = nil
        text = nil
        shown = false
        checkedAt = nil
    }

    static func text(free: Int64, drive: String?) -> String {
        let size = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        let place = drive.map { "“\($0)”" } ?? "your Mac"
        return "Only \(size) is left on \(place). Windows pauses if it fills up, so free up space or delete snapshots."
    }
}

extension HvfEngineSession {
    /// From poll(): the low-space notice for the drive with this run's disk, while Windows runs.
    func refreshLowSpace() {
        if driveDisconnected {
            if lowSpaceNotice.text != nil { lowSpaceNotice.dismiss() }
            return
        }
        guard canCheckSpace else { return }
        lowSpaceNotice.refresh(now: ownedStartNow(), session: self)
    }

    fileprivate var canCheckSpace: Bool {
        guard !driveDisconnected else { return false }
        switch connectionState {
        case .booting, .connected: return true
        case .stopped, .stopping, .timedOut: return false
        }
    }
}
