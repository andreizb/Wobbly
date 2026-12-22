// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import WobblyCore

/// One native-resolution rectangle, in global top-left-origin display points.
struct BackdropSample: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let bounds: CGRect
}

/// A drag-scoped view of the desktop behind the stationary original window.
@MainActor
final class BackdropFeed {
    nonisolated static let maxShadowPadding: CGFloat = 100
    /// Default shadow padding when starting plate capture in parallel with the
    /// initial isolated window capture (before exact shadow insets are measured).
    nonisolated static let defaultShadowPadding = ShadowInsets(left: 100, top: 100, right: 100, bottom: 100)

    let bounds: CGRect
    private let stream: SCStream
    private let startup: Task<Bool, Never>
    private let output: BackdropOutput

    /// Compute pixel-aligned, display-local plate rectangles covering the
    /// stationary window and its shadow on every display it intersects.
    nonisolated static func plateBounds(for frame: CGRect, shadow: ShadowInsets = defaultShadowPadding,
                                        displays: [VisibleWindow.Display]) -> [(displayID: CGDirectDisplayID, bounds: CGRect)] {
        guard !frame.isNull, !frame.isInfinite, !frame.isEmpty else { return [] }
        let left = min(max(0, shadow.left), maxShadowPadding)
        let top = min(max(0, shadow.top), maxShadowPadding)
        let right = min(max(0, shadow.right), maxShadowPadding)
        let bottom = min(max(0, shadow.bottom), maxShadowPadding)
        let padded = CGRect(x: frame.minX - left, y: frame.minY - top,
                            width: frame.width + left + right, height: frame.height + top + bottom)
        let maxAllowed = frame.insetBy(dx: -maxShadowPadding, dy: -maxShadowPadding)
        var result: [(CGDirectDisplayID, CGRect)] = []
        for display in displays {
            guard display.id != 0, display.scale.isFinite, display.scale > 0 else { continue }
            let visibleWindow = frame.intersection(display.usable)
            guard !visibleWindow.isNull, !visibleWindow.isEmpty else { continue }
            let raw = padded.intersection(display.usable).intersection(display.frame).intersection(maxAllowed)
            guard !raw.isNull, !raw.isEmpty else { continue }
            let scale = display.scale
            let minBoundX = max(display.usable.minX, max(display.frame.minX, maxAllowed.minX))
            let minBoundY = max(display.usable.minY, max(display.frame.minY, maxAllowed.minY))
            let maxBoundX = min(display.usable.maxX, min(display.frame.maxX, maxAllowed.maxX))
            let maxBoundY = min(display.usable.maxY, min(display.frame.maxY, maxAllowed.maxY))

            let loX = ceil((minBoundX - display.frame.minX) * scale)
            let loY = ceil((minBoundY - display.frame.minY) * scale)
            let hiX = floor((maxBoundX - display.frame.minX) * scale)
            let hiY = floor((maxBoundY - display.frame.minY) * scale)
            guard hiX > loX, hiY > loY else { continue }

            let px0 = max(loX, floor((raw.minX - display.frame.minX) * scale))
            let py0 = max(loY, floor((raw.minY - display.frame.minY) * scale))
            let px1 = min(hiX, ceil((raw.maxX - display.frame.minX) * scale))
            let py1 = min(hiY, ceil((raw.maxY - display.frame.minY) * scale))
            guard px1 > px0, py1 > py0 else { continue }

            let aligned = CGRect(x: display.frame.minX + px0 / scale,
                                 y: display.frame.minY + py0 / scale,
                                 width: (px1 - px0) / scale,
                                 height: (py1 - py0) / scale)
            guard aligned.contains(visibleWindow) else { continue }
            result.append((display.id, aligned))
        }
        return result
    }

