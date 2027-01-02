import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Files dragged out of Windows. When a drag leaves the display, the session asks the runtime for it
/// (`BVDRAGOUT`, agent_console/file_out.rs); Windows' drag ends there and its files start coming to
/// `metadata/drag-out/<id>`. The Mac drag that takes over promises them, and Finder, or the app they are dropped
/// on, gets each item once all have come. The originals stay in Windows.
enum HvfDragOut {
    static let readyMarker = "dragout"

    static func advertised(_ ready: String) -> Bool { ready.split(separator: " ").contains { $0 == readyMarker } }

    static func root(ctlFilePath: String) -> URL {
        URL(fileURLWithPath: ctlFilePath).deletingLastPathComponent().appendingPathComponent("drag-out", isDirectory: true)
    }

    static func failedText(_ reason: String) -> String {
        if reason.hasPrefix("agent-restarted") { return "Guest Tools restarted before the files reached your Mac. Try copying them again." }
        if reason.hasPrefix("too-large") { return "Those files are too large to drag to the Mac together. Drag fewer files, or put them in the shared folder." }
        if reason.hasPrefix("low-space") { return "The files couldn’t be copied from Windows because the drive that holds this VM is full." }
        if reason.hasPrefix("changed") { return "A file changed in Windows while it was being copied. Drag it again." }
        return "The files couldn’t be copied from Windows. Drag them again, or put them in the shared folder."
    }

    struct Failed: LocalizedError {
        let errorDescription: String?
    }
}

/// One drag's items, promised to the Mac while their bytes are still coming.
@MainActor
final class HvfDragOutOffer {
    struct Item: Equatable {
        let isFolder: Bool
        let staged: URL
        /// Its name on the Mac: two dragged files can share one in Windows (a search result), the second is "a 2.txt".
        let name: String
        var type: UTType { isFolder ? .folder : UTType(filenameExtension: staged.pathExtension) ?? .data }
    }

    let id: String
    let folder: URL
    let items: [Item]
    private var result: Result<Void, HvfDragOut.Failed>?
    private var waiting: [(Result<Void, HvfDragOut.Failed>) -> Void] = []
    private var undelivered: Set<String>
    // AppKit may hold a promise across a session restart, even before requesting its first file.
    // The promise and any moves keep the offer alive; bookkeeping must not prolong it.
    private static let live = NSHashTable<HvfDragOutOffer>.weakObjects()
    private static var saving = 0
    /// An item is on its way to the place its drop chose: Quit waits for it.
    static var savingFiles: Bool { saving > 0 }
    var place: @Sendable (URL, URL) throws -> Void = { try HvfDragOutOffer.place($0, at: $1) } // tests hold it

    static func cleanUp(in root: URL) {
        let active = Set(live.allObjects.map(\.id))
        for left in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where !active.contains(left.lastPathComponent) { try? FileManager.default.removeItem(at: left) }
    }

