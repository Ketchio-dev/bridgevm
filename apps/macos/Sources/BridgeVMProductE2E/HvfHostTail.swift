import Foundation

/// The host records that may follow the final report's footer: audio and display counters, and for
/// HvfTerminalReport the render server's line. Bounded, so a guest cannot extend a forged footer.
enum HvfHostTail {
    static let maxBytes = 4 * 1024
    static let maxLines = 16
    private static let records = [
        #"^hda CoreAudio callback enqueue: state=stopping reason=[a-z-]+ osstatus=-?[0-9]+ expected=(true|false)$"#,
        #"^hda CoreAudio lifecycle: operation=(stop|dispose) osstatus=-?[0-9]+ success=(true|false)$"#,
        #"^(hda (poll|stream|repeat|CoreAudio (stats|continuity|timing))|ramfb display timing):( [a-z][a-z0-9_]*=[0-9.]+)+$"#,
    ]
    private static let renderServer =
        #"^[A-Z][a-z]{2} [ 0-9][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2}  virgl_render_server\[[0-9]+\] <Debug>: socket disconnected$"#

    static func isRecord(_ line: String, afterRenderer: Bool = false) -> Bool {
        (afterRenderer ? records + [renderServer] : records).contains { line.range(of: $0, options: .regularExpression) != nil }
    }

    /// A T17 terminal report's post-footer text: empty, or bounded host records.
    static func isBoundedShutdownTail(_ tail: String) -> Bool {
        if tail.isEmpty { return true }
        guard tail.utf8.count <= maxBytes, tail.hasSuffix("\n") else { return false }
        let lines = tail.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        return lines.count <= maxLines && lines.allSatisfy { isRecord(String($0)) }
    }
}
