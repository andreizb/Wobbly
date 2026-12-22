// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import Foundation

/// VisibleWindow verifies ownership, occlusion and screen registration around
/// pickup. This conversion only accepts its exact, full-resolution body image.
/// The isolated surface remains authoritative for alpha, exterior rim and shadow.
enum GlassMap {
    static func calibrated(_ frame: CapturedFrame, reference: CGImage) async -> CapturedFrame {
        let box = frame.windowRect
        let source = frame.pixelBuffer
        let size = frame.pointSize
        guard !Task.isCancelled, !reference.isMask, reference.colorSpace != nil,
              box.size.width == CGFloat(reference.width), box.size.height == CGFloat(reference.height),
              box.minX >= 0, box.minY >= 0, box.origin.x.rounded() == box.origin.x,
              box.origin.y.rounded() == box.origin.y,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              box.width / size.width == box.height / size.height,
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              box.maxX <= CGFloat(CVPixelBufferGetWidth(source)),
              box.maxY <= CGFloat(CVPixelBufferGetHeight(source)),
              let appearance = converted(reference), !Task.isCancelled else { return frame }

        return CapturedFrame(windowID: frame.windowID, pixelBuffer: source, pointSize: size,
                             windowRect: box, shadow: frame.shadow, capturedAt: frame.capturedAt,
                             translucentPercent: frame.translucentPercent, displayBound: frame.displayBound,
                             appearance: appearance, recoveredPercent: 100, ownerPID: frame.ownerPID)
    }

    static func registered(_ frame: CapturedFrame, with image: CVPixelBuffer) -> CapturedFrame {
        let box = frame.windowRect
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              box.width == CGFloat(CVPixelBufferGetWidth(image)),
              box.height == CGFloat(CVPixelBufferGetHeight(image)),
              box.minX >= 0, box.minY >= 0,
              box.maxX <= CGFloat(CVPixelBufferGetWidth(frame.pixelBuffer)),
              box.maxY <= CGFloat(CVPixelBufferGetHeight(frame.pixelBuffer)) else { return frame }
        return CapturedFrame(windowID: frame.windowID, pixelBuffer: frame.pixelBuffer, pointSize: frame.pointSize,
                             windowRect: box, shadow: frame.shadow, capturedAt: frame.capturedAt,
                             translucentPercent: frame.translucentPercent, displayBound: frame.displayBound,
                             appearance: image, recoveredPercent: 100, ownerPID: frame.ownerPID)
    }

    static func converted(_ image: CGImage) -> CVPixelBuffer? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let options: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var result: CVPixelBuffer?
        if CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                               options as CFDictionary, &result) != kCVReturnSuccess {
            // The renderer can upload a CPU-backed texture when IOSurface is unavailable.
            result = nil
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil,
                                      &result) == kCVReturnSuccess else { return nil }
        }
        guard !Task.isCancelled, let buffer = result,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let address = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: address, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: space, bitmapInfo: format) else { return nil }
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        // The unmodified bitmap CTM maps the first CGImage scanline to memory
        // row zero. Metal samples it at v=0, just like the isolated capture.
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.flush()
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        return buffer
    }
}
