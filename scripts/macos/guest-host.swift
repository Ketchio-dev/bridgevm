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
Usage: scripts/macos/guest-host.sh [--json | --ipsw /absolute/path/to/Restore.ipsw]
Without arguments or with --json, report host limits only. For metadata, use a
fully local file in a trusted directory, with no symlinks. Keep the path unchanged
during inspection. No installation or boot test.
"""
let args = CommandLine.arguments.dropFirst()
if args == ["--help"] {
    print(usage)
    exit(0)
}
if args == ["--json"] {
    var macGuestAPIs = false
    #if arch(arm64)
    if #available(macOS 12, *) { macGuestAPIs = true }
    #endif
    guard #available(macOS 11, *) else { fail("Virtualization.framework requires macOS 11 or later.") }
    let supported = VZVirtualMachine.isSupported
    let config = VZVirtualMachineConfiguration.self
    let report: [String: Any] = [
        "general_vz_supported": supported,
        "minimum_cpu_count": config.minimumAllowedCPUCount,
        "maximum_cpu_count": config.maximumAllowedCPUCount,
        "cpu_count_step": 1,
        "minimum_memory_bytes": config.minimumAllowedMemorySize,
        "maximum_memory_bytes": config.maximumAllowedMemorySize,
        "memory_step_bytes": 1024 * 1024,
        "mac_guest_apis_available": macGuestAPIs,
        "configuration_validated": false,
        "guest_booted": false,
    ]
    let data = try JSONSerialization.data(withJSONObject: report, options: .sortedKeys)
    print(String(decoding: data, as: UTF8.self))
    exit(supported && macGuestAPIs ? 0 : 1)
}
if !args.isEmpty {
    guard args.count == 2, args.first == "--ipsw", let path = args.last, !path.hasPrefix("-") else {
        fail(usage, status: 64)
    }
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
@available(macOS 12, *)
func inspect(_ path: String) async {
    guard path.hasPrefix("/"), path.lowercased().hasSuffix(".ipsw"),
          !path.contains("//"), !path.contains("/../"), !path.contains("/./") else {
        fail("Supply an absolute .ipsw file path without URLs, . or .. components.", status: 64)
    }
    // Don't trigger automounts or materialize cloud placeholders during our checks.
    // The framework reopens the URL, so callers must supply a trusted, stable local path.
    guard setiopolicy_np(IOPOL_TYPE_VFS_TRIGGER_RESOLVE, IOPOL_SCOPE_PROCESS, IOPOL_VFS_TRIGGER_RESOLVE_OFF) == 0,
          setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                         IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
        fail("Cannot disable automatic mounts or cloud file retrieval. Use host-only mode.")
    }
    let localOnly = "Use a regular, fully resident .ipsw file on a local disk."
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
        let reason = error.localizedDescription.replacingOccurrences(of: path, with: "<image>")
        fail("Virtualization.framework could not load the IPSW (error \((error as NSError).code)): \(reason) " +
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

print("Host: \(ProcessInfo.processInfo.operatingSystemVersionString)")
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
