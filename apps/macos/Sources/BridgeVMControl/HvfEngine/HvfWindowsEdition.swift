import CryptoKit
import Foundation

/// One Windows edition in an ISO's install image, named as Microsoft names it.
struct HvfWindowsEdition: Equatable, Hashable, Sendable, Encodable {
    /// The number `dism /apply-image /index` takes.
    let index: Int
    let name: String

    /// Keep the image number in the picker only; the saved name still matches the mounted image.
    func pickerLabel(in editions: [Self]) -> String {
        let duplicate = editions.contains { $0.index != index && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return duplicate ? "Image \(index): \(name)" : name
    }

    /// Only a fixed-size comparison value crosses the builder environment, never ISO-supplied text.
    static func nameToken(_ name: String) -> String {
        Data(SHA256.hash(data: Data(name.precomposedStringWithCanonicalMapping.utf8))).base64EncodedString()
    }

    /// The builder has already mounted the ISO. Check the exact image and index it will give DISM.
    static func matches(_ arguments: [String]) -> Bool {
        guard arguments.count == 4, let index = Int(arguments[2]), index > 0,
              VMLibrary.isReadableRegularFile(arguments[1]),
              let edition = read(URL(fileURLWithPath: arguments[1])).first(where: { $0.index == index }) else { return false }
        return nameToken(edition.name) == arguments[3]
    }

    /// The editions in an install.wim or install.esd, from its XML block. The header has the block's size
    /// in 7 bytes at 72 and its offset in 8 bytes at 80 (Microsoft's "Windows Imaging File Format" document).
    /// Empty when the file can't be read; the installation then uses the first image.
    static func read(_ image: URL) -> [HvfWindowsEdition] {
        guard let file = try? FileHandle(forReadingFrom: image) else { return [] }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 96), header.count == 96, header.starts(with: Data("MSWIM\0\0\0".utf8)) else { return [] }
        func number(_ range: Range<Int>) -> UInt64 { header[range].reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        let size = number(72..<79), offset = number(80..<88)
        guard (1...4_194_304).contains(size), (try? file.seek(toOffset: offset)) != nil,
              let xml = try? file.read(upToCount: Int(size)), xml.count == Int(size),
              let text = String(data: xml, encoding: .utf16),
              let images = try? XMLDocument(xmlString: text, options: .nodeLoadExternalEntitiesNever).nodes(forXPath: "/WIM/IMAGE") else { return [] }
        return images.compactMap { node in
            guard let image = node as? XMLElement, let index = image.attribute(forName: "INDEX")?.stringValue.flatMap({ Int($0) }),
                  let name = ["DISPLAYNAME", "NAME"].compactMap({ image.elements(forName: $0).first?.stringValue })
                    .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
            return .init(index: index, name: name)
        }
    }
}
