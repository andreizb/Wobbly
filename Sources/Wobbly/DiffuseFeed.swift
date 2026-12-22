// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import WobblyCore

/// Backdrop blur scale calibrated per window from real on-screen pixels.
enum DiffuseBlur: Int, CaseIterable, Sendable {
    /// Fine ~2 pt/px + 3-tap blur for low-blur translucent windows.
    case crisp = 0
    /// Medium ~4 pt/px + 5-tap blur matching Terminal-style blur.
    case fine = 1
    /// Wide ~8 pt/px + 2x 5-tap blur matching frosted NSVisualEffectView.
    case wide = 2

    var pointsPerPixel: CGFloat {
        switch self {
        case .crisp: return 2
        case .fine: return 4
        case .wide: return 8
        }
    }

    func dimensions(for bounds: CGRect) -> (width: Int, height: Int) {
        let step = pointsPerPixel * 2
        let w = min(2048, max(2, Int((bounds.width / step).rounded(.up)) * 2))
        let h = min(2048, max(2, Int((bounds.height / step).rounded(.up)) * 2))
        return (w, h)
    }
}

/// A drag-scoped, low-resolution background. Only a blurred sample may
/// cross the output queue boundary. Its bounds stay in global CG points.
@MainActor
final class DiffuseFeed {
    let displayID: CGDirectDisplayID
    let bounds: CGRect
    let blur: DiffuseBlur
    private let stream: SCStream
    private let startup: Task<Bool, Never>
    private let output: DiffuseOutput

    private struct Setup {
        let displayID: CGDirectDisplayID
        let filter: SCContentFilter
        let config: SCStreamConfiguration
    }

