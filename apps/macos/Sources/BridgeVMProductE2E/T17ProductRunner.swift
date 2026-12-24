import AppKit
import CryptoKit
import Foundation

struct T17RunOutcome {
    var evidence: T17Evidence
    var failureCode: String; var failureDetail: String
    var cleanupVerified: Bool
    var installerSourcePath: String
    var uiFrontendAutomated: Bool
}

final class T17ProductRunner {
    let request: T17Request
    private let fileManager: FileManager
    private(set) var application: Process?
    private(set) var ui: T17UIControlling?
    private var installationPending = false

    init(request: T17Request, fileManager: FileManager = .default) {
        self.request = request
        self.fileManager = fileManager
    }

    func run() -> T17RunOutcome {
        var evidence = T17Evidence(nonce: request.nonce)
        var failure = "internal-error"; var detail = ""
        var sourcePath = "absent"
        var uiFrontendAutomated = false, afterReady = false
        do {
            try evidence.prove(.artifactPreflight)
            try request.prepareLane(fileManager: fileManager)
            try T17PrivateUnattend.write(to: privateUnattend, nonce: request.nonce, fileManager: fileManager)
            let process = try request.launchApplication(log: "product-app.log", arguments: ["--e2e-unattend-path", privateUnattend.path])
            application = process; _ = T17Activation.bringToFront(pid: process.processIdentifier)
            let control = try T17Accessibility(pid: process.processIdentifier)
            ui = control
            uiFrontendAutomated = true
            try createVM(control)
            try verifyCreatedVM()
            try evidence.prove(.vmCreated)
            try installWindows(control)
            let source = try productInstallerSource()
            sourcePath = source.path
            try evidence.authenticate("installer_source_sha256", file: source)
            try evidence.prove(.sourcePrepared)
            try verifyInstalledVM()
            try evidence.authenticateSelectedMedia(disk: request.diskPath, vars: request.varsPath)
            try evidence.prove(.windowsInstalled)
            try verifySecureBootReceipt()
            try evidence.authenticate("secure_boot_receipt_sha256", file: URL(fileURLWithPath: request.secureBootReceiptPath))
            try evidence.prove(.secureBootProvisioned)
            let readyLine = try bootToFirstReady(control)
            try evidence.prove(.firstReady); afterReady = true
            try T17GuestJourney(request: request, ui: control, fileManager: fileManager)
                .run(firstReady: readyLine) { try evidence.prove($0) }
            try evidence.authenticateSelectedMedia(disk: request.diskPath, vars: request.varsPath)
            try evidence.authenticate("guest_evidence_sha256", file: URL(fileURLWithPath: request.guestEvidencePath))
            failure = "none"
        } catch let blocker as T17Blocker {
            failure = blocker.code; detail = blocker.detail + (afterReady ? "; " + freezeAfterFirstReady() : "")  // keep the detail
        } catch {
            failure = "internal-error"; detail = String(describing: error)
        }
        let clean = stopOwnedApplication()
        return T17RunOutcome(evidence: evidence, failureCode: failure, failureDetail: detail,
                             cleanupVerified: clean, installerSourcePath: sourcePath,
                             uiFrontendAutomated: uiFrontendAutomated)
    }

    private func createVM(_ ui: T17UIControlling) throws {
        try ui.press("bridgevm.first-run.create", timeout: 30)
        try ui.press("bridgevm.create.windows.install", timeout: 10)
        try ui.setText(request.vmName, identifier: "bridgevm.create.name", timeout: 10)
        try ui.choose(path: request.isoPath, from: "bridgevm.create.windows.iso.choose", timeout: 15)
        try T17OwnDriverChoice.choose(folder: request.guestPayloadPath, manifest: request.guestPayloadManifestPath, ui: ui)
        try ui.press("bridgevm.create.commit", timeout: 15)
        try ui.waitFor("bridgevm.windows.install.view", timeout: 60)
    }

    private func installWindows(_ ui: T17UIControlling) throws {
        installationPending = true
        try ui.press("bridgevm.install.start", timeout: 20)
        try T17InstallMonitor.wait(
            applicationIsRunning: { self.application?.isRunning == true },
            installedRuntimeVisible: {
                ["bridgevm.windows.runtime.view", "bridgevm.dashboard.advanced"].contains { (try? ui.waitFor($0, timeout: 1)) != nil }
            },
            stage: { try? ui.text(T17InstallMonitor.stageIdentifier, timeout: 1) },
            failure: { try? ui.text(T17InstallMonitor.failureIdentifier, timeout: 1) })
        installationPending = false
    }

