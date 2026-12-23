#if canImport(AppKit)
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The newest screen of each VM, small, for the library: read from display.fb every two seconds while Windows runs and
/// kept in the VM's folder once it stops. A VM that discards its changes at shutdown keeps none. With 3D graphics the
/// screen is not in display.fb, so the library shows the emblem or the last screen kept.
@MainActor
final class HvfScreenPreviews: ObservableObject {
    static let shared = HvfScreenPreviews()
    static let interval: TimeInterval = 2
    private nonisolated static let width = 448

    /// By the VM's folder.
    @Published private(set) var images: [String: CGImage] = [:]
    private struct Run { var next: TimeInterval = 0, sequence = UInt64.max }
    private var runs: [String: Run] = [:]

    static func file(bundlePath: String) -> URL {
        URL(fileURLWithPath: bundlePath).appendingPathComponent("metadata/last-screen.jpg")
    }

    /// A library view appears. Without a run the folder decides: another VM can have taken a deleted one's place.
    func load(bundlePath: String) {
        guard runs[bundlePath] == nil else { return }
        let source = CGImageSourceCreateWithURL(Self.file(bundlePath: bundlePath) as CFURL, nil)
        let image = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        if image != nil || images[bundlePath] != nil { images[bundlePath] = image }
    }

    /// Each poll of a session.
    func poll(_ session: HvfEngineSession, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let bundlePath = session.config.libraryContext?.config.bundlePath,
              session.connectionState != .stopped, session.connectionState != .stopping else { return }
        if runs[bundlePath] == nil { load(bundlePath: bundlePath) }
        var run = runs[bundlePath] ?? Run()
        guard now >= run.next else { return }
        run.next = now + Self.interval
        defer { runs[bundlePath] = run }
        let path = session.config.evidenceDir + "/" + HvfGuestDisplay.first.framebuffer
        guard !FileManager.default.fileExists(atPath: path + ".iosurface"),
              let mapping = HvfFramebufferMapping(path: path) else { return }
        var copy = HvfFramebufferImageCopy()
        let read = HvfFramebufferFrameReader().read(mapping.pointer, length: mapping.length, shown: run.sequence, into: &copy)
        guard case let .frame(width, height, sequence, _) = read, let buffer = copy.buffer,
              let frame = HvfFramebufferImageFactory().make(buffer: buffer, byteCount: copy.byteCount,
                                                            width: width, height: height, stride: copy.stride) else { return }
        run.sequence = sequence
        Task.detached(priority: .utility) {
            guard let small = Self.small(frame) else { return }
            await self.show(small, bundlePath: bundlePath)
        }
    }

    private func show(_ image: CGImage, bundlePath: String) {
        if runs[bundlePath] != nil { images[bundlePath] = image }
    }

    /// Windows stopped or was suspended.
    func stopped(_ session: HvfEngineSession) {
        guard let config = session.config.libraryContext?.config, runs.removeValue(forKey: config.bundlePath) != nil else { return }
        if session.config.rollback { return load(bundlePath: config.bundlePath) }
        guard let image = images[config.bundlePath] else { return }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { return }
        let file = Self.file(bundlePath: config.bundlePath)
        do {
            try (data as Data).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            NSLog("BridgeVM library: the VM's last screen was not kept: \(error.localizedDescription)")
        }
    }

    /// nil for a screen of one color, as while Windows starts: the picture before it says more.
    nonisolated static func small(_ frame: CGImage) -> CGImage? {
        let width = min(Self.width, frame.width), height = max(1, frame.height * width / frame.width)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let pixels = context.data?.bindMemory(to: UInt32.self, capacity: width * height),
              (1..<(width * height)).contains(where: { pixels[$0] != pixels[0] }) else { return nil }
        return context.makeImage()
    }
}
#endif
