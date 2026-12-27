// Mount only the already verified read-only partition. The parent bounds this process
// and detaches the clone even if the mount completes after a timeout.
import DiskArbitration
import Foundation

let args = CommandLine.arguments
guard args.count == 3, let session = DASessionCreate(nil),
      let disk = DADiskCreateFromBSDName(nil, session, args[1]) else { exit(1) }
DASessionScheduleWithRunLoop(session, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let mount = URL(fileURLWithPath: args[2], isDirectory: true)
let flags = ["rdonly" as CFString, "nobrowse" as CFString]
var options: [Unmanaged<CFString>?] = flags.map { .passUnretained($0) } + [nil]
DADiskMountWithArguments(disk, mount as CFURL, 0, { _, error, _ in
    exit(error == nil ? 0 : 1)
}, nil, &options)
CFRunLoopRun()
exit(1)
