import AVFoundation
import Combine

/// Adding the USB device never opens a camera. The user grants this
/// connection to one running VM, for at most the current boot.
@MainActor
final class HvfMacCamera: ObservableObject {
    enum State: Equatable { case off, asking, connected, inUse }
    @Published private(set) var state = State.off
    @Published private(set) var problem: String?
    @Published var dismissed = false
    private var attempt: UUID?
    private(set) var helper: pid_t?
    private var link: HvfCameraLink?
    var requestPermission: (@escaping @MainActor (Bool) -> Void) -> Void = { answer in
        guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil else {
            return answer(false)
        }
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async { answer(granted) }
        }
    }
    var open = HvfCameraSocket.open
    var makeSource: () -> HvfCameraSource = { HvfCameraCapture() }

    deinit { link?.disconnect() }

    var active: Bool { state != .off }
    var status: String? {
        switch state {
        case .off: problem
        case .asking: "Waiting for camera permission on your Mac."
        case .connected: "Mac camera connected. Windows apps can request video."
        case .inUse: "Windows is using your Mac camera."
        }
    }

    private static let lost = "The camera disconnected. Choose Connect Mac Camera to try again."

    func connect(to pid: pid_t, stillCurrent: @escaping @MainActor () -> Bool) {
        guard !active else { return }
        let id = UUID()
        attempt = id
        helper = pid
        problem = nil
        dismissed = false
        state = .asking
        requestPermission { [weak self] granted in
            guard let self, attempt == id else { return }
            guard stillCurrent() else { return disconnect() }
            guard granted else {
                return disconnect("Camera access is off. Allow BridgeVM in System Settings › Privacy & Security › Camera and connect again.")
            }
            guard let fd = open(pid) else {
                return disconnect("The USB camera is unavailable. Shut down Windows, check Settings › Hardware and start it again.")
            }
            link = HvfCameraLink(fd: fd, makeSource: makeSource) { [weak self] event in
                guard let self, attempt == id else { return }
                switch event {
                case .capturing: state = .inUse
                case .idle: state = .connected
                case .cameraFailed:
                    disconnect("The Mac camera is unavailable. Check the camera and choose Connect Mac Camera again.")
                case .disconnected: disconnect(Self.lost)
                }
            }
            state = .connected
        }
    }

    func disconnect(_ message: String? = nil) {
        guard active || problem != message else { return }
        attempt = nil
        helper = nil
        link?.disconnect()
        link = nil
        state = .off
        problem = message
        dismissed = false
    }
}

extension HvfEngineSession {
    var cameraHelper: pid_t? {
        guard config.cameraEnabled, !isLinuxGuest, pauseAvailable, !pause.holdsInput,
              restartRequest == nil, let controller = ownedController,
              controller.activeHelperGeneration == helperLogGeneration else { return nil }
        return controller.liveHelperPID
    }

    func setCameraConnected(_ enabled: Bool) {
        if !enabled { return camera.disconnect() }
        guard let helper = cameraHelper else { return }
        let boot = guestBoot
        camera.connect(to: helper) { [weak self] in
            self?.guestBoot == boot && self?.cameraHelper == helper
        }
    }
}
