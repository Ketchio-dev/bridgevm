import CoreVideo
import Darwin
import XCTest
@testable import BridgeVMControl

@MainActor
final class HvfCameraTests: XCTestCase {
    func testTheSettingOnlyAddsAWindowsDevice() throws {
        let fixture = try HvfRuntimeSessionStoreFixture()
        defer { fixture.clean() }
        let saved = fixture.config()
        fixture.save(saved)
        let library = fixture.library(probe: HvfClipboardSyncProbe())
        let session = try XCTUnwrap(library.hvfRuntimeDetailSession(for: saved))
        session.camera.requestPermission = { _ in XCTFail("Changing hardware must never ask for video.") }
        func appPID(_ config: HvfEngineConfig) -> String? {
            let args = config.runnerArguments(manifestPath: "m", runnerPath: "r", firmwareCodePath: "f", probePath: "p")
            return args.firstIndex(of: "--helper-camera-app").flatMap { args.dropFirst($0 + 1).first }
        }
        XCTAssertNil(appPID(session.config))
        XCTAssertTrue(session.applyCameraToggle(true) == (true, nil))
        let enabled = library.latestConfiguration(for: saved)
        XCTAssertEqual(appPID(try XCTUnwrap(HvfEngineConfig.libraryVM(enabled, rootURL: fixture.root))), String(getpid()))
        XCTAssertEqual(appPID(session.config), String(getpid()))
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).canConnectCamera)
        var linux = session.config
        linux.linuxGuest = true
        XCTAssertNil(appPID(linux))
        XCTAssertEqual(HvfVMSettingsSheet.Destination.matches("webcam"), [.hardware])
        XCTAssertTrue(HvfVMSettingsSheet.Destination.matches("webcam", linux: true).isEmpty)
        XCTAssertTrue(session.applyCameraToggle(false) == (false, nil))
        XCTAssertNil(library.latestConfiguration(for: saved).cameraEnabled)
        XCTAssertNil(appPID(session.config))
    }

    func testPermissionCannotCrossPauseAnotherBootOrAHelperExit() throws {
        let f = try HvfOwnedRuntimeControllerTests.Fixture(inputFile: true)
        defer { f.clean() }
        let session = f.base.session()
        session.process = f.process
        session.ownedController = f.controller
        session.ownedProcessIdentity = f.controller.identity
        let token = f.controller.identity.token
        f.controller.onChange = { [weak session] in session?.ownedRuntimeChanged(token: token) }
        session.connectionState = .booting
        session.beginOwnedInputBoot()
        let display = HvfDisplayWindowState(session: session)
        let camera = session.camera
        var answer: (@MainActor (Bool) -> Void)?
        camera.requestPermission = { answer = $0 }
        camera.open = { _ in XCTFail("No current permission"); return nil }
        f.controller.receive(.ready)
        f.controller.receive(.helperStarted(pid: 1235, generation: 0))
        display.perform(.camera(true))
        XCTAssertNil(answer)
        session.config.cameraEnabled = true
        XCTAssertTrue(HvfVirtualMachineMenuState(session: session).canConnectCamera)
        display.perform(.camera(true))
        XCTAssertEqual(camera.state, .asking)
        try XCTUnwrap(answer)(false)
        XCTAssertFalse(camera.active)
        XCTAssertTrue(try XCTUnwrap(camera.problem).contains("Privacy"))
        display.perform(.camera(true))
        let stale = try XCTUnwrap(answer)
        display.perform(.camera(false))
        display.perform(.camera(true))
        stale(true)
        XCTAssertEqual(camera.state, .asking)
        session.pause = .paused
        try XCTUnwrap(answer)(true)
        XCTAssertFalse(camera.active)
        session.pause = .running
        display.perform(.camera(true))
        XCTAssertTrue(camera.active)
        session.guestBootChanged()
        try XCTUnwrap(answer)(true)
        XCTAssertFalse(camera.active)
        display.perform(.camera(true))
        XCTAssertTrue(camera.active)
        f.controller.receive(.helperReaped)
        try XCTUnwrap(answer)(true)
        XCTAssertFalse(camera.active)
        XCTAssertFalse(HvfVirtualMachineMenuState(session: session).canConnectCamera)
    }

    func testAReadStartsCaptureLetterboxesThePictureAndStopsWhenIdle() async throws {
        let camera = HvfMacCamera()
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        let peer = pair[1]
        defer { camera.disconnect(); close(peer) }
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        XCTAssertEqual(setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)), 0)
        let stopped = expectation(description: "release the source after the last request")
        camera.requestPermission = { $0(true) }
        camera.open = { _ in pair[0] }
        camera.makeSource = { WhiteCamera(stopped: stopped) }
        camera.connect(to: 431) { true }
        XCTAssertEqual(camera.state, .connected)
        var byte: UInt8 = 1
        XCTAssertEqual(send(peer, &byte, 1, 0), 1)
        let bytes = await Task.detached {
            var frame = [UInt8](repeating: 0, count: HvfCameraPixels.bytes)
            let received = frame.withUnsafeMutableBytes { recv(peer, $0.baseAddress, $0.count, MSG_WAITALL) }
            return Array(frame.prefix(max(0, received)))
        }.value
        XCTAssertEqual(bytes.count, 640 * 480 * 2)
        if bytes.count == HvfCameraPixels.bytes {
            XCTAssertEqual(Array(bytes.prefix(4)), [16, 128, 16, 128])
            XCTAssertGreaterThan(bytes[240 * 1280 + 640], 220)
            XCTAssertEqual(Array(bytes.suffix(4)), [16, 128, 16, 128])
        }
        await fulfillment(of: [stopped], timeout: 5)
        XCTAssertTrue(camera.active)
        camera.disconnect()
        XCTAssertEqual(camera.state, .off)
        XCTAssertEqual(recv(peer, &byte, 1, 0), 0)
    }
}

private final class WhiteCamera: HvfCameraSource {
    let stopped: XCTestExpectation
    init(stopped: XCTestExpectation) { self.stopped = stopped }

    func start(on queue: DispatchQueue, deliver: @escaping (CVPixelBuffer) -> Void) -> Bool {
        var image: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess,
              let image, CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { return false }
        memset(CVPixelBufferGetBaseAddress(image), 255, CVPixelBufferGetBytesPerRow(image) * 720)
        CVPixelBufferUnlockBaseAddress(image, [])
        deliver(image)
        return true
    }
    func stop() { stopped.fulfill() }
}
