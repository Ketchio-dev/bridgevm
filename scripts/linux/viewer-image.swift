import CoreGraphics
import Darwin

/// A frame copied whole into one buffer, for a CGImage.
struct ViewerImageCopy: HvfFramebufferFrameDestination {
    private var buffer: UnsafeMutableRawPointer?
    private var frame: (width: Int, height: Int, stride: Int) = (0, 0, 0)

    mutating func copy(_ frame: HvfFramebufferFrame) -> Bool {
        let bytes = frame.height * frame.stride
        guard let buffer = malloc(bytes) else { return false }
        Darwin.memcpy(buffer, frame.pixels, bytes)
        (self.buffer, self.frame) = (buffer, (frame.width, frame.height, frame.stride))
        return true
    }

    mutating func discard() {
        free(buffer)
        buffer = nil
    }

    /// The copied frame; the image owns its pixels.
    func image() -> CGImage? {
        guard let buffer, let provider = CGDataProvider(dataInfo: buffer, data: buffer, size: frame.height * frame.stride,
            releaseData: { info, _, _ in free(info) }) else { return nil }
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: frame.stride, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
