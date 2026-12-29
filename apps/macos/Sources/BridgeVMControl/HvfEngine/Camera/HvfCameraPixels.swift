import CoreVideo
import Foundation
import VideoToolbox

/// Windows expects one packed YUY2 buffer, even when the Mac camera supplies
/// planar pixels, padded rows or a widescreen picture.
final class HvfCameraPixels {
    static let width = 640, height = 480, row = width * 2, bytes = row * height
    private let transfer: VTPixelTransferSession
    private let output: CVPixelBuffer

    init?() {
        var session: VTPixelTransferSession?, buffer: CVPixelBuffer?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
              let session,
              VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode,
                                   value: kVTScalingMode_Letterbox) == noErr,
              CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_422YpCbCr8_yuvs,
                                  nil, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        transfer = session
        output = buffer
    }

    func write(_ source: CVPixelBuffer, to frame: inout Data) -> Bool {
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: output) == noErr,
              CVPixelBufferLockBaseAddress(output, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(output) else { return false }
        let pitch = CVPixelBufferGetBytesPerRow(output)
        frame.count = Self.bytes
        frame.withUnsafeMutableBytes { dst in
            if pitch == Self.row {
                dst.copyMemory(from: UnsafeRawBufferPointer(start: pixels, count: Self.bytes))
            } else {
                for y in 0..<Self.height {
                    memcpy(dst.baseAddress! + y * Self.row, pixels + y * pitch, Self.row)
                }
            }
        }
        return true
    }
}
