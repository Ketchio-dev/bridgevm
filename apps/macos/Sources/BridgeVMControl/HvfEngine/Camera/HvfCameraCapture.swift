import AVFoundation

/// All calls and frames use the link's serial queue. A new source is made
/// when Windows asks for video again after an idle period.
protocol HvfCameraSource: AnyObject {
    func start(on queue: DispatchQueue, deliver: @escaping (CVPixelBuffer) -> Void) -> Bool
    func stop()
}

final class HvfCameraCapture: NSObject, HvfCameraSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let capture = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private var deliver: ((CVPixelBuffer) -> Void)?

    func start(on queue: DispatchQueue, deliver: @escaping (CVPixelBuffer) -> Void) -> Bool {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera), capture.canAddInput(input) else { return false }
        capture.addInput(input)
        if capture.canSetSessionPreset(.vga640x480) { capture.sessionPreset = .vga640x480 }
        else if capture.canSetSessionPreset(.medium) { capture.sessionPreset = .medium }
        guard capture.canAddOutput(output) else { return false }
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [:]
        self.deliver = deliver
        output.setSampleBufferDelegate(self, queue: queue)
        capture.addOutput(output)
        capture.startRunning()
        return capture.isRunning
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) { deliver?(buffer) }
    }

    func stop() {
        deliver = nil
        output.setSampleBufferDelegate(nil, queue: nil)
        capture.stopRunning()
    }
}
