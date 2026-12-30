import Foundation

/// Confirms guest input-stream insertion, not application text consumption.
struct HvfUnicodeInputRequest {
    /// `notInserted`: the agent's SendInput inserted none of the request's events, as on a Windows secure
    /// desktop (lock or sign-in screen, UAC prompt); unlike any other failure nothing of it reached Windows.
    enum Failure: Equatable { case expired, guestRejected, invalidReceipt, notInserted }
    enum Outcome: Equatable { case inserted, unsupported, failed(Failure) }
    private enum Phase { case header, marker, end, unsupported, rejected, finished }

    /// A allows Guest Tools to try SendInput only after a positive no-dispatch result.
    enum TextMode: String { case plain = "", queued = " S", automatic = " A" }
    private let mode: TextMode
    let command: String
    let insertedEventCount: Int
    private let dispatchPrefix: String?
    private let dispatchMarker: String?
    private let unsupportedMarker: String?
    private let deadline: Date
    private let marker: String
    private let markerPrefix: String
    private let failurePrefix: String
    private var phase = Phase.header
    private var envelope: HvfInputReceiptEnvelope

    init?(event: HvfOrderedInputQueue.Event, now: Date, id: UUID = UUID(), textMode: TextMode = .plain) {
        guard let encoding = HvfGuestInputEncoding(event) else { return nil }
        if case .text = event { mode = textMode } else { mode = .plain }
        command = "\(encoding.verb) \(id.uuidString) \(encoding.base64)" + mode.rawValue
        let prefix = mode == .plain ? nil : "BVTEXT_DISPATCHED \(id.uuidString) "
        dispatchPrefix = prefix
        dispatchMarker = prefix.map { $0 + String(encoding.insertedEventCount / 2) }
        unsupportedMarker = mode == .queued ? "BVTEXT_UNSUPPORTED \(id.uuidString)" : nil
        envelope = HvfInputReceiptEnvelope(command: command)
        insertedEventCount = encoding.insertedEventCount
        markerPrefix = "BVINPUT_INSERTED \(id.uuidString) "
        marker = markerPrefix + String(insertedEventCount)
        failurePrefix = "BVINPUT_FAILED \(id.uuidString) "
        deadline = now.addingTimeInterval(30)
    }

    mutating func consume(lines: [String], now: Date) -> Outcome? {
        guard phase != .finished else { return nil }
        guard now < deadline else { return finish(.failed(.expired)) }
        let lines = lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        for line in lines {
            let body = HvfGuestLine.text(line) // the receipts; the envelope's lines are host records
            if let accepted = envelope.header(line) {
                guard phase == .header else { return finish(.failed(.invalidReceipt)) }
                phase = accepted ? .marker : .rejected
            } else if phase == .rejected {
                // bvagent-input.ps1: `BVINPUT_FAILED <id> <exception message>`, then END; SendInput's shortfall
                // reads `... unicode-input-incomplete inserted=<n> requested=<m>` (bvagent-unicode-input.cs).
                if body.hasPrefix(failurePrefix) {
                    return finish(.failed(Self.insertedNothing(body) ? .notInserted : .guestRejected))
                }
                if envelope.isEnd(line) { return finish(.failed(.guestRejected)) }
            } else if phase != .header, body.hasPrefix(failurePrefix) {
                return finish(.failed(.invalidReceipt))
            } else if body == unsupportedMarker {
                guard phase == .marker else { return finish(.failed(.invalidReceipt)) }
                phase = .unsupported
            } else if let dispatchPrefix, body.hasPrefix(dispatchPrefix) {
                guard phase == .marker, body == dispatchMarker else { return finish(.failed(.invalidReceipt)) }
                phase = .end
            } else if body.hasPrefix(markerPrefix) {
                guard mode != .queued, phase == .marker, body == marker else { return finish(.failed(.invalidReceipt)) }
                phase = .end
            } else if envelope.isEnd(line) {
                if phase == .unsupported, envelope.matchesEnd(line) { return finish(.unsupported) }
                guard phase == .end, envelope.matchesEnd(line) else { return finish(.failed(.invalidReceipt)) }
                return finish(.inserted)
            }
        }
        return nil
    }

    private static func insertedNothing(_ line: String) -> Bool {
        guard let range = line.range(of: "unicode-input-incomplete inserted=0 requested=") else { return false }
        let requested = line[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
        return Int(requested).map { $0 > 0 } ?? false
    }

    private mutating func finish(_ result: Outcome) -> Outcome {
        phase = .finished
        return result
    }
}