    /// Reads `<folder>/items`, one `d <path>` or `f <path>` a line; nil without any.
    init?(id: String, folder: URL) {
        guard let list = try? String(contentsOf: folder.appendingPathComponent("items"), encoding: .utf8) else { return nil }
        var names: Set<String> = []
        items = list.split(separator: "\n").map {
            let isFolder = $0.hasPrefix("d "), staged = folder.appendingPathComponent(String($0.dropFirst(2)))
            let ending = isFolder || staged.pathExtension.isEmpty ? "" : "." + staged.pathExtension
            var name = staged.lastPathComponent, copy = 2
            // Case-insensitive APFS treats e.g. Greek ς and σ as the same, unlike lowercased().
            while !names.insert(name.folding(options: .caseInsensitive, locale: nil)).inserted {
                // APFS and NTFS allow 255 UTF-16 units. Make room for the number a whole character at a time.
                let number = " \(copy)", limit = 255 - number.utf16.count
                let ext = ending.utf16.count < limit ? ending : ""
                var stem = staged.lastPathComponent.dropLast(ext.count)
                while stem.utf16.count > limit - ext.utf16.count { stem.removeLast() }
                name = "\(stem)\(number)\(ext)"
                copy += 1
            }
            return Item(isFolder: isFolder, staged: staged, name: name)
        }
        guard !items.isEmpty else { return nil }
        self.id = id
        self.folder = folder
        undelivered = Set(items.map(\.staged.path))
        Self.live.add(self)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func finish(_ result: Result<Void, HvfDragOut.Failed>) {
        guard self.result == nil else { return }
        self.result = result
        let calls = waiting
        waiting = []
        calls.forEach { $0(result) }
    }

    /// Moves the item to the place its drop chose, once every file has come.
    func deliver(_ item: Item, to destination: URL, completion: @escaping (Error?) -> Void) {
        let move = { [self] (result: Result<Void, HvfDragOut.Failed>) in
            if case let .failure(error) = result { return completion(error) }
            Self.saving += 1
            Task { [place] in
                // Another volume means a copy, which can take a while.
                let failure = await Task.detached { () -> Error? in
                    do { try place(item.staged, destination); return nil } catch { return error }
                }.value
                undelivered.remove(item.staged.path)
                if undelivered.isEmpty { discard() }
                completion(failure)
                Self.saving -= 1
            }
        }
        if let result { move(result) } else { waiting.append(move) }
    }

    /// Publish a whole item by exclusive rename where supported. Else create a new copy, never replace.
    nonisolated static func place(_ staged: URL, at destination: URL,
                                  rename: (URL, URL) throws -> Void = HvfDragOutOffer.rename,
                                  copy: (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) throws {
        let files = FileManager.default
        let parent = destination.deletingLastPathComponent()
        // A check followed by plain rename can overwrite a competing save on exFAT. For a
        // directory keep the complete tree together: moveItem refuses occupied folders and
        // rename cannot replace a file or a nonempty directory with a directory.
        func publish(_ item: URL) throws {
            do { try rename(item, destination) }
            catch let error as POSIXError where error.code == .ENOTSUP {
                if NativeRuntimeFileIdentity(directoryAt: item.path) != nil {
                    try files.moveItem(at: item, to: destination)
                } else {
                    try copyToNewFile(item, destination)
                    try? files.removeItem(at: item)
                }
            }
        }
        do { try publish(staged) } catch let error as POSIXError where error.code == .EXDEV {
            // Don't stage a second full file on a drive where we can't rename it safely.
            let key = URLResourceKey.volumeSupportsExclusiveRenamingKey
            if NativeRuntimeFileIdentity(directoryAt: staged.path) == nil,
               (try? parent.resourceValues(forKeys: [key]).allValues[key] as? Bool) == false {
                try copyToNewFile(staged, destination)
            } else {
                let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                           appropriateFor: parent, create: true)
                defer { try? files.removeItem(at: folder) }
                let whole = folder.appendingPathComponent(destination.lastPathComponent)
                try copy(staged, whole)
                try publish(whole)
            }
            try? files.removeItem(at: staged)
        }
    }

    nonisolated static func rename(_ from: URL, _ to: URL) throws {
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return }
        throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }

    /// As in vmctl get-file: copy quarantine too, and check the open file again before reporting
    /// success or removing a partial copy. exFAT assigns the final inode only after a write.
    nonisolated private static func copyToNewFile(_ source: URL, _ destination: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try PrivateStateFileDescriptor.create(at: destination)
        defer { close(output) }
        let result = fcopyfile(input.fileDescriptor, output, nil, copyfile_flags_t(COPYFILE_ALL))
        let code = errno
        guard HvfFramebufferFileIdentity.length(output, matching: destination.path) != nil else { throw POSIXError(.EEXIST) }
        if result != 0 {
            unlink(destination.path)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
    }

    func discard() { try? FileManager.default.removeItem(at: folder) }
}

/// Answers for one promised item. AppKit asks on the queue it is given.
final class HvfDragOutPromise: NSObject, NSFilePromiseProviderDelegate {
    private let offer: HvfDragOutOffer
    private let item: HvfDragOutOffer.Item
    private static let queue = OperationQueue()

    init(offer: HvfDragOutOffer, item: HvfDragOutOffer.Item) {
        self.offer = offer
        self.item = item
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { item.name }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let (offer, item) = (offer, item)
        Task { @MainActor in offer.deliver(item, to: url, completion: completionHandler) }
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    /// The drag's items, their icons a little apart. The provider does not keep its delegate, so it holds it here too.
    @MainActor static func draggingItems(_ offer: HvfDragOutOffer, at point: CGPoint) -> [NSDraggingItem] {
        offer.items.enumerated().map { index, item in
            let promise = HvfDragOutPromise(offer: offer, item: item)
            let provider = NSFilePromiseProvider(fileType: item.type.identifier, delegate: promise)
            provider.userInfo = promise
            let dragged = NSDraggingItem(pasteboardWriter: provider)
            let shift = CGFloat(min(index, 4)) * 4
            dragged.setDraggingFrame(CGRect(x: point.x - 16 + shift, y: point.y - 16 + shift, width: 32, height: 32),
                                     contents: NSWorkspace.shared.icon(for: item.type))
            return dragged
        }
    }
}

extension HvfEngineSession {
    /// Asks Windows for the files of the drag under way there, or for the file at `path`; `answer` gets nil when
    /// there are none.
    func askDragOut(path: String? = nil, _ answer: @escaping (HvfDragOutOffer?) -> Void) {
        guard guestDragOut, serviceStarted, !pause.holdsInput, dragOutAsked == nil else { return answer(nil) }
        let root = HvfDragOut.root(ctlFilePath: config.ctlFilePath)
        HvfDragOutOffer.cleanUp(in: root)
        let id = UUID().uuidString, folder = root.appendingPathComponent(id, isDirectory: true)
        dragOutAsked = (id, folder, answer)
        let file = path.map { " " + Data($0.utf8).base64EncodedString() } ?? ""
        guard sendCtl("BVDRAGOUT \(id) \(Data(folder.path.utf8).base64EncodedString())" + file) else { return answerDragOut(nil) }
    }