    private static func makeSetup(content: SCShareableContent, info: WindowInfo, bounds: CGRect,
                                  blur: DiffuseBlur) -> Setup? {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard CGPreflightScreenCaptureAccess(), info.id != kCGNullWindowID,
              info.pid > 0, info.pid != pid, !bounds.isEmpty, !bounds.isInfinite,
              bounds.width >= 16, bounds.height >= 16,
              bounds.width <= 16384, bounds.height <= 16384,
              let screen = NSScreen.screens.first(where: { $0.cgVisibleFrame.contains(bounds) }),
              let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              displayID != 0, let display = content.displays.first(where: { $0.displayID == displayID }),
              display.frame == screen.cgFrame, display.frame.contains(bounds),
              let target = content.windows.first(where: { $0.windowID == info.id }),
              target.owningApplication?.processID == info.pid, target.windowLayer == 0,
              let own = content.applications.first(where: { $0.processID == pid }) ??
                  content.windows.first(where: { $0.owningApplication?.processID == pid })?.owningApplication,
              own.processID == pid else { return nil }

        // A window belonging to a non-excluded process is itself excluded
        // when listed as an exception. Never retry with a broader filter.
        let filter = SCContentFilter(display: display, excludingApplications: [own], exceptingWindows: [target])
        if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        let config = SCStreamConfiguration()
        config.sourceRect = bounds.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        // ScreenCaptureKit performs the reduction before the app sees any pixels.
        let dims = blur.dimensions(for: bounds)
        config.width = dims.width
        config.height = dims.height
        config.preservesAspectRatio = false
        config.scalesToFit = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: 12)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        config.showsCursor = false
        config.capturesAudio = false
        if #available(macOS 15.0, *) {
            config.showMouseClicks = false
            config.captureMicrophone = false
        }
        return Setup(displayID: displayID, filter: filter, config: config)
    }

    static func usableBounds(for screen: NSScreen) -> CGRect {
        let full = screen.cgFrame
        let top = full.minY + screen.safeAreaInsets.top
        let safe = CGRect(x: full.minX, y: top, width: full.width, height: max(0, full.maxY - top))
        return screen.cgVisibleFrame.intersection(safe)
    }

    private struct PixelBox: @unchecked Sendable { let value: CVPixelBuffer }

    /// Fast one-shot full-screen blurred backdrop so live glass has coverage
    /// across the whole display before SCStream delivers its first frame.
    static func captureInitial(content: SCShareableContent, info: WindowInfo, bounds: CGRect,
                               blur: DiffuseBlur = .fine) async -> BackdropSample? {
        guard !Task.isCancelled, let setup = makeSetup(content: content, info: info, bounds: bounds, blur: blur) else { return nil }
        setup.config.minimumFrameInterval = .zero
        guard let sample = try? await SCScreenshotManager.captureSampleBuffer(
                contentFilter: setup.filter, configuration: setup.config),
              !Task.isCancelled, let source = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetWidth(source) == setup.config.width,
              CVPixelBufferGetHeight(source) == setup.config.height else { return nil }
        let boxed = PixelBox(value: source)
        let blurred = await Task.detached(priority: .userInitiated) {
            Self.blur(boxed.value, style: blur).map { PixelBox(value: $0) }
        }.value
        guard let blurred, !Task.isCancelled else { return nil }
        return BackdropSample(pixelBuffer: blurred.value, bounds: bounds)
    }

    /// Derive a blurred backdrop straight from the initial plate(s) at the
    /// requested blur scale without issuing an extra ScreenCaptureKit screenshot.
    nonisolated static func fromPlates(_ plates: [BackdropSample], blur style: DiffuseBlur = .wide) -> BackdropSample? {
        guard !plates.isEmpty else { return nil }
        let union = plates.reduce(CGRect.null) { $0.union($1.bounds) }
        guard !union.isNull, !union.isEmpty, !union.isInfinite,
              union.width >= 16, union.height >= 16,
              union.width <= 16384, union.height <= 16384 else { return nil }
        let (w, h) = style.dimensions(for: union)
        var raw: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &raw) == kCVReturnSuccess,
              let downsampled = raw,
              CVPixelBufferLockBaseAddress(downsampled, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(downsampled, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(downsampled)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let dstStride = CVPixelBufferGetBytesPerRow(downsampled)
        memset(dstBase, 0, dstStride * h)

        for plate in plates {
            let src = plate.pixelBuffer
            guard CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { continue }
            defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
            guard let srcBase = CVPixelBufferGetBaseAddress(src)?.assumingMemoryBound(to: UInt8.self) else { continue }
            let sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src)
            let srcStride = CVPixelBufferGetBytesPerRow(src)
            guard sw > 0, sh > 0 else { continue }

            let b = plate.bounds
            let dx0 = max(0, Int(floor((b.minX - union.minX) / union.width * CGFloat(w))))
            let dy0 = max(0, Int(floor((b.minY - union.minY) / union.height * CGFloat(h))))
            let dx1 = min(w, Int(ceil((b.maxX - union.minX) / union.width * CGFloat(w))))
            let dy1 = min(h, Int(ceil((b.maxY - union.minY) / union.height * CGFloat(h))))
            guard dx1 > dx0, dy1 > dy0 else { continue }

            for y in dy0..<dy1 {
                let gy0 = union.minY + (CGFloat(y) / CGFloat(h)) * union.height
                let gy1 = union.minY + (CGFloat(y + 1) / CGFloat(h)) * union.height
                let sy0 = max(0, min(sh - 1, Int(((gy0 - b.minY) / b.height * CGFloat(sh)).rounded(.down))))
                let sy1 = max(sy0 + 1, min(sh, Int(((gy1 - b.minY) / b.height * CGFloat(sh)).rounded(.up))))
                let yStep = max(1, (sy1 - sy0) / 4)
                for x in dx0..<dx1 {
                    let gx0 = union.minX + (CGFloat(x) / CGFloat(w)) * union.width
                    let gx1 = union.minX + (CGFloat(x + 1) / CGFloat(w)) * union.width
                    let sx0 = max(0, min(sw - 1, Int(((gx0 - b.minX) / b.width * CGFloat(sw)).rounded(.down))))
                    let sx1 = max(sx0 + 1, min(sw, Int(((gx1 - b.minX) / b.width * CGFloat(sw)).rounded(.up))))
                    let xStep = max(1, (sx1 - sx0) / 4)
                    var sb = 0, sg = 0, sr = 0, sa = 0, count = 0
                    var sy = sy0
                    while sy < sy1 {
                        let row = srcBase + sy * srcStride
                        var sx = sx0
                        while sx < sx1 {
                            let i = sx * 4
                            sb += Int(row[i]); sg += Int(row[i + 1]); sr += Int(row[i + 2]); sa += Int(row[i + 3])
                            count += 1
                            sx += xStep
                        }
                        sy += yStep
                    }
                    guard count > 0 else { continue }
                    let dst = dstBase + y * dstStride + x * 4
                    dst[0] = UInt8(sb / count)
                    dst[1] = UInt8(sg / count)
                    dst[2] = UInt8(sr / count)
                    dst[3] = UInt8(sa / count)
                }
            }
        }
        guard let blurred = blur(downsampled, style: style) else { return nil }
        return BackdropSample(pixelBuffer: blurred, bounds: union)
    }

    init?(content: SCShareableContent, info: WindowInfo, bounds: CGRect, blur: DiffuseBlur = .fine) {
        guard let setup = Self.makeSetup(content: content, info: info, bounds: bounds, blur: blur) else { return nil }
        self.displayID = setup.displayID
        self.bounds = bounds
        self.blur = blur
        let sink = DiffuseOutput(bounds: bounds, width: setup.config.width, height: setup.config.height, blur: blur)
        let stream = SCStream(filter: setup.filter, configuration: setup.config, delegate: nil)
        do {
            try stream.addStreamOutput(sink, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "wobbly.diffuse", qos: .userInitiated))
        } catch { return nil }
        self.output = sink
        self.stream = stream
        startup = Task {
            guard !Task.isCancelled else { return false }
            do {
                try await stream.startCapture()
                return true
            } catch { return false }
        }
    }

    func take() -> BackdropSample? { output.frames.take() }

    deinit {
        startup.cancel()
        Task { [startup, stream] in
            if await startup.value { try? await stream.stopCapture() }
        }
    }

    /// Separable integer blur matching the calibrated window blur scale.
    nonisolated static func blur(_ source: CVPixelBuffer, style: DiffuseBlur = .wide) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard (1...2048).contains(w), (1...2048).contains(h),
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else { return nil }
        let options: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var result: CVPixelBuffer?
        if CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, options as CFDictionary,
                               &result) != kCVReturnSuccess {
            result = nil
            guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil,
                                      &result) == kCVReturnSuccess else { return nil }
        }
        guard let image = result else { return nil }

        typealias Sum = SIMD4<UInt16>
        typealias Pixel = SIMD4<UInt8>
        @inline(__always) func tent(_ a: Sum, _ b: Sum, _ c: Sum, _ d: Sum, _ e: Sum) -> Sum {
            let outer = a &+ e
            let inner = (b &+ d) &* 2
            return outer &+ inner &+ (c &* 3)
        }
        var current = [Pixel](repeating: .zero, count: w * h)
        do {
            guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(source) else { return nil }
            let pitch = CVPixelBufferGetBytesPerRow(source)
            for y in 0..<h {
                let row = base.advanced(by: y * pitch).assumingMemoryBound(to: Pixel.self)
                let dst = y * w
                for x in 0..<w { current[dst + x] = row[x] }
            }
        }
        var horizontal = [Sum](repeating: .zero, count: w * h)
        if style == .crisp {
            // Separable [1 2 1] (sums to 16) for crisp low-blur windows.
            for y in 0..<h {
                let off = y * w
                var a = Sum(truncatingIfNeeded: current[off])
                var b = a
                for x in 0..<w {
                    let c = Sum(truncatingIfNeeded: current[off + min(x + 1, w - 1)])
                    horizontal[off + x] = a &+ (b &* 2) &+ c
                    (a, b) = (b, c)
                }
            }
            for y in 0..<h {
                let a = max(y - 1, 0) * w, b = y * w, c = min(y + 1, h - 1) * w
                let off = y * w
                for x in 0..<w {
                    let sum = horizontal[a + x] &+ (horizontal[b + x] &* 2) &+ horizontal[c + x]
                    current[off + x] = Pixel(truncatingIfNeeded: (sum &+ 8) &>> 4)
                }
            }
        } else {
            // One pass (.fine, 4 pt/px) matches Terminal-style blur; two passes
            // (.wide, 8 pt/px) match macOS NSVisualEffectView frosted glass.
            let passes = style == .wide ? 2 : 1
            for _ in 0..<passes {
                for y in 0..<h {
                    let off = y * w
                    var a = Sum(truncatingIfNeeded: current[off])
                    var b = a, c = a, d = Sum(truncatingIfNeeded: current[off + min(1, w - 1)])
                    for x in 0..<w {
                        let e = Sum(truncatingIfNeeded: current[off + min(x + 2, w - 1)])
                        horizontal[off + x] = tent(a, b, c, d, e)
                        (a, b, c, d) = (b, c, d, e)
                    }
                }
                for y in 0..<h {
                    let a = max(y - 2, 0) * w, b = max(y - 1, 0) * w, c = y * w
                    let d = min(y + 1, h - 1) * w, e = min(y + 2, h - 1) * w
                    let off = y * w
                    for x in 0..<w {
                        let sum = tent(horizontal[a + x], horizontal[b + x], horizontal[c + x],
                                       horizontal[d + x], horizontal[e + x])
                        current[off + x] = Pixel(truncatingIfNeeded: (sum &+ 40) / 81)
                    }
                }
            }
        }
        guard CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let dest = CVPixelBufferGetBaseAddress(image) else { return nil }
        let pitch = CVPixelBufferGetBytesPerRow(image)
        for y in 0..<h {
            let row = dest.advanced(by: y * pitch).assumingMemoryBound(to: Pixel.self)
            let off = y * w
            for x in 0..<w { row[x] = current[off + x] }
        }
        return image
    }
}

private final class DiffuseOutput: NSObject, SCStreamOutput {
    let frames = LatestFrame<BackdropSample>()
    private let bounds: CGRect
    private let width: Int
    private let height: Int
    private let blur: DiffuseBlur

    init(bounds: CGRect, width: Int, height: Int, blur: DiffuseBlur) {
        self.bounds = bounds
        self.width = width
        self.height = height
        self.blur = blur
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let source = sample.imageBuffer,
              CVPixelBufferGetWidth(source) == width, CVPixelBufferGetHeight(source) == height,
              let blurred = DiffuseFeed.blur(source, style: blur) else { return }
        frames.publish(BackdropSample(pixelBuffer: blurred, bounds: bounds))
    }
}
