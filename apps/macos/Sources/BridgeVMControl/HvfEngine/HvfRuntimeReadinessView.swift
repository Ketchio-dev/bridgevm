import SwiftUI

/// Whether Windows can start with the paths above it, and why not.
struct HvfRuntimeReadinessView: View {
    @ObservedObject var model: HvfRuntimeReadinessModel
    let configuration: HvfEngineConfig
    let repoRoot: URL

    var body: some View {
        HStack(alignment: .top) {
            if let report = model.report(configuration: configuration, repoRoot: repoRoot) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(report.launchReady ? "Ready to start Windows" : "Can’t start Windows yet",
                          systemImage: report.launchReady ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(report.launchReady ? .green : .red)
                    ForEach(report.launchBlockers) { caption($0.summary, .red) }
                    ForEach(report.productLimitations, id: \.self) { caption($0, .secondary) }
                }
            } else {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Checking whether Windows can start…").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Check Again") { model.request(configuration: configuration, repoRoot: repoRoot, force: true) }
                .disabled(model.isChecking)
                .accessibilityIdentifier("bridgevm.windows.runtime.readiness.refresh")
        }
    }

    private func caption(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}
