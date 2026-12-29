import Foundation
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfWindowsInstallFailureFeedbackTests: XCTestCase {
    func testPreparationErrorsNeverExposeTypesCodesOrInternalDescriptions() async throws {
        let errors: [Error] = [
            HvfWindowsBootSeed.SeedError.gptUnreadable, HvfWindowsBootSeed.SeedError.espNotFound,
            HvfWindowsBootSeed.SeedError.varstoreUnreadable, HvfWindowsBootSeed.SeedError.varstoreFull,
            HvfWindowsBootSeed.SeedError.secureBootManifestMissing,
            HvfWindowsBootSeed.SeedError.secureBootManifestInvalid("raw detail"),
            HvfWindowsBootSeed.SeedError.secureBootConflict("raw detail"),
            HvfWindowsInstallStaging.Failure("raw detail"),
            VTPMStateSecurityError.keychainRead(-25308),
            VTPMImportedRecoveryError.destinationIdentityExists("test"),
            CocoaError(.fileWriteNoPermission), NSError(domain: NSPOSIXErrorDomain, code: 13),
            FirstRunImport.ValidationError.emptyName
        ]
        for error in errors {
            let plan = HvfWindowsInstallTestSupport.plan()
            defer { try? FileManager.default.removeItem(at: plan.repoRoot) }
            try FileManager.default.createDirectory(at: plan.files.setupDisk.deletingLastPathComponent(), withIntermediateDirectories: true)
            let process = HvfWindowsInstallCancellationProcess(gate: HvfWindowsInstallCancellationGate(), heldRequest: 0)
            let queue = HvfWindowsInstallPipelineQueue()
            let session = HvfWindowsInstallSession(plan: plan, validate: { _ in nil }, schedule: queue.enqueue,
                execution: .init(process: process, prepareMedia: { _ in throw error }))
            await session.start()?.value
            await queue.runNext()
            XCTAssertEqual(session.stage, .failed(WindowsFileFailureFeedback.preparation), String(reflecting: error))
            XCTAssertTrue(session.logLines.contains { $0.contains(String(reflecting: error)) }, "raw diagnostic retained")
        }
    }

    func testImportFailurePresentationKeepsRawDetailOnlyInDiagnostics() {
        let error = HvfWindowsBootSeed.SeedError.secureBootManifestMissing
        let text = WindowsFileFailureFeedback.report("import", error, sentence: WindowsFileFailureFeedback.importing)
        XCTAssertEqual(text, "BridgeVM couldn’t copy the disk. Check that its drive and the drive for the new VM are connected and that you can open the disk file, then import again.")
        XCTAssertFalse(text.contains("SeedError"))
        XCTAssertFalse(text.contains("error 4"))
        XCTAssertTrue(WindowsFileFailureFeedback.diagnostic("import", error).contains(String(reflecting: error)))
    }

    func testImportShowsFixedVHDXGuidanceWithoutPublishingDiagnosticDetails() {
        let guidance = [
            "Windows on this disk expects 4 KB disk sectors, which BridgeVM can’t provide yet, so choose a different disk.",
            "This disk depends on a parent disk. Export a standalone copy from the original VM app, then import that copy.",
            "This VHDX has pending changes. Attach it in Windows, detach it cleanly, then try again."
        ]
        for detail in guidance {
            let error = NSError(domain: "BridgeVM.MediaImport", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
            XCTAssertEqual(WindowsFileFailureFeedback.report("import", error, sentence: WindowsFileFailureFeedback.importing), detail)
        }
        let path = "/private/test/disk.vhdx"
        let error = NSError(domain: "BridgeVM.MediaImport", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: guidance[0] + "\n" + path])
        XCTAssertEqual(WindowsFileFailureFeedback.report("import", error, sentence: WindowsFileFailureFeedback.importing),
                       WindowsFileFailureFeedback.importing)
        XCTAssertTrue(WindowsFileFailureFeedback.diagnostic("import", error).contains(path))
    }

    func testImportSpaceRecoveryUsesTypedCopyAndKnownHelperErrors() {
        let cocoa = CocoaError(.fileWriteOutOfSpace)
        let helperMessage = "No space left on device. Free space on the destination volume and try again."
        let helper = NSError(domain: "BridgeVM.MediaImport", code: 1, userInfo: [NSLocalizedDescriptionKey: helperMessage])
        let errors: [Error] = [cocoa, helper, POSIXError(.ENOSPC)]
        for error in errors {
            XCTAssertTrue(WindowsFileFailureFeedback.isImportOutOfSpace(error))
            XCTAssertEqual(WindowsFileFailureFeedback.reportImport("import", error),
                "There isn’t enough free space to copy the disk. Free up space on the new VM’s drive, or choose another Location in Advanced settings, then import again.")
        }
        let unrelated = NSError(domain: "BridgeVM.MediaImport", code: 1,
                                userInfo: [NSLocalizedDescriptionKey: helperMessage + "\n/private/test/vars.fd"])
        XCTAssertEqual(WindowsFileFailureFeedback.reportImport("import", unrelated), WindowsFileFailureFeedback.importing)
        XCTAssertEqual(WindowsFileFailureFeedback.report("import-publication-sync", cocoa,
            sentence: WindowsFileFailureFeedback.unsynced), WindowsFileFailureFeedback.unsynced)
    }
}
