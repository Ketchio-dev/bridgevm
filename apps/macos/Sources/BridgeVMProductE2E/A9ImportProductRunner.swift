import AppKit
import Foundation
struct A9ImportRunOutcome {
    var evidence: A9ImportEvidence
    var failureCode: String
    var failureDetail: String
    var cleanupVerified: Bool
    var uiFrontendAutomated: Bool
}

final class A9ImportProductRunner {
    let request: A9ImportRequest
    let fileManager: FileManager
    private var application: Process?
    private var ui: T17UIControlling?

    init(request: A9ImportRequest, fileManager: FileManager = .default) {
        self.request = request; self.fileManager = fileManager
    }

    func run() -> A9ImportRunOutcome {
        var evidence = A9ImportEvidence(nonce: request.nonce)
        var failure = "internal-error"; var detail = ""; var automated = false
        do {
            try evidence.prove(.artifactPreflight)
            try authenticateSource(&evidence)
            try evidence.prove(.sourceAuthenticated)
            try request.prepareLane(fileManager: fileManager)
            let process = try request.launchApplication(log: "import-product-app.log", arguments: [])
            application = process; _ = T17Activation.bringToFront(pid: process.processIdentifier)
            let control = try T17Accessibility(pid: process.processIdentifier)
            ui = control; automated = true
            try importVM(control)
            try verifyImportedConfiguration()
            try evidence.prove(.uiImported)
            try authenticateImported(&evidence)
            try requireMatchingInitialMedia(evidence)
            try evidence.prove(.importedMediaAuthenticated)
            let ready = try bootToFirstReady(control)
            try evidence.prove(.firstReady)
            try T17GuestJourney(request: request, ui: control, fileManager: fileManager)
                .run(firstReady: ready) { try evidence.prove(A9ImportStage(rawValue: $0.rawValue)!) }
            try authenticateFinal(&evidence)
            try requireUnchangedSource(evidence)
            failure = "none"
        } catch let blocker as T17Blocker {
            failure = blocker.code; detail = blocker.detail
        } catch {
            failure = "internal-error"; detail = String(describing: error)
        }
        let clean = stopOwnedApplication()
        return A9ImportRunOutcome(evidence: evidence, failureCode: failure, failureDetail: detail,
            cleanupVerified: clean, uiFrontendAutomated: automated)
    }

    private func importVM(_ ui: T17UIControlling) throws {
        try A9ImportFormEntry.enter(request, ui: ui)
        try A9ImportRuntimeNavigation.openRuntimeControls(ui) { A9ImportEndState.capture(ui, request: request, fileManager: fileManager) }
    }

    private func verifyImportedConfiguration() throws {
        let config = URL(fileURLWithPath: request.libraryRootPath)
            .appendingPathComponent(request.vmSlug).appendingPathComponent("vm.json")
        guard T17BoundedLog.regularFile(config),
              let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any],
              object["id"] as? String == request.vmSlug,
              object["name"] as? String == request.vmName,
              object["backendKind"] as? String == "hvf-engine",
              object["bundlePath"] as? String == request.bundlePath,
              object["diskPath"] as? String == request.diskPath,
              object["installPending"] as? Bool != true else {
            throw T17Blocker(code: "import-registration-invalid", detail: "persisted imported VM identity is incomplete or mismatched")
        }
    }

    private func bootToFirstReady(_ ui: T17UIControlling) throws -> String {
        try T17RuntimeIntegrationSetup.apply(sharePath: request.sharePath, bundle: request.bundle, ui: ui)
        try ui.press("bridgevm.windows.runtime.start", timeout: 20)
        return try T17FirstReadyWaiter.wait(observe: {
            try T17FirstReadyObservation.capture(
                readyLine: T17BoundedLog.firstReady(self.request.runLog), applicationRunning: self.application?.isRunning == true, ui: ui)
        }, diagnostic: { T17FirstBootDiagnostic.capture(self.request.runLog) })
    }

    private func stopOwnedApplication() -> Bool {
        try? ui?.press("bridgevm.dashboard.back", timeout: 2) // Shut Down is on the dashboard
        try? ui?.press("bridgevm.dashboard.runtime.stop", timeout: 2)
        _ = T17Wait.until(timeout: 30) { HvfStopLine.systemOffObserved(in: T17BoundedLog.text(self.request.runLog, whole: true)) }
        guard let application else { return true }
        if application.isRunning { application.terminate() }
        _ = T17Wait.until(timeout: 10) { !application.isRunning }
        if application.isRunning { application.interrupt() }
        _ = T17Wait.until(timeout: 5) { !application.isRunning }
        return !application.isRunning && A9ImportedKeyCleanup.run(request: request, fileManager: fileManager)
    }

}

/// The import lane's media authentication: the sealed source, the media the UI imported, the final
/// selected media and vTPM tree, and the source left unchanged.
extension A9ImportProductRunner {
    func authenticateSource(_ evidence: inout A9ImportEvidence) throws {
        try evidence.authenticate("source_disk_sha256", file: URL(fileURLWithPath: request.sourceDiskPath))
        try evidence.authenticate("source_vars_sha256", file: URL(fileURLWithPath: request.sourceVarsPath))
        try evidence.authenticateTree("source_vtpm_tree_sha256", root: URL(fileURLWithPath: request.sourceVtpmPath), fileManager: fileManager)
    }

    func authenticateImported(_ evidence: inout A9ImportEvidence) throws {
        try evidence.authenticate("imported_initial_disk_sha256", file: URL(fileURLWithPath: request.diskPath))
        try evidence.authenticate("imported_initial_vars_sha256", file: URL(fileURLWithPath: request.varsPath))
        try evidence.authenticateTree("imported_initial_vtpm_tree_sha256", root: URL(fileURLWithPath: request.vtpmStatePath), fileManager: fileManager)
    }

    func authenticateFinal(_ evidence: inout A9ImportEvidence) throws {
        try evidence.authenticateSelectedMedia(disk: request.diskPath, vars: request.varsPath)
        try evidence.authenticateTree("final_vtpm_tree_sha256", root: URL(fileURLWithPath: request.vtpmStatePath), fileManager: fileManager)
        try evidence.authenticate("guest_evidence_sha256", file: URL(fileURLWithPath: request.guestEvidencePath))
    }

    func requireMatchingInitialMedia(_ evidence: A9ImportEvidence) throws {
        guard evidence.hashes["source_disk_sha256"] == evidence.hashes["imported_initial_disk_sha256"],
              evidence.hashes["source_vars_sha256"] == evidence.hashes["imported_initial_vars_sha256"],
              evidence.hashes["source_vtpm_tree_sha256"] == evidence.hashes["imported_initial_vtpm_tree_sha256"] else {
            throw T17Blocker(code: "import-media-mismatch", detail: "UI-imported media differs from the sealed source")
        }
    }

    func requireUnchangedSource(_ evidence: A9ImportEvidence) throws {
        guard evidence.hashes["source_disk_sha256"] == (try T17Evidence.sha256(URL(fileURLWithPath: request.sourceDiskPath))),
              evidence.hashes["source_vars_sha256"] == (try T17Evidence.sha256(URL(fileURLWithPath: request.sourceVarsPath))),
              evidence.hashes["source_vtpm_tree_sha256"] == (try A9ImportTreeDigest.compute(URL(fileURLWithPath: request.sourceVtpmPath), fileManager: fileManager)) else {
            throw T17Blocker(code: "source-media-mutated", detail: "the installed-disk import changed its read-only source")
        }
    }
}
