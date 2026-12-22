import Foundation

enum FirstRunMediaChoice {
    case installer, disk

    @MainActor
    func droppedFile(_ urls: [URL]) -> URL? {
        guard let url = FileSelection.singleLocalURL(urls) else { return nil }
        if HvfParallelsDisk.isNamed(by: url.path) { return self == .disk ? url : nil }
        guard VMLibrary.isReadableRegularFile(url.path) else { return nil }
        // RAW disks need no filename extension; an installer image is known by its name or its ISO 9660 descriptor.
        let iso = url.pathExtension.lowercased() == "iso" || VMLibrary.isInstallerISO(url.path)
        let destination: Self = iso ? .installer : .disk
        return self == destination ? url : nil
    }

    var rejection: String {
        switch self {
        case .installer: return "Drop one Windows installer ISO here."
        case .disk: return "Drop one disk with Windows installed here. For an ISO, use Install Windows."
        }
    }
}