    /// `failure`, the reason Windows gave, replaces the general sentence `answer` sets.
    private func answerDragOut(_ offer: HvfDragOutOffer?, failure: String? = nil) {
        let asked = dragOutAsked
        dragOutAsked = nil
        asked?.answer(offer)
        if let failure { dragOutNotice = failure }
        fetchNextGuestFile()
    }

    /// `BVAGENT DRAGOUT none|offered|done|failed <id> …`; a line of an earlier run matches no id.
    func dragOutReported(_ line: String) {
        let words = line.split(separator: " ", maxSplits: 4).map(String.init)
        guard words.count >= 4 else { return }
        let (what, id, rest) = (words[2], words[3], words.count > 4 ? words[4] : "")
        if let asked = dragOutAsked, asked.id == id {
            if what == "offered", let offer = HvfDragOutOffer(id: id, folder: asked.folder) {
                dragOuts[id] = offer
                answerDragOut(offer)
            } else {
                answerDragOut(nil, failure: what == "failed" ? HvfDragOut.failedText(rest) : nil)
            }
            return
        }
        guard what == "done" || what == "failed", let offer = dragOuts.removeValue(forKey: id) else { return }
        offer.finish(what == "done" ? .success(()) : .failure(.init(errorDescription: HvfDragOut.failedText(rest))))
        if what == "failed" { dragOutNotice = HvfDragOut.failedText(rest) } // over the general sentence finish() may set
    }

    /// The Mac drag ended without a drop, or never began.
    func cancelDragOut(_ offer: HvfDragOutOffer) {
        if dragOuts.removeValue(forKey: offer.id) != nil { _ = sendCtl("BVDRAGOUT cancel \(offer.id)") }
        offer.finish(.failure(.init(errorDescription: nil)))
        offer.discard()
    }

    /// Windows restarted or stopped: nothing more comes.
    func abandonDragOuts() {
        guestDragOut = false
        let dropped = guestFilesWaiting
        guestFilesWaiting = []
        answerDragOut(nil)
        let offers = dragOuts.values
        dragOuts = [:]
        for offer in offers {
            offer.finish(.failure(.init(errorDescription: HvfDragOut.failedText(""))))
            offer.discard()
        }
        // Keep the result of the active transfer and account for the files still queued behind it.
        if !dropped.isEmpty {
            dragOutNotice = [dragOutNotice, HvfGuestFiles.dropped(dropped)].compactMap { $0 }.joined(separator: "\n")
        }
    }
}

extension FBLayerView: NSDraggingSource {
    /// The pointer left the display with the left button held: a drag of Windows files goes on as a Mac drag. Over
    /// another window of BridgeVM (an app window beside this one) Windows keeps its drag.
    func dragOutIfOutside(_ event: NSEvent) {
        guard event.buttonNumber == 0, canDragOut else { return }
        dragOutEvent = event
        guard !dragOutTried, let session, session.guestDragOut,
              !bounds.insetBy(dx: -8, dy: -8).contains(convert(event.locationInWindow, from: nil)),
              NSApp.window(withWindowNumber: NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)) == nil
        else { return }
        dragOutTried = true
        let press = dragOutPress
        session.askDragOut { [weak self, weak session] offer in
            guard let offer else { return }
            guard let self, let session, self.session === session, self.window != nil, let event = self.dragOutEvent,
                  self.dragOutPress == press, self.canDragOut, self.mouseButtonHeld() else { session?.cancelDragOut(offer); return }
            // Windows already has its release (the agent ended its drag); the Mac drag gets this one's mouse-up.
            self.releaseForDragOut()
            self.draggedOut = offer
            let items = HvfDragOutPromise.draggingItems(offer, at: self.convert(event.locationInWindow, from: nil))
            self.beginMacDrag(items, event)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ dragging: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if let draggedOut, operation.isEmpty { session?.cancelDragOut(draggedOut) }
        draggedOut = nil
    }
}
