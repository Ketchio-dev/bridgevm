import SwiftUI

/// Pending text only; the existing per-setting session methods own validation and persistence.
@MainActor
final class HvfVMSettingsDraft: ObservableObject {
    let session: HvfEngineSession
    @Published var name: String
    @Published var nameMessage: String?
    private var savedName: String
    private var renameNeedsConfirmation = false
    @Published var shareEnabled: Bool
    @Published var host: String
    @Published var guest: String
    @Published var toWindowsOnly: Bool
    @Published var forwards: String
    @Published var shareMessage: String?
    @Published var forwardsMessage: String?
    private var savedShare: HvfSharedFolderSelection?
    private var savedForwards: String

    init(session: HvfEngineSession) {
        self.session = session
        let initialName = session.config.libraryContext?.config.name ?? ""
        name = initialName
        savedName = initialName
        shareEnabled = session.config.shareHostDir != nil
        host = session.config.shareHostDir ?? ""
        guest = session.config.shareGuestDir ?? session.defaultShareGuestDir
        toWindowsOnly = session.config.shareToWindowsOnly
        let initialForwards = HvfPortForwards.text(session.config.portForwards)
        forwards = initialForwards
        savedForwards = initialForwards
        savedShare = Self.sharedFolder(in: session.config)
    }

    var currentShare: HvfSharedFolderSelection? { Self.sharedFolder(in: session.config) }

    private static func sharedFolder(in config: HvfEngineConfig) -> HvfSharedFolderSelection? {
        config.shareHostDir.map { HvfSharedFolderSelection(hostPath: $0, guestPath: config.shareGuestDir ?? "",
                                                           toWindowsOnly: config.shareToWindowsOnly) }
    }

    private var shareSelection: HvfSharedFolderSelection? {
        shareEnabled ? HvfSharedFolderSelection(hostPath: host, guestPath: guest, toWindowsOnly: toWindowsOnly) : nil
    }

    func refreshShare() {
        guard shareSelection == savedShare, currentShare != savedShare else { return }
        showShare(currentShare)
        shareMessage = nil
    }

    private func showShare(_ selection: HvfSharedFolderSelection?) {
        savedShare = selection
        shareEnabled = selection != nil
        host = selection?.hostPath ?? ""
        guest = selection?.guestPath ?? session.defaultShareGuestDir
        toWindowsOnly = selection?.toWindowsOnly == true
    }

    // Swift String equality treats composed and decomposed spellings as the same edit.
    private func matchesSavedName(_ value: String) -> Bool { value.utf8.elementsEqual(savedName.utf8) }

    func refreshName() {
        guard let current = session.config.libraryContext?.config.name,
              !matchesSavedName(current), matchesSavedName(name) else { return }
        name = current
        savedName = current
        renameNeedsConfirmation = false
        nameMessage = nil
    }

    @discardableResult func commitName(confirmConflict: Bool = true) -> Bool {
        refreshName()
        guard !matchesSavedName(name) else { renameNeedsConfirmation = false; nameMessage = nil; return true }
        guard let trimmed = VMLibrary.normalizedDisplayName(name) else {
            nameMessage = HvfEngineSession.invalidVMName
            return false
        }
        if let current = session.config.libraryContext?.config.name, !current.utf8.elementsEqual(trimmed.utf8),
           !matchesSavedName(current) || (renameNeedsConfirmation && !confirmConflict) {
            // A second Done can confirm this choice. Quit or a disappearing sheet cannot.
            savedName = current
            renameNeedsConfirmation = true
            nameMessage = "Another window saved the name “\(current)”. Click Done again to use your edit."
            return false
        }
        nameMessage = session.saveVMName(trimmed, publish: { VMRegistrationWriter.commit($0, to: $1) })
        if session.config.libraryContext?.config.name.utf8.elementsEqual(trimmed.utf8) == true {
            name = trimmed
            savedName = trimmed
            renameNeedsConfirmation = false
        }
        return nameMessage == nil
    }

