import SwiftUI

struct LibraryIssuesSection: View {
    let issues: [VMLibraryIssue]
    var compact = false
    @State private var showingAll = false

    var body: some View {
        Group {
            if compact {
                // Orange only on the icon: small orange text on white is below 4.5:1 contrast.
                Button { showingAll = true } label: {
                    Label {
                        Text("Library items needing attention: \(issues.count) · View details")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("bridgevm.library.issues.show-all")
            } else {
                section
            }
        }
        .sheet(isPresented: $showingAll) {
            LibraryIssuesDetails(issues: issues) { showingAll = false }
        }
    }

    private var section: some View {
        Section("Library warnings") {
            Label("Library items needing attention: \(issues.count)", systemImage: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            ForEach(Array(issues.prefix(3))) { issue in
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.entry.lastPathComponent)
                        .font(.caption.bold())
                    Text(issue.message).font(.caption2).foregroundColor(.secondary)
                }
                .help(issue.path)
            }
            Button("Show All Warnings") { showingAll = true }
                .accessibilityIdentifier("bridgevm.library.issues.show-all")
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
                            NSWorkspace.shared.activateFileViewerSelecting([issue.entry])
                        }
                        .buttonStyle(.borderless)
                    }
                    Text(issue.message).fixedSize(horizontal: false, vertical: true)
                    Text(issue.path).font(.caption.monospaced()).foregroundStyle(.secondary)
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
