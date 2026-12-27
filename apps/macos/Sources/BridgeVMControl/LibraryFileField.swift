import SwiftUI
import AppKit

struct LibraryFileField: View {
    let title: String; let detail: String; let accessibilityIdentifier: String
    @Binding var path: String
    var chooseDirectory = false
    /// A Parallels disk is a folder, dropped where other disks are files.
    var acceptsParallelsDisk = false
    var acceptsBackup = false
    /// The file kinds the chooser offers and a drop accepts; nil takes any file.
    var extensions: [String]?
    /// For a path whose change can clear other form fields, don't treat each keystroke as a file choice.
    var typing: Binding<String>?
    var finishTyping: (() -> Void)?
    @FocusState private var editing: Bool
    @State private var isDropTarget = false
    @State private var dropRejected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(title, systemImage: chooseDirectory ? "folder" : "doc")
                .font(.callout.weight(.semibold))
            HStack(spacing: 10) {
                TextField(chooseDirectory ? "Folder path" : "File path", text: typing ?? $path)
                    .focused($editing)
                    .onChange(of: editing) { _, focused in
                        if !focused { finishTyping?() }
                    }
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(title).accessibilityIdentifier("\(accessibilityIdentifier).path")
                    .help(path.isEmpty ? detail : path)
                Button(Self.chooseTitle(directory: chooseDirectory)) {
                    dropRejected = false
                    Self.choose(with: NSOpenPanel(), directory: chooseDirectory, backup: acceptsBackup, extensions: extensions, path: $path)
                }
                .fixedSize()
                // Starts with the visible title so Voice Control finds the button by what it shows.
                .accessibilityLabel(Self.chooseLabel(title, directory: chooseDirectory))
                .accessibilityIdentifier("\(accessibilityIdentifier).choose")
                .accessibilityHint(acceptsBackup ? "You can also drop a disk or a BridgeVM export folder here."
                    : chooseDirectory ? "You can also drop a folder here from Finder." : "You can also drop a file here from Finder.")
                .overlay {
                    if isDropTarget {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            if dropRejected {
                Label(rejection,
                      systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red)
            } else {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let accepted = Self.selectDrop(urls, directory: chooseDirectory, parallelsDisk: acceptsParallelsDisk, backup: acceptsBackup, extensions: extensions, path: $path)
            dropRejected = !accepted
            return accepted
        } isTargeted: { isDropTarget = $0 }
        .onChange(of: path) { _, _ in dropRejected = false }
    }

    private var rejection: String {
        if chooseDirectory { return "Drop one folder here from Finder." }
        if acceptsBackup { return "Drop one disk or a BridgeVM export folder containing disk.raw, vars.fd and manifest.json." }
        guard let kind = extensions?.first else { return "Drop one file here from Finder." }
        return "Drop one \(kind.uppercased()) file here from Finder."
    }

    static func chooseTitle(directory: Bool) -> String {
        directory ? "Choose or Drop Folder…" : "Choose or Drop File…"
    }

    /// The visible title without its ellipsis, then what the field is for.
    static func chooseLabel(_ title: String, directory: Bool) -> String {
        "\(chooseTitle(directory: directory).dropLast()): \(title)"
    }

    static func selectDrop(_ urls: [URL], directory: Bool, parallelsDisk: Bool = false, backup: Bool = false, extensions: [String]? = nil,
                           path: Binding<String>) -> Bool {
        guard let url = FileSelection.singleLocalURL(urls),
              extensions?.contains(url.pathExtension.lowercased()) != false else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue == directory || (parallelsDisk && HvfParallelsDisk.isNamed(by: url.path))
                || (backup && HvfBackupFolder(url.path) != nil) else { return false }
        path.wrappedValue = url.path
        return true
    }

    /// T19 presses these choosers through Accessibility; like the create sheet, they must not hold
    /// that request in a modal loop (FileSelection). Cancel keeps the typed or earlier path.
    @MainActor
    static func choose(with panel: FileSelectionPanel, directory: Bool, backup: Bool = false, extensions: [String]? = nil, path: Binding<String>) {
        FileSelection.present(panel, directories: directory, alsoFolders: backup, extensions: extensions) { path.wrappedValue = $0.path }
    }
}