    @discardableResult func commitShare() -> Bool {
        refreshShare()
        let selection = shareSelection
        guard selection != savedShare else { shareMessage = nil; return true }
        let current = currentShare
        if current != savedShare {
            // A focus change or dismissal can submit the pair. Never save a draft based on a stale pair.
            showShare(current)
            guard current != selection else { shareMessage = nil; return true }
            shareMessage = "Another window changed the shared folder. Check the current settings, then make your edit again."
            return false
        }
        let result = session.applySharedFolderSelection(selection)
        shareMessage = result.message
        // A write can land even if its durability could not be confirmed. Keep the warning, but do
        // not mistake our own published selection for a change from another window on the next edit.
        if result.selection == selection { savedShare = selection }
        return result.message == nil
    }

    // The running session can already be using rules that won't reach vm.json until it stops.
    var currentForwards: String { HvfPortForwards.text(session.config.portForwards) }

    func refreshForwards() {
        let current = currentForwards
        guard forwards == savedForwards, current != savedForwards else { return }
        showForwards(current)
        forwardsMessage = nil
    }

    private func showForwards(_ text: String) {
        savedForwards = text
        forwards = text
    }

    @discardableResult func commitForwards() -> Bool {
        refreshForwards()
        guard forwards != savedForwards else { forwardsMessage = nil; return true }
        let current = currentForwards
        if current != savedForwards {
            // A focus change or dismissal can submit the whole list, including rules the user didn't edit.
            let alreadySaved = HvfPortForwards.parse(forwards).map(HvfPortForwards.text) == current
            showForwards(current)
            forwardsMessage = alreadySaved ? nil : "Another window changed the port forwards. Check the current rules, then make your edit again."
            return alreadySaved
        }
        let result = session.applyPortForwards(forwards)
        forwardsMessage = result.message
        // A write can land even when its durability could not be confirmed. Keep its warning.
        if result.message == nil || currentForwards != current { showForwards(result.text) }
        return result.message == nil
    }

    func finish(confirmRename: Bool = true) -> Bool {
        let nameOK = commitName(confirmConflict: confirmRename)
        let shareOK = commitShare()
        let forwardsOK = !session.config.virtioNet || commitForwards()
        return nameOK && shareOK && forwardsOK
    }

    /// Brings this draft's Settings window forward at the field that could not be saved.
    var revealProblem: (() -> Void)?

    /// The Settings sheets open now, in any window.
    private static let open = NSHashTable<HvfVMSettingsDraft>.weakObjects()

    func didAppear() {
        session.openSettingsSheets.insert(ObjectIdentifier(self))
        Self.open.add(self)
    }

    /// At Quit: the edits typed in open sheets are saved as Done would save them. A field saved only on
    /// Return or when it lost focus (the name, a folder, the port forwards) was dropped, and the sheet's
    /// onDisappear does not run when the app quits. With `revealingProblem`, one sheet that could not be
    /// saved comes forward; the next Quit shows another.
    @discardableResult static func saveOpenSheets(revealingProblem: Bool = false) -> Bool {
        let unsaved = open.allObjects.filter { !$0.finish(confirmRename: false) }
        if revealingProblem { unsaved.first?.revealProblem?() }
        return unsaved.isEmpty
    }

    /// The sheet can also close without Done (another VM gets selected, say). Its edits are still
    /// saved, and what could not be saved is shown in the library window.
    func didDisappear() {
        if !finish(confirmRename: false), let library = session.library {
            let rename = renameNeedsConfirmation
                ? "Another window saved the name “\(savedName)”, so your rename wasn’t saved."
                : nameMessage
            let messages = [rename, shareMessage, session.config.virtioNet ? forwardsMessage : nil]
            library.operationError = messages.compactMap { $0 }.joined(separator: "\n")
        }
        session.openSettingsSheets.remove(ObjectIdentifier(self))
        Self.open.remove(self)
    }
}
