/// device_shape.rs prints one indented block before the guest runs. A missing,
/// malformed or duplicate primary GPU row is not evidence of a disabled device.
struct HvfDeviceShape {
    private enum Phase { case waiting, reading, finished }
    private var phase = Phase.waiting
    private(set) var virtioGPUDevicePresent: Bool?

    mutating func consume(_ event: BvAgentEvent) {
        guard phase != .finished else { return }
        if phase == .waiting {
            switch event {
            case .unknown("BridgeVM device shape:"): phase = .reading
            case .ready, .serviceStart: phase = .finished
            default: break
            }
            return
        }
        guard case let .unknown(line) = event, line.hasPrefix("  ") else { phase = .finished; return }
        guard line.hasPrefix("  virtio-gpu-pci:") else { return }
        if virtioGPUDevicePresent != nil {
            virtioGPUDevicePresent = nil
            phase = .finished
        } else if line == "  virtio-gpu-pci: disabled" {
            virtioGPUDevicePresent = false
        } else if line.wholeMatch(of: #/  virtio-gpu-pci: 00:05\.0 vendor=0x1af4 device=0x[0-9a-f]{4} class=0x038000 bar1_msix_size=0x1000 bar4_modern_mmio_size=0x4000/#) != nil {
            virtioGPUDevicePresent = true
        } else {
            phase = .finished
        }
    }
}
