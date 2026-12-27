import SwiftUI

struct LibraryIssuesSection: View {
    let issues: [VMLibraryIssue]
    @State private var showingAll = false

    var body: some View {
        // Orange only on the icon: small orange text on white is below 4.5:1 contrast.
        Button { showingAll = true } label: {
            Label {
                Text(issues.count == 1 ? "1 library warning" : "\(issues.count) library warnings")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .buttonStyle(.link).font(.caption)
        .accessibilityIdentifier("bridgevm.library.issues.show-all")
        .sheet(isPresented: $showingAll) {
            LibraryIssuesDetails(issues: issues) { showingAll = false }
        }
    }
}

struct LibraryIssuesDetails: View {
    let issues: [VMLibraryIssue]
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Library warnings (\(issues.count))", systemImage: "exclamationmark.triangle")
                .font(.title2.weight(.semibold))
            Text("BridgeVM found these issues while reading your library.")
                .foregroundStyle(.secondary)
            List(issues) { issue in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(issue.entry.lastPathComponent).font(.headline)
                        Spacer()
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([issue.revealURL])
                        }
                        .buttonStyle(.borderless)
                    }
                    Text(issue.message).fixedSize(horizontal: false, vertical: true)
                    Text(issue.displayPath).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .textSelection(.enabled)
                .padding(.vertical, 6)
            }
            .accessibilityIdentifier("bridgevm.library.issues.list")
            HStack {
                Spacer()
                Button("Close", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bridgevm.library.issues.close")
            }
        }
        .padding(24)
        .frame(width: 600, height: 420)
    }
}
