// Run: xcrun swift scripts/macos/guest-host.swift
// Exit 0 means the report completed, not that a macOS guest can boot.
import Foundation
import Security
import Virtualization

if CommandLine.arguments.count > 1 {
    let usage = "Usage: xcrun swift scripts/macos/guest-host.swift (host only; no image arguments)"
    if CommandLine.arguments.dropFirst() == ["--help"] {
        print(usage)
        exit(0)
    }
    FileHandle.standardError.write(Data("\(usage)\n".utf8))
    exit(64)
}

// VZMacOSRestoreImage.h requires this even for loading local metadata.
// Inspect the running interpreter, not the BridgeVM app or the host in general.
let entitlement = "com.apple.security.virtualization"
func interpreterEntitlement() -> String {
    guard let task = SecTaskCreateFromSelf(nil) else { return "unknown" }
    var error: Unmanaged<CFError>?
    let value = SecTaskCopyValueForEntitlement(task, entitlement as CFString, &error)
    if error?.takeRetainedValue() != nil { return "unknown" }
    guard let value else { return "absent" }
    return (value as? Bool).map(String.init) ?? "unknown"
}

print("Host: macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("Interpreter \(entitlement): \(interpreterEntitlement())")
if #available(macOS 11, *) {
    print("VZVirtualMachine.isSupported (general virtualization): \(VZVirtualMachine.isSupported)")
    let config = VZVirtualMachineConfiguration.self
    print("General VM limits, not macOS image requirements or free resources:")
    print("  CPUs: \(config.minimumAllowedCPUCount)...\(config.maximumAllowedCPUCount)")
    let minBytes = config.minimumAllowedMemorySize
    let maxBytes = config.maximumAllowedMemorySize
    print("  Memory: \(minBytes)...\(maxBytes) bytes (1 MiB steps)")
} else {
    print("Virtualization.framework requires macOS 11 or later.")
}

#if arch(arm64)
if #available(macOS 12, *) {
    let platform = NSStringFromClass(VZMacPlatformConfiguration.self)
    let loader = NSStringFromClass(VZMacOSBootLoader.self)
    print("Mac guest APIs (arm64): \(platform), \(loader)")
    print("No image or VM configuration tested.")
    if VZVirtualMachine.isSupported {
        print("Next: use a process with \(entitlement) to inspect a local restore image.")
        print("Check VZMacOSRestoreImage.mostFeaturefulSupportedConfiguration for a matching model and minimum CPUs and memory.")
    } else {
        print("Virtualization unavailable. No VM configuration can validate on this host.")
    }
} else {
    print("Mac guest APIs require macOS 12 or later on Apple silicon.")
}
#else
print("Mac guest APIs are unavailable to this process. Run natively on Apple silicon with macOS 12 or later.")
#endif
