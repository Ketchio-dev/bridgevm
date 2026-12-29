import CoreVideo
import Darwin
import Foundation

/// The VMM asks for one frame at a time, only when Windows is reading
/// the virtual camera. All capture work runs off the UI thread.
final class HvfCameraLink {
    enum Event { case capturing, idle, cameraFailed, disconnected }
    private let queue = DispatchQueue(label: "BridgeVM.MacCamera", qos: .userInitiated)
    private let fd: Int32
    private let reader: DispatchSourceRead
    private let timer: DispatchSourceTimer
    private let makeSource: () -> HvfCameraSource
    private let event: @MainActor (Event) -> Void
    private var source: HvfCameraSource?
    private var pixels: HvfCameraPixels?
    private var frame = Data()
    private var requested = false
    private var deadline = DispatchTime.distantFuture

    init(fd: Int32, makeSource: @escaping () -> HvfCameraSource, event: @escaping @MainActor (Event) -> Void) {
        self.fd = fd
        self.makeSource = makeSource
        self.event = event
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
        reader.setEventHandler { [weak self] in self?.request() }
        // Keep the descriptor alive through the last read and cancellation.
        reader.setCancelHandler { [self] in stopCapture() }
        timer.setEventHandler { [weak self] in self?.checkIdle() }
        reader.activate()
        timer.activate()
    }

    deinit { Darwin.close(fd) }

    /// Shut down delivery immediately, even if capture is still starting.
    func disconnect() {
        shutdown(fd, SHUT_RDWR)
        reader.cancel()
        timer.cancel()
    }

    private func report(_ change: Event) {
        DispatchQueue.main.async { [event] in event(change) }
    }

    private func fail(_ error: Event) {
        disconnect()
        report(error)
    }

    private func request() {
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_DONTWAIT)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n == 1, byte == 1, !requested else { return fail(.disconnected) }
        requested = true
        deadline = .now() + 5
        guard source == nil, !reader.isCancelled else { return }
        let capture = makeSource()
        source = capture
        pixels = HvfCameraPixels()
        timer.schedule(deadline: deadline)
        guard pixels != nil, !reader.isCancelled,
              capture.start(on: queue, deliver: { [weak self] buffer in self?.deliver(buffer) }) else {
            return fail(.cameraFailed)
        }
        report(.capturing)
    }

    private func deliver(_ image: CVPixelBuffer) {
        guard requested, !reader.isCancelled else { return }
        guard pixels?.write(image, to: &frame) == true else { return fail(.cameraFailed) }
        guard HvfCameraSocket.send(frame, to: fd) else { return fail(.disconnected) }
        requested = false
        // Windows may keep the USB endpoint open long after the call ends.
        deadline = .now() + 1
        timer.schedule(deadline: deadline)
    }

    private func checkIdle() {
        guard source != nil, !reader.isCancelled else { return }
        if DispatchTime.now() < deadline {
            timer.schedule(deadline: deadline)
        } else if requested {
            fail(.cameraFailed)
        } else {
            stopCapture()
            report(.idle)
        }
    }

    private func stopCapture() {
        source?.stop()
        source = nil
        pixels = nil
        frame = Data()
    }
}
