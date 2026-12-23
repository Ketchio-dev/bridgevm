import SwiftUI

/// A library VM's newest screen (HvfScreenPreviews), or its emblem until there is one.
struct LibraryVMScreen: View {
    let config: VMConfig
    @ObservedObject private var previews = HvfScreenPreviews.shared

    var body: some View {
        Group {
            if let image = previews.images[config.bundlePath] {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).scaledToFill()
                    .frame(width: LibraryVMEmblem.size.width, height: LibraryVMEmblem.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.12)) }
                    .accessibilityHidden(true)
            } else {
                LibraryVMEmblem(engine: config.engineKind)
            }
        }
        .onAppear { previews.load(bundlePath: config.bundlePath) }
        .onChange(of: config.bundlePath) { _, path in previews.load(bundlePath: path) }
    }
}

// An abstract engine emblem, never a runtime indicator.
struct LibraryVMEmblem: View {
    let engine: BackendKind
    var compact = false
    /// The shape of a 16:10 screen.
    static let size = CGSize(width: 112, height: 70)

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
