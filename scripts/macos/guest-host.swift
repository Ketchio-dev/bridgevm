// Host only: xcrun swift scripts/macos/guest-host.swift
// Image metadata: scripts/macos/guest-host.sh --ipsw /absolute/path/to/Restore.ipsw
// Neither mode validates a VM configuration or tests whether a guest can boot.
import Foundation
import Security
import Virtualization

func fail(_ message: String, status: Int32 = 1) -> Never {
    fflush(nil)
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(status)
}

let usage = """
Usage: scripts/macos/guest-host.sh [--ipsw /absolute/path/to/Restore.ipsw]
Without arguments, report host limits only. For metadata, use a fully local
file in a trusted directory, with no symlinks. Keep the path unchanged during
inspection. No installation or boot test.
"""
let args = CommandLine.arguments.dropFirst()
if args == ["--help"] {
    print(usage)
    exit(0)
}
if !args.isEmpty && !(args.count == 2 && args.first == "--ipsw") {
    fail(usage, status: 64)
}

// VZMacOSRestoreImage.h requires this even for loading local metadata.
let entitlement = "com.apple.security.virtualization"
func processEntitlement() -> String {
    guard let task = SecTaskCreateFromSelf(nil) else { return "unknown" }
    var error: Unmanaged<CFError>?
    let value = SecTaskCopyValueForEntitlement(task, entitlement as CFString, &error)
    if error?.takeRetainedValue() != nil { return "unknown" }
    guard let value else { return "absent" }
    return (value as? Bool).map(String.init) ?? "unknown"
}

#if arch(arm64)
// Reject mounted network paths before probing the file. MNT_NOWAIT uses the
// kernel's cached mount table, without requesting fresh server statistics.
func onRemoteMount(_ path: String) -> Bool {
    var mounts: UnsafeMutablePointer<statfs>?
    let count = getmntinfo(&mounts, MNT_NOWAIT)
    guard count > 0, let mounts else { fail("Cannot determine local volumes. Check mounted disks and retry.") }
    let candidate = (path + "/").lowercased()
    for var fs in UnsafeBufferPointer(start: mounts, count: Int(count)) where fs.f_flags & UInt32(MNT_LOCAL) == 0 {
        let mount = withUnsafeBytes(of: &fs.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        if mount == "/" || candidate.hasPrefix(mount.lowercased() + "/") { return true }
    }
    return false
}

@available(macOS 12, *)
func inspect(_ path: String) async {
    guard path.hasPrefix("/"), path.lowercased().hasSuffix(".ipsw"),
          !path.contains("//"), !path.contains("/../"), !path.contains("/./") else {
        fail("Supply an absolute .ipsw file path without URLs, . or .. components.", status: 64)
    }
    // Do not trigger automounts or materialize cloud placeholders in this process.
    guard setiopolicy_np(IOPOL_TYPE_VFS_TRIGGER_RESOLVE, IOPOL_SCOPE_PROCESS, IOPOL_VFS_TRIGGER_RESOLVE_OFF) == 0,
          setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                         IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
        fail("Cannot disable automatic mounts or cloud file retrieval. Use host-only mode.")
    }
    let localOnly = "Use a regular, fully resident .ipsw file on a local disk."
    guard !onRemoteMount(path) else { fail(localOnly) }
    let fd = open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else {
        fail("Cannot access IPSW (\(String(cString: strerror(errno)))). Check the path and avoid symlinks.")
    }
    defer { close(fd) }
    var file = stat()
    var volume = statfs()
    guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
          file.st_flags & UInt32(SF_DATALESS) == 0, fstatfs(fd, &volume) == 0,
          volume.f_flags & UInt32(MNT_LOCAL) != 0 else { fail(localOnly) }

    // VZ reopens by URL, so use a trusted path that won't change during inspection.
    let url = URL(fileURLWithPath: path, isDirectory: false)
    let image: VZMacOSRestoreImage
    do {
        image = try await VZMacOSRestoreImage.image(from: url)
    } catch {
        // Localized errors can include the private image path.
        fail("Virtualization.framework could not load the IPSW (error \((error as NSError).code)). " +
             "Check that it is a readable, complete macOS restore image.")
    }
    let os = image.operatingSystemVersion
    let version = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
    print("Restore image: macOS \(version), build \(image.buildVersion.debugDescription)")
    if #available(macOS 13, *), !image.isSupported {
        fail("This host does not support the image. Choose a compatible macOS restore image.")
    }
    guard let requirements = image.mostFeaturefulSupportedConfiguration,
          requirements.hardwareModel.isSupported else {
        fail("No supported Mac hardware model for this host and image. Try another macOS restore image.")
    }
    // The model's public representation is opaque. Don't serialize it or invent a model name.
    let cpus = requirements.minimumSupportedCPUCount
    let bytes = requirements.minimumSupportedMemorySize
    print("Most featureful matching Mac hardware model: supported on this host")
    print("Image minimum for this model: \(cpus) CPUs, \(bytes) bytes RAM")
    let config = VZVirtualMachineConfiguration.self
    let mib: UInt64 = 1024 * 1024
    let minCPU = max(cpus, config.minimumAllowedCPUCount)
    let minRAM = max(bytes, config.minimumAllowedMemorySize)
    let roundedMiB = minRAM / mib + (minRAM % mib == 0 ? 0 : 1)
    guard minCPU <= config.maximumAllowedCPUCount, roundedMiB <= config.maximumAllowedMemorySize / mib else {
        fail("Image requirements exceed host limits. Choose another image or a larger host.")
    }
    print("Minimum within framework limits: \(minCPU) CPUs, \(roundedMiB) MiB RAM. No VM validated or booted.")
}
#endif

print("Host: macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
let access = processEntitlement()
print("Process \(entitlement): \(access)")
guard #available(macOS 11, *) else { fail("Virtualization.framework requires macOS 11 or later.") }
let supported = VZVirtualMachine.isSupported
print("VZVirtualMachine.isSupported (general virtualization): \(supported)")
let config = VZVirtualMachineConfiguration.self
print("General VM limits, not macOS image requirements or free resources:")
print("  CPUs: \(config.minimumAllowedCPUCount)...\(config.maximumAllowedCPUCount)")
print("  Memory: \(config.minimumAllowedMemorySize)...\(config.maximumAllowedMemorySize) bytes (1 MiB steps)")

#if arch(arm64)
guard #available(macOS 12, *) else { fail("Mac guest APIs require macOS 12 or later on Apple silicon.") }
let platform = NSStringFromClass(VZMacPlatformConfiguration.self)
let loader = NSStringFromClass(VZMacOSBootLoader.self)
print("Mac guest APIs (arm64): \(platform), \(loader)")
guard supported else { fail("Virtualization unavailable. No VM configuration can validate on this host.") }
if let path = args.last {
    guard access == "true" else {
        fail("Image inspection requires \(entitlement). Run scripts/macos/guest-host.sh instead.")
    }
    await inspect(path)
} else {
    print("No image or VM configuration tested. To inspect a local image:")
    print("  scripts/macos/guest-host.sh --ipsw /absolute/path/to/Restore.ipsw")
}
#else
fail("Mac guest APIs are unavailable to this process. Run natively on Apple silicon with macOS 12 or later.")
#endif
