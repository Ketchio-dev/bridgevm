import Foundation

/// Oversized logical lines are discarded whole, so their suffix cannot become
/// an independent protocol record. Ordinary incomplete UTF-8 stays as bytes.
struct HvfTailLineAccumulator {
    enum Source { case runLog, installerPipe }
    static let maximumLineBytes = 2 * 1_048_576
    private(set) var pending = Data()
    private var discarding = false

    mutating func reset() {
        pending = Data()
        discarding = false
    }

    mutating func consume(_ data: Data, from source: Source = .runLog) -> [String] {
        var lines: [String] = []
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex { $0 == 10 || $0 == 13 && source == .installerPipe }
            let end = newline ?? data.endIndex
            let fragment = data[start..<end]
            if !discarding {
                if fragment.count > Self.maximumLineBytes - pending.count {
                    pending = Data()
                    discarding = true
                } else {
                    pending.append(fragment)
                }
            }
            guard let newline else { break }
            if !discarding {
                switch source {
                case .runLog:
                    // Keep empty lines in command output; normalize CRLF and repair malformed UTF-8.
                    let line = pending.last == 13 ? pending.dropLast() : pending[...]
                    lines.append(String(decoding: line, as: UTF8.self))
                case .installerPipe:
                    // A progress line ends in CR. Empty records and invalid UTF-8 are ignored.
                    if let line = String(data: pending, encoding: .utf8), !line.isEmpty { lines.append(line) }
                }
            }
            pending = Data()
            discarding = false
            start = data.index(after: newline)
        }
        return lines
    }
}