    private func verifyCreatedVM() throws {
        let config = vmRoot.appendingPathComponent("vm.json")
        let object = try jsonObject(config)
        try T17CreatedVMIdentity.verify(
            object, name: request.vmName, id: request.vmSlug, bundlePath: bundle.path)
        let managedISO = bundle.appendingPathComponent("disks/installer.iso")
        let managedPayload = bundle.appendingPathComponent("metadata/windows-guest-payload", isDirectory: true)
        let managedManifest = bundle.appendingPathComponent("metadata/windows-guest-payload.tsv")
        let managedUnattend = bundle.appendingPathComponent("metadata/windows-install-unattend.xml")
        guard try T17Evidence.sha256(managedISO) == T17Evidence.sha256(URL(fileURLWithPath: request.isoPath)),
              try T17Evidence.sha256(managedManifest) == T17Evidence.sha256(URL(fileURLWithPath: request.guestPayloadManifestPath)),
              try T17Evidence.sha256(managedUnattend) == T17Evidence.sha256(privateUnattend),
              try treeDigest(managedPayload) == treeDigest(URL(fileURLWithPath: request.guestPayloadPath)) else {
            throw T17Blocker(code: "vm-creation-failed", detail: "managed install inputs differ from the UI-selected inputs")
        }
    }

    private func verifyInstalledVM() throws {
        let object = try jsonObject(vmRoot.appendingPathComponent("vm.json"))
        guard object["installPending"] as? Bool == false,
              regularFile(URL(fileURLWithPath: request.diskPath)),
              regularFile(URL(fileURLWithPath: request.varsPath)),
              fileManager.fileExists(atPath: bundle.appendingPathComponent("metadata/hvf-install-done.json").path) else {
            throw T17Blocker(code: "installer-failed", detail: "completed UI stage lacks durable installed media")
        }
        // Any entry, including a dangling link, means staging outlived the commit.
        guard (try? fileManager.attributesOfItem(atPath: bundle.appendingPathComponent("metadata/hvf-install-staging").path)) == nil else {
            throw T17Blocker(code: "installer-failed", detail: "completed install left private staging media in the bundle")
        }
    }

    private func verifySecureBootReceipt() throws {
        try T17SecureBootReceipt.verify(
            receipt: URL(fileURLWithPath: request.secureBootReceiptPath),
            policy: URL(fileURLWithPath: request.secureBootPolicyPath))
    }

    private func productInstallerSource() throws -> URL {
        let directory = URL(fileURLWithPath: request.libraryRootPath)
            .appendingPathComponent("Derived/WindowsInstallSources", isDirectory: true)
        let candidates = (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ))?.filter { regularFile($0) && $0.lastPathComponent.range(
            of: #"^win11-[0-9a-f]{64}\.raw$"#, options: .regularExpression) != nil } ?? []
        guard candidates.count == 1 else {
            throw T17Blocker(code: "installer-failed", detail: "product source cache identity is missing or ambiguous")
        }
        let source = candidates[0]
        let receipt = URL(fileURLWithPath: source.path + ".sha256")
        guard regularFile(receipt),
              (try String(contentsOf: receipt, encoding: .utf8)) == (try T17Evidence.sha256(source)) + "\n" else {
            throw T17Blocker(code: "installer-failed", detail: "product source cache digest receipt is missing or stale")
        }
        return source
    }

    private func stopOwnedApplication() -> Bool {
        return T17OwnedApplicationCleanup.stop(installationPending: installationPending,
            press: { try self.ui?.press($0, timeout: $1) },
            installStage: { try self.ui?.text(T17InstallMonitor.stageIdentifier, timeout: 1) },
            systemOffObserved: { HvfStopLine.systemOffObserved(in: T17BoundedLog.text(self.request.runLog, whole: true)) },
            applicationIsRunning: { self.application?.isRunning == true },
            terminate: { self.application?.terminate() }, interrupt: { self.application?.interrupt() })
    }

    private var vmRoot: URL { URL(fileURLWithPath: request.libraryRootPath).appendingPathComponent(request.vmSlug) }
    var bundle: URL { request.bundle }
    private var privateUnattend: URL { URL(fileURLWithPath: request.laneRoot).appendingPathComponent("e2e-unattend.xml") }

    private func regularFile(_ url: URL) -> Bool { T17BoundedLog.regularFile(url) }

    private func jsonObject(_ url: URL) throws -> [String: Any] {
        guard regularFile(url), let value = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw T17Blocker(code: "guest-evidence-missing", detail: "required product JSON is missing or malformed")
        }
        return value
    }

    private func treeDigest(_ root: URL) throws -> String {
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) else {
            throw T17Blocker(code: "vm-creation-failed", detail: "managed guest payload is missing")
        }
        var records: [String] = []
        for case let item as URL in enumerator {
            let info = try item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard info.isSymbolicLink != true else { throw T17Blocker(code: "vm-creation-failed", detail: "guest payload contains a symlink") }
            let relative = String(item.path.dropFirst(root.path.count + 1))
            if info.isDirectory == true { records.append("D\t\(relative)\n") }
            else if info.isRegularFile == true { records.append("F\t\(relative)\t\(try T17Evidence.sha256(item))\n") }
            else { throw T17Blocker(code: "vm-creation-failed", detail: "guest payload contains a non-regular entry") }
        }
        return SHA256.hash(data: Data(records.sorted().joined().utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