    static func currentDisplays() -> [VisibleWindow.Display] {
        NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let full = screen.cgFrame
            let top = full.minY + screen.safeAreaInsets.top
            let safe = CGRect(x: full.minX, y: top, width: full.width, height: max(0, full.maxY - top))
            return VisibleWindow.Display(id: id, frame: full, usable: screen.cgVisibleFrame.intersection(safe),
                                         scale: screen.backingScaleFactor)
        }
    }

    private struct Setup {
        let filter: SCContentFilter
        let config: SCStreamConfiguration
        let width: Int
        let height: Int
    }

    private static func makeSetup(content: SCShareableContent, window: SCWindow,
                                  info: WindowInfo, bounds: CGRect) -> Setup? {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard info.pid > 0, info.pid != pid, info.id != kCGNullWindowID,
              window.windowID == info.id, window.windowLayer == 0,
              window.owningApplication?.processID == info.pid,
              let own = content.applications.first(where: { $0.processID == pid }) ??
                  content.windows.first(where: { $0.owningApplication?.processID == pid })?.owningApplication,
              own.processID == pid,
              !bounds.isEmpty, !bounds.isInfinite, !info.frame.isEmpty,
              info.frame.insetBy(dx: -maxShadowPadding, dy: -maxShadowPadding).contains(bounds),
              CGPreflightScreenCaptureAccess() else { return nil }

        let screens = NSScreen.screens.filter { !$0.cgFrame.intersection(bounds).isEmpty }
        guard screens.count == 1, let screen = screens.first,
              let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
              id != 0, let display = content.displays.first(where: { $0.displayID == id }),
              display.frame == screen.cgFrame, display.frame.contains(bounds),
              screen.cgVisibleFrame.contains(bounds),
              bounds.minY >= display.frame.minY + screen.safeAreaInsets.top,
              !info.frame.intersection(bounds).isEmpty,
              bounds.contains(info.frame.intersection(screen.cgVisibleFrame)) else { return nil }

        // For an excludingApplications filter, an exception whose owner is
        // OUTSIDE the excluded apps is hidden. Excluding our process also
        // covers overlays created after this shareable-content snapshot.
        let filter = SCContentFilter(display: display, excludingApplications: [own], exceptingWindows: [window])
        if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        let scale = screen.backingScaleFactor
        let crop = bounds.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        guard scale > 0, CGFloat(filter.pointPixelScale) == scale,
              filter.contentRect.size == display.frame.size,
              Int(exactly: crop.minX * scale) != nil, Int(exactly: crop.minY * scale) != nil,
              let width = Int(exactly: crop.width * scale), width > 0,
              let height = Int(exactly: crop.height * scale), height > 0 else { return nil }

        let config = SCStreamConfiguration()
        config.sourceRect = crop
        config.width = width
        config.height = height
        config.captureResolution = .best
        config.scalesToFit = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 12)
        config.queueDepth = 4
        config.showsCursor = false
        config.capturesAudio = false
        config.shouldBeOpaque = false
        return Setup(filter: filter, config: config, width: width, height: height)
    }

    private struct PixelBox: @unchecked Sendable { let value: CVPixelBuffer }

    /// Fast one-shot initial plate capture so dragging responds immediately
    /// without waiting for SCStream startup. Live updates follow via BackdropFeed.
    static func captureInitial(content: SCShareableContent, window: SCWindow,
                               info: WindowInfo, bounds: CGRect) async -> BackdropSample? {
        guard !Task.isCancelled, let setup = makeSetup(content: content, window: window, info: info, bounds: bounds) else {
            return nil
        }
        setup.config.minimumFrameInterval = .zero
        guard let sample = try? await SCScreenshotManager.captureSampleBuffer(
                contentFilter: setup.filter, configuration: setup.config),
              !Task.isCancelled, let buffer = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetWidth(buffer) == setup.width,
              CVPixelBufferGetHeight(buffer) == setup.height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let boxed = PixelBox(value: buffer)
        let width = setup.width, height = setup.height
        let valid = await Task.detached(priority: .userInitiated) {
            Self.isFullyOpaque(boxed.value, width: width, height: height)
        }.value
        guard valid, !Task.isCancelled else { return nil }
        return BackdropSample(pixelBuffer: buffer, bounds: bounds)
    }

    init?(content: SCShareableContent, window: SCWindow, info: WindowInfo, bounds: CGRect) {
        guard let setup = Self.makeSetup(content: content, window: window, info: info, bounds: bounds) else { return nil }
        self.bounds = bounds
        let output = BackdropOutput(bounds: bounds, width: setup.width, height: setup.height)
        let stream = SCStream(filter: setup.filter, configuration: setup.config, delegate: nil)
        do {
            try stream.addStreamOutput(output, type: .screen,
                                       sampleHandlerQueue: DispatchQueue(label: "wobbly.backdrop", qos: .userInitiated))
        } catch { return nil }
        self.stream = stream
        self.output = output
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

    /// Check every alpha byte off the main thread. A transparent hole would
    /// expose the stationary original. Legitimate solid-white or solid-black
    /// windows behind the target remain fully opaque (alpha == 255) and valid.
    nonisolated static func isFullyOpaque(_ buffer: CVPixelBuffer, width: Int, height: Int) -> Bool {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard stride >= width * 4, let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        typealias Pixels = SIMD8<UInt32>
        var all = Pixels(repeating: .max)
        var tailAll = UInt32.max
        for y in 0..<height {
            let row = base.advanced(by: y * stride)
            var x = 0
            while x + 8 <= width {
                all &= row.loadUnaligned(fromByteOffset: x * 4, as: Pixels.self)
                x += 8
            }
            while x < width {
                tailAll &= row.loadUnaligned(fromByteOffset: x * 4, as: UInt32.self)
                x += 1
            }
        }
        for i in 0..<8 { tailAll &= all[i] }
        return tailAll >> 24 == 255
    }
}

private final class BackdropOutput: NSObject, SCStreamOutput {
    let frames = LatestFrame<BackdropSample>()
    let bounds: CGRect
    let width: Int
    let height: Int

    init(bounds: CGRect, width: Int, height: Int) {
        self.bounds = bounds
        self.width = width
        self.height = height
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, CMSampleBufferDataIsReady(sample),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int else { return }
        if status == SCFrameStatus.idle.rawValue { return }
        guard status == SCFrameStatus.complete.rawValue, let buffer = sample.imageBuffer,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              BackdropFeed.isFullyOpaque(buffer, width: width, height: height) else {
            _ = frames.take()
            return
        }
        frames.publish(BackdropSample(pixelBuffer: buffer, bounds: bounds))
    }
}
