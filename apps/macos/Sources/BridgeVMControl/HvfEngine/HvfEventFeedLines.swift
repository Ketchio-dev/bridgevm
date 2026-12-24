import Foundation

/// Collect only the displayed suffix; a command can contain far more lines than the UI draws.
enum HvfEventFeedLines {
    static func render<Texts: Sequence>(_ newestFirst: Texts, count: Int, length: Int) -> String where Texts.Element == String {
        guard count > 0, length > 0 else { return "" }
        var lines: [String] = []
        for text in newestFirst {
            let scalars = text.unicodeScalars
            var end = scalars.endIndex
            while lines.count < count {
                let rest = scalars[..<end]
                guard let separator = rest.lastIndex(where: HvfEventFeedLineBreak.matches) else {
                    lines.append(HvfEventFeedLinePrefix.render(rest, length: length))
                    break
                }
                lines.append(HvfEventFeedLinePrefix.render(scalars[scalars.index(after: separator)..<end], length: length))
                end = HvfEventFeedLineBreak.start(of: separator, in: scalars)
            }
            if lines.count == count { break }
        }
        return lines.reversed().joined(separator: "\n")
    }

}

/// Normalize Unicode hard line breaks for display; a CRLF pair is one boundary.
enum HvfEventFeedLineBreak {
    static func matches(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0xA...0xD, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    static func start(of index: String.UnicodeScalarView.Index, in scalars: String.UnicodeScalarView) -> String.UnicodeScalarView.Index {
        guard scalars[index] == "\n", index > scalars.startIndex else { return index }
        let previous = scalars.index(before: index)
        return scalars[previous] == "\r" ? previous : index
    }
}

/// Bound scalar work before grapheme segmentation: one Character can contain millions of scalars.
enum HvfEventFeedLinePrefix {
    static let scalarLimit = 1_920

    static func render<Scalars: Collection>(_ line: Scalars, length: Int) -> String where Scalars.Element == UnicodeScalar {
        guard length > 0 else { return "" }
        var scalars = String.UnicodeScalarView()
        var scalarCount = 0
        var clipped = false
        for scalar in line.prefix(scalarLimit + 1) {
            if scalarCount == scalarLimit {
                clipped = true
                break
            }
            scalars.append(scalar)
            scalarCount += 1
        }
        let bounded = String(scalars)
        let prefix = bounded.prefix(length + 1)
        if prefix.count > length { return String(prefix.prefix(length)) + "…" }
        return String(prefix) + (clipped ? "…" : "")
    }
}
