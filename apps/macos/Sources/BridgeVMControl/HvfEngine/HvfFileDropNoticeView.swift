import SwiftUI

/// The Finder-drop notice over the display: progress, then done or why it failed.
struct HvfFileDropNoticeView: View {
    @ObservedObject var drops: HvfFileDropQueue
    /// Around the capsule; an app window (App Windows) keeps its gap itself.
    var margin: CGFloat = 12
    var writePath: (String) -> Void = { path in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
    }

    var body: some View {
        if let notice = drops.notice {
            HStack(spacing: 8) {
                Label {
                    Text(notice.text)
                } icon: {
                    Image(systemName: notice.failed ? "exclamationmark.triangle" : "doc.on.doc")
                        .foregroundStyle(notice.failed ? Color.orange : Color.primary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("bridgevm.runtime.filedrop.notice")
                if let path = notice.linuxPaths.first {
                    Group {
                        if notice.linuxPaths.count == 1 {
                            Button("Copy Path") { copyLinuxPath(path, from: notice) }
                                .accessibilityValue(path)
                        } else {
                            Menu("Copy Path") {
                                ForEach(notice.linuxPaths, id: \.self) { folder in
                                    Button(folder) { copyLinuxPath(folder, from: notice) }
                                }
                            }
                        }
                    }
                    .fixedSize()
                    .help("Copy the Linux folder path to the Mac clipboard")
                    .accessibilityIdentifier("bridgevm.runtime.filedrop.copyPath")
                }
                // A failed notice stays until it is closed or the next drop replaces it.
                if notice.failed {
                    Button { drops.dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Close")
                        .accessibilityLabel("Dismiss the file copy notice")
                        .accessibilityIdentifier("bridgevm.runtime.filedrop.close")
                }
            }
            .font(.callout)
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .padding(margin)
            // It sits over the Windows taskbar: clicks on a progress notice go to Windows.
            .allowsHitTesting(notice.failed)
        }
    }

    func copyLinuxPath(_ path: String, from notice: HvfFileDropQueue.Notice) {
        // The menu can still be open after another drop replaces the notice.
        guard drops.notice == notice, notice.linuxPaths.contains(path) else { return }
        writePath(path)
    }
}
