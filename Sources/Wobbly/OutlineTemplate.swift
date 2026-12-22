// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import QuartzCore

/// An immutable silhouette and native exterior only. Never retain the old
/// CapturedFrame, its appearance, its body colours or a source-buffer lease.
struct OutlineTemplate: @unchecked Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let pointSize: CGSize
    private let box: CGRect
    private let insets: ShadowInsets
    private let outline: CVPixelBuffer

    func matches(_ info: WindowInfo, shadow: Bool) -> Bool {
        info.id == windowID && info.pid == ownerPID && info.frame.size == pointSize &&
            shadow == (insets != ShadowInsets())
    }

    /// Requires a fresh, registered appearance. The template is never an
    /// independently renderable frame. No allocation or pixel lock at pickup.
    func compose(_ appearance: CVPixelBuffer, for info: WindowInfo, shadow: Bool) -> CapturedFrame? {
        guard !Task.isCancelled, matches(info, shadow: shadow), appearance !== outline,
              CVPixelBufferGetPixelFormatType(appearance) == kCVPixelFormatType_32BGRA,
              CGFloat(CVPixelBufferGetWidth(appearance)) == box.width,
              CGFloat(CVPixelBufferGetHeight(appearance)) == box.height else { return nil }
        return CapturedFrame(windowID: windowID, pixelBuffer: outline, pointSize: pointSize,
                             windowRect: box, shadow: insets, capturedAt: CACurrentMediaTime(),
                             appearance: appearance, recoveredPercent: 100, ownerPID: ownerPID,
                             isTemplate: true)
    }

    static func make(_ frame: CapturedFrame) async -> OutlineTemplate? {
        let source = frame.pixelBuffer
        let box = frame.windowRect, size = frame.pointSize, insets = frame.shadow
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard !Task.isCancelled, !frame.isTemplate, !frame.displayBound,
              let owner = frame.ownerPID, owner > 0, frame.windowID != 0,
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              let x = Int(exactly: box.origin.x), let y = Int(exactly: box.origin.y),
              let w = Int(exactly: box.size.width), let h = Int(exactly: box.size.height),
              w >= 4, h >= 4, w <= width, h <= height,
              x >= 0, x <= width - w, y >= 0, y <= height - h,
              size.width > 0, size.height > 0 else { return nil }
        let scale = box.width / size.width
        guard scale >= 1, scale <= 4, scale == box.height / size.height,
              let left = Int(exactly: insets.left * scale), let top = Int(exactly: insets.top * scale),
              let right = Int(exactly: insets.right * scale), let bottom = Int(exactly: insets.bottom * scale),
              left <= x, top <= y, right <= width - x - w, bottom <= height - y - h else { return nil }
        if insets == ShadowInsets() {
            guard width == w, height == h else { return nil }
        } else {
            guard min(left, top, right, bottom) > 0 else { return nil }
        }

        guard let buffer = makeBuffer(like: source),
              CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let src = CVPixelBufferGetBaseAddress(source)?.assumingMemoryBound(to: UInt8.self),
              let dest = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let srcStride = CVPixelBufferGetBytesPerRow(source), destStride = CVPixelBufferGetBytesPerRow(buffer)
        // Do not copy the full buffer and redact it afterwards. Only read
        // exterior strips, bounded by the measured shadow insets. Zero any
        // unused padding in the newly allocated surface as well.
        var blank = UInt32(0xff000000).littleEndian
        for row in 0..<height {
            if row % 64 == 0 && Task.isCancelled { return nil }
            let target = dest + row * destStride, original = src + row * srcStride
            memset(target, 0, destStride)
            guard row >= y - top, row < y + h + bottom else { continue }
            if row < y || row >= y + h {
                memcpy(target + (x - left) * 4, original + (x - left) * 4, (left + w + right) * 4)
            } else {
                if left > 0 { memcpy(target + (x - left) * 4, original + (x - left) * 4, left * 4) }
                memset_pattern4(target + x * 4, &blank, w * 4)
                if right > 0 { memcpy(target + (x + w) * 4, original + (x + w) * 4, right * 4) }
            }
        }

        // Restrict silhouette data to monotonically shrinking corner runs
        // connected to both outer edges. Stop at the first opaque pixel. No
        // body glyph, interior hole or translucent material can become RGB.
        let limit = min(Int((48 * scale).rounded(.up)), w / 2, h / 2)
        for (startX, dx) in [(x, 1), (x + w - 1, -1)] {
            for (startY, dy) in [(y, 1), (y + h - 1, -1)] {
                var bound = limit
                for j in 0...limit {
                    let row = startY + dy * j
                    var run = 0
                    while run <= bound {
                        let channel = 4 * (startX + dx * run) + 3
                        let alpha = src[row * srcStride + channel]
                        if alpha == 255 { break }
                        dest[row * destStride + channel] = alpha
                        run += 1
                    }
                    guard run <= bound, j < limit || run == 0 else { return nil }
                    if run == 0 { break }
                    bound = run
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        return OutlineTemplate(windowID: frame.windowID, ownerPID: owner, pointSize: size,
                               box: box, insets: insets, outline: buffer)
    }

    private static func makeBuffer(like source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let options: [String: Any] = [kCVPixelBufferMetalCompatibilityKey as String: true,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var result: CVPixelBuffer?
        if CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                               options as CFDictionary, &result) == kCVReturnSuccess { return result }
        // CPU-only synthetic inputs in the test sandbox may have no IOSurface
        // access. Never downgrade a captured IOSurface to a non-Metal outline.
        guard CVPixelBufferGetIOSurface(source) == nil else { return nil }
        result = nil
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil,
                                  &result) == kCVReturnSuccess else { return nil }
        return result
    }
}
