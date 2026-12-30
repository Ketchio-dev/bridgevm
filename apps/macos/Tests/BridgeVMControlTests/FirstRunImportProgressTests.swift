import XCTest
@testable import BridgeVMControl

final class FirstRunImportProgressTests: XCTestCase {
    private final class Stages: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [FirstRunImportStage] = []
        func append(_ stage: FirstRunImportStage) { lock.lock(); values.append(stage); lock.unlock() }
        var snapshot: [FirstRunImportStage] { lock.lock(); defer { lock.unlock() }; return values }
    }

    private final class Callback: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (@Sendable (FirstRunImportStage) -> Void)?
        func store(_ value: @escaping @Sendable (FirstRunImportStage) -> Void) {
            lock.lock(); self.value = value; lock.unlock()
        }
        func send(_ stage: FirstRunImportStage) {
            lock.lock(); let callback = value; lock.unlock()
            callback?(stage)
        }
    }

    func testActualWorkerReportsStagesAtCopyAndSaveBoundaries() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let stages = Stages()
        let result = FirstRunImportWorker.run(fixture.inputs(), libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper, progress: { stage in
                stages.append(stage)
                let config = fixture.entry.appendingPathComponent("vm.json")
                XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
                if stage == .saving {
                    do {
                        let data = try Data(contentsOf: fixture.entry.appendingPathComponent("bundle/disks/hvf-target.raw"))
                        XCTAssertEqual(data, Data([1, 2, 3, 4]))
                    } catch { XCTFail("copied disk must exist before saving: \(error)") }
                } else {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path))
                }
            })
        guard case .committed = result else { return XCTFail("expected committed import") }
        XCTAssertEqual(stages.snapshot, [.validating, .copying, .saving])
        try fixture.assertPersisted()
    }

    func testSaveCurrentAndRestoreCountsBothDiskChecks() throws {
        let f = try FirstRunImportTransactionFixture()
        defer { f.remove() }
        let disk = try FileHandle(forWritingTo: f.disk)
        try disk.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try disk.close()
        let snapshots = f.root.appendingPathComponent("metadata/snapshots")
        let previous = snapshots.appendingPathComponent("previous.snapshot")
        let backup = snapshots.appendingPathComponent("backup.snapshot")
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let helper = HvfMediaImportTestSupport.helper
        _ = try HvfWindowsSnapshotCommand.invoke(helper, ["create", f.disk.path, f.vars.path, previous.path, "example"])
        let reports = Stages()
        _ = try HvfHelperProcess.$diskCheck.withValue({ reports.append(.checkingDisk(percent: $0)) }) {
            try HvfWindowsSnapshotCommand.invoke(helper, ["restore-saving", previous.path, f.disk.path, f.vars.path, backup.path, "example"])
        }
        let values = reports.snapshot.map { $0.order.1 }
        XCTAssertEqual(values, values.sorted())
        XCTAssertTrue(values.contains { (1..<50).contains($0) })
        XCTAssertTrue(values.contains { (51..<100).contains($0) })
        XCTAssertEqual(values.last, 100)
    }

    func testConversionCanStartAfterCheckingAFixedVHD() {
        var state = FirstRunImportProgress()
        let id = state.begin()
        state.advance(.checkingDisk(percent: 100), operation: id)
        XCTAssertTrue(state.stage?.canCancel == true)
        state.advance(.converting(.vhd, percent: 0), operation: id)
        state.advance(.checkingDisk(percent: 98), operation: id)
        XCTAssertEqual(state.stage?.label, "Converting VHD disk…")
        XCTAssertTrue(state.stage?.canCancel == true)
    }

    func testARealSnapshotImportReportsDiskProgressOnlyForTheSystemDisk() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let disk = try FileHandle(forWritingTo: fixture.disk)
        try disk.truncate(atOffset: 16 * 1024 * 1024 + 1)
        try disk.close()
        let saved = fixture.root.appendingPathComponent("before.snapshot")
        let helper = HvfMediaImportTestSupport.helper
        try HvfMediaImportHelper.invoke(helper, arguments: ["export", fixture.disk.path, fixture.vars.path, saved.path, "source"])
        let inputs = FirstRunImport.Inputs(displayName: "copy", diskPath: saved.path, varsPath: "",
            vtpmStateDir: nil, memMiB: 4096, cpuCount: 2)
        let stages = Stages()
        let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library,
            snapshotHelper: helper, progress: { stages.append($0) })
        guard case .committed = result else { return XCTFail("expected a copy") }
        let percentages = stages.snapshot.compactMap { stage -> Int? in
            if case let .checkingDisk(percent) = stage { return percent }
            return nil
        }
        XCTAssertTrue(percentages.contains { (1...99).contains($0) })
        XCTAssertEqual(percentages, Set(percentages).sorted())
        XCTAssertEqual(percentages.last, 100)
        XCTAssertEqual(stages.snapshot.last, .saving)
        XCTAssertEqual(FirstRunImportStage.checkingDisk(percent: 40).conversionFraction, 0.4)
    }

    func testLinuxInstallerNeedsAWritableLocationNotACopyOfTheISO() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let iso = Data(count: 0x8001) + Data("CD001".utf8)
        try iso.write(to: fixture.disk)
        let stages = Stages()
        let inputs = FirstRunImport.Inputs(displayName: "Linux", diskPath: fixture.disk.path,
            memMiB: 4096, cpuCount: 2, linux: true, expectsInstaller: true, storageDir: fixture.vars)
        let result = FirstRunImportWorker.run(inputs, libraryRoot: fixture.library, progress: { stages.append($0) })
        guard case .failed(let message) = result else { return XCTFail("Location is a file") }
        XCTAssertTrue(message.contains("Location"), message)
        XCTAssertFalse(stages.snapshot.contains(where: { $0.canCancel }), "There is no copy or conversion to cancel")
        XCTAssertEqual(try Data(contentsOf: fixture.disk), iso)
        XCTAssertTrue(VMLibrary.list(rootURL: fixture.library).isEmpty)
    }

    func testValidationFailureDoesNotClaimCopyOrSaveStarted() throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let stages = Stages()
        let result = FirstRunImportWorker.run(fixture.inputs(""), libraryRoot: fixture.library,
            snapshotHelper: HvfMediaImportTestSupport.helper, progress: { stages.append($0) })
        guard case .failed = result else { return XCTFail("invalid name must fail") }
        XCTAssertEqual(stages.snapshot, [.validating])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry.path))
    }

    func testConversionPercentOnlyRisesAndSavingFollows() {
        var state = FirstRunImportProgress()
        let operation = state.begin(displayName: "Windows Studio")
        XCTAssertEqual(state.displayName, "Windows Studio")
        state.advance(.converting(.qcow2, percent: 0), operation: operation)
        XCTAssertNil(state.stage?.conversionFraction, "the spinner until the first percent")
        state.advance(.converting(.qcow2, percent: 40), operation: operation)
        state.advance(.converting(.qcow2, percent: 12), operation: operation)
        XCTAssertEqual(state.stage, .converting(.qcow2, percent: 40))
        XCTAssertEqual(state.stage?.label, "Converting QCOW2 disk… 40%")
        XCTAssertEqual(state.stage?.conversionFraction, 0.4)
        state.advance(.saving, operation: operation)
        state.advance(.converting(.qcow2, percent: 100), operation: operation)
        XCTAssertEqual(state.stage, .saving)
        XCTAssertNil(state.stage?.conversionFraction)
    }

    func testProgressIsMonotonicAndIgnoresFinishedAndPreviousOperations() {
        var state = FirstRunImportProgress()
        let first = state.begin()
        state.advance(.saving, operation: first)
        state.advance(.copying, operation: first)
        XCTAssertEqual(state.stage, .saving)
        state.finish(error: nil)
        state.advance(.readingLibrary, operation: first)
        XCTAssertEqual(state.stage, .complete)
        XCTAssertFalse(state.isBusy)
        let second = state.begin()
        state.advance(.saving, operation: first)
        XCTAssertEqual(state.stage, .validating)
        state.advance(.copying, operation: second)
        XCTAssertEqual(state.stage, .copying)
    }

    @MainActor
    func testSuccessfulImportIgnoresLateWorkerCallback() async throws {
        let fixture = try FirstRunImportTransactionFixture()
        defer { fixture.remove() }
        let model = LibraryModel(rootURL: fixture.library, migrateLegacy: false)
        model.selectedID = LibraryModel.firstRunImportSelectionID
        let callback = Callback()
        let error = await model.importExistingHvfVM(fixture.inputs(), snapshotHelper: HvfMediaImportTestSupport.helper,
            worker: { inputs, root, helper, progress in
                callback.store(progress)
                return FirstRunImportWorker.run(inputs, libraryRoot: root, snapshotHelper: helper, progress: progress)
            })
        XCTAssertNil(error)
        XCTAssertEqual(model.firstRunImport.stage, .complete)
        callback.send(.copying)
        callback.send(.saving)
        await Task.yield()
        XCTAssertFalse(model.firstRunImportBusy)
        XCTAssertEqual(model.firstRunImport.stage, .complete)
        XCTAssertEqual(model.selectedID, "imported")
    }
}
