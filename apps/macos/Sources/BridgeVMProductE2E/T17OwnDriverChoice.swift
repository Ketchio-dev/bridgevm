import Foundation

/// The driver folder and manifest choosers live in the create sheet's collapsed
/// "Use drivers you already have" group, which SwiftUI omits from the
/// accessibility tree until it is opened.
enum T17OwnDriverChoice {
    static let folder = "bridgevm.create.windows.guest-payload.choose"
    static let manifest = "bridgevm.create.windows.guest-manifest.choose"
    static let opener = "bridgevm.create.windows.own-drivers"

    static func choose(folder folderPath: String, manifest manifestPath: String, ui: T17UIControlling) throws {
        // The opener toggles, so expand only when the folder chooser is not already present.
        if (try? ui.waitFor(folder, timeout: 1)) == nil {
            try ui.expand(opener, timeout: 10)
        }
        try ui.choose(path: folderPath, from: folder, timeout: 15)
        try ui.choose(path: manifestPath, from: manifest, timeout: 15)
    }
}
