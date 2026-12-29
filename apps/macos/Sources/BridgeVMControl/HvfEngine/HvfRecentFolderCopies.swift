import SwiftUI

/// Only completed transfers still in the session's event feed. Never open a
/// path from a guest report or treat it as proof the file is still there.
struct HvfRecentFolderCopies: View {
    @ObservedObject var session: HvfEngineSession
    @State private var expanded = false

    struct Copy: Equatable {
        let name: String
        let toWindows: Bool
        let bytes: Int
    }

    static func recent(in events: [BvAgentEvent]) -> [Copy] {
        var copies = [Copy]()
        for event in events.reversed() {
            if case let .unknown(line) = event, HvfGuestResetRecord.matches(line) { break }
            guard case let .shareEvent(kind, name, bytes?, _) = event, kind != .delete,
                  !name.isEmpty, hvfShareShowable(name[...]) else { continue }
            copies.append(Copy(name: name, toWindows: kind == .hostToGuest, bytes: bytes))
            if copies.count == 5 { break }
        }
        return copies
    }

    var body: some View {
        DisclosureGroup("Recent folder copies", isExpanded: $expanded) {
            if expanded {
                let copies = Self.recent(in: session.events)
                if copies.isEmpty {
                    Text("No completed copies in recent activity.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(copies.indices, id: \.self) { index in
                    let copy = copies[index]
                    HStack {
                        Text(verbatim: copy.name).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled).help(copy.name)
                        Spacer()
                        Text(copy.toWindows ? "To Windows" : "To Mac")
                        Text(ByteCountFormatter.string(fromByteCount: Int64(copy.bytes), countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .accessibilityIdentifier("bridgevm.runtime.share.recent")
    }
}
