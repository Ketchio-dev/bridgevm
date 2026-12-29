import Foundation

/// Finder's Open With > BridgeVM and files dropped on the Dock icon (ControlAppDelegate): the files
/// go to the running Windows like a drop on its window (copyDroppedFiles), and once they are
/// copied each one opens there with its default Windows app (file_drop.rs, `BVDROP ... open`).
@MainActor
enum HvfOpenFiles {
    static let noWindowsText = "Start a Windows VM, then open the selection again."
    static let whichWindowsText = "Several Windows VMs are running. Click the window of the one that should get the files, then open them again."

    /// The only running VM, else the running one whose display window is frontmost.
    static func target(sessions: [HvfEngineSession], frontToBack: [HvfEngineSession]) -> HvfEngineSession? {
        let running = sessions.filter(\.runsWindows)
        if running.count == 1 { return running[0] }
        return frontToBack.first { front in running.contains { $0 === front } }
    }

    /// Shows the target VM's window and copies `urls` there to be opened, or says in one sentence
    /// why nothing happens. Returns the staging work so tests can wait for it.
    @discardableResult
    static func open(_ urls: [URL], sessions: [HvfEngineSession], frontToBack: [HvfEngineSession],
                     library: LibraryModel? = nil,
                     present: @escaping (HvfEngineSession) -> Void, tell: @escaping (String) -> Void) -> Task<Void, Never>? {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return nil }
        guard let session = target(sessions: sessions, frontToBack: frontToBack) else {
            if let library {
                // After the open event, so Open With can show the question over the library.
                return Task {
                    await chooseDestination(for: files, running: sessions.filter(\.runsWindows),
                                            library: library, choose: ask, present: present, tell: tell)
                }
            }
            tell(sessions.contains(where: \.runsWindows) ? whichWindowsText : noWindowsText)
            return nil
        }
        present(session)
        return session.copyDroppedFiles(files, open: true)
    }
}

/// Open With > BridgeVM while BridgeVM was closed launches it, and the files arrive before the library
/// has loaded and before the VMs set to start with BridgeVM have started: they were refused with "Start
/// a Windows VM". They wait for the library's startup instead (NativeRuntimeLibraryStartup).
@MainActor
enum HvfOpenFilesAtLaunch {
    private(set) static var libraryStarted = false
    private static var waiting: [URL] = []
    private static var deliver: (([URL], [HvfEngineSession]) -> Void)?

    /// Auto-start presents each VM in turn. A Windows VM already in front can take the files now,
    /// even while it boots; a later window must not take its place.
    static func receive(_ urls: [URL], frontToBack: [HvfEngineSession],
                        deliver: @escaping ([URL], [HvfEngineSession]) -> Void) {
        if libraryStarted || frontToBack.first?.runsWindows == true {
            return deliver(urls, frontToBack)
        }
        waiting += urls
        self.deliver = deliver
    }

    /// The library has loaded and auto-start has run: the files that waited go now.
    static func libraryDidStart() {
        guard !libraryStarted else { return }
        libraryStarted = true
        let urls = waiting
        waiting = []
        // Without a front Windows VM at open time, use the sole Windows VM or ask which one.
        if !urls.isEmpty { deliver?(urls, []) }
        deliver = nil
    }

    /// Tests start from a fresh launch. Not DEBUG-only: the release check also builds the tests.
    static func resetForTests() { libraryStarted = false; waiting = []; deliver = nil }
}

extension HvfEngineSession {
    /// A booting Windows VM can stage files now and send them when Guest Tools starts.
    var runsWindows: Bool {
        switch connectionState {
        case .booting, .connected: return !isLinuxGuest
        case .stopped, .stopping, .timedOut: return false
        }
    }
}
