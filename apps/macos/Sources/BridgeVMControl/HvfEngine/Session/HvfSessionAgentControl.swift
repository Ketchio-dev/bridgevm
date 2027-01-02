import Foundation
import BridgeVMRuntimeIO

/// Agent commands use the service gate at write time, even when an earlier input delayed them.
extension HvfEngineSession {
    /// Sends a setting's control line now, or at the service start when the agent hasn't started yet, and
    /// again after each Windows restart (liveControlLines).
    func sendLiveControl(_ line: String, verb: String) -> Bool {
        if isLinuxGuest {
            guard (try? HvfControlFileAppend.appendLine(line, to: config.ctlFilePath)) != nil else { return false }
        } else if serviceStarted { guard sendCtl(line) else { return false } }
        liveControlLines[verb] = line
        return true
    }

    private func normalizedCommand(_ line: String) -> String? {
        switch HvfGuestCommand.normalize(line) {
        case let .success(command): return command
        case let .failure(error):
            append(.unknown("control command rejected: \(error.message)"))
            return nil
        }
    }

    @discardableResult
    func sendCtl(_ line: String) -> Bool {
        guard let cleaned = normalizedCommand(line) else { return false }
        return appendControlCommand(cleaned)
    }

    /// `sendCtl` for a line that must not overtake ordered input routed before it: it waits until that input has gone
    /// in (HvfSessionInputDriver.sendAfterInput). True when sent or held.
    @discardableResult
    func sendCtlAfterInput(_ line: String, replaces: (String) -> Bool = { _ in false }) -> Bool {
        guard let cleaned = normalizedCommand(line) else { return false }
        return inputDriver.sendAfterInput(cleaned, replaces: replaces) { appendControlCommand($0) }
    }

    private func appendControlCommand(_ cleaned: String) -> Bool {
        guard !guiStartCleanupOnly else { return false }
        guard serviceStarted else {
            append(.unknown("control command refused: guest service has not started"))
            return false
        }
        do {
            try HvfControlFileAppend.appendLine(cleaned, to: config.ctlFilePath)
        } catch {
            append(.unknown("control command write failed: \(error.localizedDescription)"))
            return false
        }
        if cleaned.hasPrefix("WINFOCUS ") || cleaned.hasPrefix("WINRESTORE ") { appWindows?.outdatePendingList() }
        // Held commands can become due just as earlier text falls back to a paste.
        // Don't send its delayed Ctrl+V or held keys to a different foreground window.
        if legacyPaste.pending != nil {
            switch cleaned.prefix(while: { !$0.isWhitespace }) {
            case "WINFOCUS", "WINRESTORE", "WINMIN", "WINCLOSE", "STARTAPP", "OPENSHARE":
                cancelPendingPaste("window focus changed")
            default: break
            }
        }
        return true
    }

    /// Generated input and clipboard pastes share the relay's encoded limit. User commands use sendCtl.
    func sendInputLine(_ command: String) -> Bool {
        guard command.utf8.count <= 87_434,
              !command.utf8.contains(where: { $0 == 10 || $0 == 13 || $0 == 0 }) else { return false }
        return appendControlCommand(command)
    }

    func pollOrderedInput(lines: [String]) {
        inputDriver.poll(binding: inputBinding, serviceReady: serviceStarted && guestTakesInput,
                         legacyPending: legacyPaste.pending != nil, lines: lines) { [self] in sendInputLine($0) }
    }
}
