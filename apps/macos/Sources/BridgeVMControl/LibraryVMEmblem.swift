import SwiftUI

/// A library VM's newest screen (HvfScreenPreviews), or its emblem until there is one.
struct LibraryVMScreen: View {
    let config: VMConfig
    let root: URL
    @ObservedObject private var previews = HvfScreenPreviews.shared

    var body: some View {
        let file = HvfScreenPreviews.file(for: config, root: root)
        Group {
            if let file, let image = previews.images[file], config.rollbackEnabled != true || previews.isLive(file) {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)) }
                    .frame(width: LibraryVMEmblem.size.width, height: LibraryVMEmblem.size.height)
                    .accessibilityHidden(true)
            } else {
                LibraryVMEmblem(engine: config.engineKind)
            }
        }
        .onChange(of: file, initial: true) { _, file in
            if let file { previews.load(file) }
        }
    }
}

// An abstract engine emblem, never a runtime indicator.
struct LibraryVMEmblem: View {
    let engine: BackendKind
    var compact = false
    static let size = CGSize(width: 88, height: 76)

    private var color: Color { engine == .hvfEngine ? .blue : .gray }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 10 : 14)
                .fill(color.gradient.opacity(0.15))
            if engine == .hvfEngine {
                BridgeVMMark().foregroundStyle(color)
                    .frame(width: compact ? 27 : 48, height: compact ? 27 : 48)
            } else {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: compact ? 23 : 42, weight: .light))
                    .foregroundStyle(color)
            }
        }
        .frame(width: compact ? 46 : Self.size.width, height: compact ? 46 : Self.size.height)
        .accessibilityHidden(true)
    }
}
