import Accelerate
import AppKit
import ImageIO
import UniformTypeIdentifiers

extension VMConfig {
    /// A new opt-in gets a new file, even if a deleted VM's name and folder are reused.
    var libraryPreviewName: String? { libraryScreenPreview.map { "screen-\($0.uuidString).jpg" } }
}

/// Opt-in pictures for the library. Keep the JPEG beside vm.json, not in the guest bundle:
/// it stays on this Mac when the VM moves and isn't copied by Duplicate.
@MainActor
final class HvfScreenPreviews: ObservableObject {
    static let shared = HvfScreenPreviews()
    @Published private(set) var images: [URL: CGImage] = [:]

    private final class Run {
        let owner: HvfOwnedRuntimeIdentity
        init(_ owner: HvfOwnedRuntimeIdentity) { self.owner = owner }
        var next: TimeInterval = 0
        var sequence = UInt64.max
        var reading: Task<Void, Never>?
        var changed = false
    }
    private var runs: [URL: Run] = [:]

    static func file(for config: VMConfig, root: URL) -> URL? {
        guard let name = config.libraryPreviewName, config.engineKind == .hvfEngine,
              config.installPending != true, config.experimental3DAllowed != true else { return nil }
        return root.appendingPathComponent(config.slug).appendingPathComponent(name)
    }

    func isLive(_ file: URL) -> Bool { runs[file]?.changed == true }

    func load(_ file: URL) {
        guard runs[file] == nil else { return }
        let image = Self.readJPEG(file)
        if image != nil || images[file] != nil { images[file] = image }
    }

    private static func readJPEG(_ file: URL) -> CGImage? {
        let fd = HvfFramebufferFileIdentity.open(file.path)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let size = HvfFramebufferFileIdentity.length(fd, matching: file.path), size > 0, size <= 1024 * 1024,
              let data = try? handle.read(upToCount: size), data.count == size,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) == UTType.jpeg.identifier as CFString else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: LibraryScreenCopy.limit] as CFDictionary)
    }

    @discardableResult
    func poll(_ session: HvfEngineSession, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Task<Void, Never>? {
        // An attachment hasn't prepared its own display.fb. Advanced Controls can also boot
        // different media in the same folder. Only the launch that owns these pixels counts.
        guard let controller = session.ownedController, let context = controller.config.libraryContext,
              context.config.libraryScreenPreview != nil, !session.attachedToExistingProcess,
              session.ownedProcessIdentity == controller.identity,
              session.connectionState != .stopped, session.connectionState != .stopping,
              let file = Self.file(for: context.config, root: context.rootURL) else { return nil }
        if controller.runnerExit != nil {
            // Process exit can arrive before the runner's final .complete on stdout.
            // Keep a saveable frame until completion or a confirmed failure.
            if session.runnerDiedWithoutCleanup, controller.config.rollback || controller.failure != nil {
                stopped(session)
            }
            return nil
        }
        if runs[file]?.owner != controller.identity {
            let launch = controller.config, paths = HvfWindowsBackend(context.config, libraryRoot: context.rootURL)
            guard !launch.virtioGpu3d, launch.targetDiskPath == paths.targetDiskPath,
                  launch.uefiVarsPath == paths.uefiVarsPath, launch.evidenceDir == paths.evidenceDir else { return nil }
            // A temporary disk survives suspend. Its original source may have been an override.
            if launch.rollback {
                guard session.guiStartOperation?.expectsResume != true, !session.observedResume else { return nil }
                clear(file)
            } else {
                runs[file] = nil // A retry can replace the old runner before its output ends.
                load(file)
            }
            runs[file] = Run(controller.identity)
        }
        guard let run = runs[file], run.reading == nil, now >= run.next else { return nil }
        run.next = now + 2
        let path = controller.config.evidenceDir + "/" + HvfGuestDisplay.first.framebuffer
        let shown = run.sequence
        run.reading = Task {
            let frame = await Task.detached(priority: .utility) { LibraryScreenCopy.read(path, shown: shown) }.value
            // A late frame from a discarded disk must never become the next run's picture.
            guard runs[file] === run else { return }
            run.reading = nil
            guard !session.storageRegistrationChanged else { clear(file); return }
            guard let (sequence, image) = frame else { return }
            run.sequence = sequence
            if let image {
                run.changed = true
                images[file] = image
            }
        }
        return run.reading
    }

    func stopped(_ session: HvfEngineSession) {
        guard let controller = session.ownedController, let context = controller.config.libraryContext,
              let file = Self.file(for: context.config, root: context.rootURL), runs[file]?.owner == controller.identity,
              let run = runs.removeValue(forKey: file) else { return }
        if session.storageRegistrationChanged { images[file] = nil; return }
        // Temporary and unconfirmed runs must not replace the last saved desktop.
        if controller.config.rollback || session.runnerDiedWithoutCleanup { load(file); return }
        guard run.changed, let image = images[file] else { return }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { return }
        do { try VMRegistrationWriter.write(data as Data, to: file) }
        catch { NSLog("BridgeVM: couldn’t save the library screen preview.") }
    }

    func clear(_ file: URL) {
        runs[file] = nil
        if images[file] != nil { images[file] = nil }
    }
}

