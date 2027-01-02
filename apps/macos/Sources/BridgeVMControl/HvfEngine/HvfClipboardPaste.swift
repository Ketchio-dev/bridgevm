import Foundation

/// Correlates one clipboard write across log chunks before permitting HID paste.
struct HvfClipboardPaste {
    enum Transport { case shell, relayForLongText, relay }

    // The RUN wrapper quotes its command on a cmd.exe line that holds 8,191 characters.
    static let maximumCommandCharacters = 8_191 - #""C:\Windows\system32\cmd.exe" /c """#.count

    /// The shell envelope (including its UUID) has a fixed length. Every four
    /// Base64 characters carry three bytes. If CRLF expansion wouldn't fit,
    /// the shell path below keeps the original bytes.
    static let maximumShellBytes = (maximumCommandCharacters - HvfClipboardPaste(base64: "", now: .distantPast).command.utf8.count) / 4 * 3

    /// CLIPPASTE sends up to 64 KiB of UTF-8 before base64 encoding.
    static let maximumRelayBytes = 65_536

    let command: String
    let marker: String
    var onPasteSent: (@MainActor () -> Void)?
    private let deadline: Date
    private var envelope: HvfInputReceiptEnvelope
    private var began = false
    private var acknowledged = false
    private var finished = false
    /// The guest has confirmed the write; only pause or a foreground check still holds Ctrl+V.
    private(set) var receiptHeld = false

    init(base64: String, now: Date, id: UUID = UUID(), transport: Transport = .shell) {
        marker = "BVPASTE_READY \(id.uuidString)" // relay agent_console/clip_paste.rs keys clipboard sync on it
        let prefix = "powershell -NoProfile -STA -Command \"$ErrorActionPreference='Stop';"
            + "Set-Clipboard -Value ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('"
        let suffix = "'))) -ErrorAction Stop;Write-Output '\(marker)'\""
        let payload = Self.windowsPayload(base64)
        let fitsShell = prefix.utf8.count + payload.utf8.count + suffix.utf8.count <= Self.maximumCommandCharacters
        if transport == .relay || (transport == .relayForLongText && !fitsShell) {
            command = "CLIPPASTE \(id.uuidString) \(payload)"
        } else {
            // An older helper only has cmd.exe. Keep the original line endings rather than refuse a paste.
            command = prefix + (fitsShell ? payload : base64) + suffix
        }
        envelope = HvfInputReceiptEnvelope(command: command, redactedLabel: marker)
        deadline = now.addingTimeInterval(30)
    }

    private static func windowsPayload(_ base64: String) -> String {
        guard let data = Data(base64Encoded: base64), data.contains(10) else { return base64 }
        // Swift matches whole Characters, so an existing CRLF is not a bare LF.
        let text = String(decoding: data, as: UTF8.self).replacing("\n", with: "\r\n")
        guard text.utf8.count <= maximumRelayBytes else { return base64 }
        return Data(text.utf8).base64EncodedString()
    }

    /// nil: still waiting; true: exact successful frame; false: canceled/failed.
    mutating func consume(lines: [String], now: Date, paused: Bool = false) -> Bool? {
        guard !finished else { return nil }
        guard now < deadline else { return finish(false) }
        if lines.contains(where: { $0.hasPrefix("BVAGENT re-READY ") || $0.hasPrefix("BVAGENT READY ")
            || HvfGuestResetRecord.matches($0) || $0.hasPrefix("BVAGENT SERVICE start") }) {
            return finish(false)
        }
        if receiptHeld { return paused ? nil : finish(true) }
        for raw in lines {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if let success = envelope.header(line) {
                guard !began, success else { return finish(false) }
                began = true
            } else if began && HvfGuestLine.text(line) == marker {
                acknowledged = true
            } else if envelope.isEnd(line) {
                guard acknowledged && envelope.matchesEnd(line) else { return finish(false) }
                if paused { receiptHeld = true; return nil }
                return finish(true)
            }
        }
        return nil
    }

    private mutating func finish(_ value: Bool) -> Bool {
        finished = true
        return value
    }
}
