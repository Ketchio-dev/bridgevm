import AppKit
import ImageIO
import UniformTypeIdentifiers

extension HvfEngineSession {
    var canSaveScreen: Bool {
        switch connectionState {
        case .booting, .connected: return !runtimeStartupWorkerPending
        case .stopped, .stopping, .timedOut: return false
        }
    }
}

extension HvfDisplayWindowState {
    func saveScreenshot() {
        guard HvfVirtualMachineMenuState(session: session).savesScreen else { return }
        let second = session.secondDisplay.window?.isMainWindow == true
        let source = second ? session.secondDisplay.frameSource : session.frameSource
        guard let parent = second ? session.secondDisplay.window : window, parent.attachedSheet == nil else { return }
        guard let image = source.screenshot() else {
            tell("No picture yet. Wait for the VM to draw its screen and try again.")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = second ? "BridgeVM Display 2.png" : "BridgeVM Screenshot.png"
        panel.beginSheetModal(for: parent) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try HvfScreenshot.save(image, to: url)
                    }.value
                } catch {
                    self?.tell("Couldn’t save the screenshot. Choose a folder you can write to with enough free space.")
                }
            }
        }
    }
}

enum HvfScreenshot {
    static func save(_ image: CGImage, to url: URL) throws {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
        try (data as Data).write(to: url, options: .atomic)
    }
}