extension HvfEngineSession {
    func setLibraryScreenPreview(_ enabled: Bool) -> String? {
        guard let context = config.libraryContext else { return nil }
        if enabled == (context.config.libraryScreenPreview != nil) { return nil }
        let message = saveLibraryPreference("Show screen in library", publish: { VMRegistrationWriter.commit($0, to: $1) }) {
            $0.libraryScreenPreview = enabled ? UUID() : nil
        }
        guard !enabled, let name = context.config.libraryPreviewName,
              config.libraryContext?.config.libraryScreenPreview == nil else { return message }
        let file = context.rootURL.appendingPathComponent(context.config.slug).appendingPathComponent(name)
        HvfScreenPreviews.shared.clear(file)
        if unlink(file.path) != 0, errno != ENOENT {
            return "Previews are off, but the last picture is still on this Mac. Remove “\(name)” from this VM’s library folder."
        }
        return message
    }
}

/// Scale straight from the mapped rows inside the display reader's seqlock. Never retain a full desktop.
private struct LibraryScreenCopy: HvfFramebufferFrameDestination {
    static let limit = 448
    var image: CGImage?

    static func read(_ path: String, shown: UInt64) -> (UInt64, CGImage?)? {
        guard !FileManager.default.fileExists(atPath: path + ".iosurface"),
              let map = HvfFramebufferMapping(path: path) else { return nil }
        var copy = Self()
        guard case let .frame(_, _, sequence, _) = HvfFramebufferFrameReader().read(
            map.pointer, length: map.length, shown: shown, into: &copy) else { return nil }
        return (sequence, copy.image)
    }

    mutating func discard() { image = nil }

    mutating func copy(_ frame: HvfFramebufferFrame) -> Bool {
        let longest = max(Self.limit, frame.width, frame.height)
        let width = max(1, frame.width * Self.limit / longest), height = max(1, frame.height * Self.limit / longest)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info), let pixels = context.data else { return false }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: frame.pixels), height: UInt(frame.height),
                                   width: UInt(frame.width), rowBytes: frame.stride)
        var small = vImage_Buffer(data: pixels, height: UInt(height), width: UInt(width), rowBytes: width * 4)
        guard vImageScale_ARGB8888(&source, &small, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return false }
        // Ignore blank boot/shutdown frames and the unused fourth byte of each pixel.
        let colors = pixels.assumingMemoryBound(to: UInt32.self)
        if (1..<(width * height)).contains(where: { (colors[$0] ^ colors[0]) & 0x00ff_ffff != 0 }) {
            image = context.makeImage()
        }
        return true
    }
}
