import Darwin
import Foundation

/// The files a run's typing went through: `input.ctl` (the VMM keyboard, which takes a Windows password at the
/// sign-in screen as `KEY text-hex:`) and the guest control file (Guest Tools typing as base64 `TEXTINPUT`).
/// Taken as they were at launch; once the run has ended they are emptied, and only those same files: a path the
/// settings point at since, or a file that replaced one, is someone else's.
struct HvfTypedInputFiles {
    private let files: [(path: String, device: dev_t, inode: ino_t)]

    init(config: HvfEngineConfig) {
        let input = URL(fileURLWithPath: config.evidenceDir).appendingPathComponent("input.ctl").path
        files = [input, config.ctlFilePath].compactMap { path in
            var value = stat()
            guard lstat(path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { return nil }
            return (path, value.st_dev, value.st_ino)
        }
    }

    /// After the runner and its helper are gone; emptied in place.
    func forget() {
        for file in files {
            let descriptor = open(file.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            var actual = stat()
            guard fstat(descriptor, &actual) == 0, actual.st_dev == file.device, actual.st_ino == file.inode,
                  actual.st_mode & S_IFMT == S_IFREG, actual.st_uid == geteuid(), actual.st_nlink == 1,
                  actual.st_size > 0 else { continue }
            _ = ftruncate(descriptor, 0)
        }
    }
}
