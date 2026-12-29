import Darwin
import SwiftUI

/// A sample of the VM helper itself. The app, its other VMs and the
/// supervisor are separate processes. Mac CPU time is in Mach ticks.
struct LibraryVMUsage {
    let processStart: UInt64
    let time: UInt64
    let cpuTime: UInt64
    let footprint: UInt64

    static func read(_ pid: pid_t) -> Self? {
        var info = rusage_info_v0()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        guard result == 0 else { return nil }
        return Self(processStart: info.ri_proc_start_abstime, time: mach_absolute_time(),
                    cpuTime: info.ri_user_time + info.ri_system_time, footprint: info.ri_phys_footprint)
    }

    func cpuPercent(since earlier: Self) -> Double? {
        guard earlier.processStart == processStart, time > earlier.time, cpuTime >= earlier.cpuTime else { return nil }
        return 100 * Double(cpuTime - earlier.cpuTime) / Double(time - earlier.time)
    }
}

struct LibraryVMUsageDisclosure: View {
    let owner: HvfOwnedRunController
    @State private var showing = false

    var body: some View {
        DisclosureGroup("Mac resource use", isExpanded: $showing) {
            if showing { Reading(owner: owner).id(ObjectIdentifier(owner)) }
        }
        .accessibilityIdentifier("bridgevm.dashboard.mac-usage")
    }

    /// Only sample while the selected VM's disclosure is open. Keep the
    /// two-second updates here so they don't redraw the rest of the library.
    private struct Reading: View {
        let owner: HvfOwnedRunController
        @State private var cpu = "Measuring…"
        @State private var memory = "Measuring…"

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    LibraryMetadataLabel(title: "CPU usage", value: cpu, symbol: "cpu")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    LibraryMetadataLabel(title: "Memory footprint", value: memory, symbol: "memorychip")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .monospacedDigit()
                Text("For this VM’s engine only. 100% CPU is one Mac core.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 8)
            .task {
                var previous: LibraryVMUsage?
                while !Task.isCancelled {
                    let usage = owner.liveHelperPID.flatMap(LibraryVMUsage.read)
                    if let usage {
                        memory = VMResourceLimits.memoryText(mib: Int(usage.footprint >> 20))
                        if let previous, let percent = usage.cpuPercent(since: previous) {
                            cpu = percent.formatted(.number.precision(.fractionLength(1))) + "%"
                        } else {
                            cpu = "Measuring…"
                        }
                    } else {
                        memory = "Unavailable"
                        cpu = "Unavailable"
                    }
                    previous = usage
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }
}
