// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import WobblyCore
import CoreMedia
import CoreVideo
import QuartzCore
import ScreenCaptureKit

/// How far a window's shadow reaches past each edge, in points.
struct ShadowInsets: Equatable {
    var left: CGFloat = 0, top: CGFloat = 0, right: CGFloat = 0, bottom: CGFloat = 0

    func differs(from other: ShadowInsets) -> Bool {
        max(abs(left - other.left), abs(top - other.top), abs(right - other.right), abs(bottom - other.bottom)) > 2
    }
}

/// Immutable and backed by an IOSurface: safe to pass between tasks.
struct CapturedFrame: @unchecked Sendable {
    let windowID: CGWindowID
    /// The window plus its native shadow around it.
    let pixelBuffer: CVPixelBuffer
    /// Size of the window itself, without the shadow.
    let pointSize: CGSize
    /// Where the window sits in `pixelBuffer`, in pixels.
    let windowRect: CGRect
    let shadow: ShadowInsets
    let capturedAt: CFTimeInterval
}

@MainActor
final class Backdrop {
    let stream: LiveCapture
    let rect: CGRect
    let screen: CGRect
    private(set) var pixels: CVPixelBuffer?
    init(stream: LiveCapture, rect: CGRect, screen: CGRect) {
        self.stream = stream
        self.rect = rect
        self.screen = screen
    }
    func update() -> Bool {
        guard let next = stream.take() else { return false }
        pixels = next.pixelBuffer
        return true
    }
}


enum CaptureError: Error {
    case windowNotShareable
    case emptySample
}

/// Captures a single window with ScreenCaptureKit (`desktopIndependentWindow` filter),
/// so the overlay never captures itself or anything sitting on top of the window.
@MainActor
final class WindowCapture {
    static let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    private var content: SCShareableContent?
    private var refreshTask: Task<SCShareableContent?, Never>?

    /// Fetching the shareable content list takes tens of ms, so it is cached and refreshed ahead of time
    /// (at launch, on app activation, Space changes and new windows). It includes windows on every Space,
    /// so switching Spaces doesn't leave the cache without the windows the user is about to drag.
    @discardableResult
    func refreshContent() async -> SCShareableContent? {
        if let refreshTask { return await refreshTask.value }
        let task = Task<SCShareableContent?, Never> {
            try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        if let result { content = result }
        return result
    }

    /// The first capture in a process is much slower than the rest: take a tiny one at launch
    /// so the first drag doesn't pay for it.
    func warmUp() async {
        guard let window = await refreshContent()?.windows.first(where: {
            $0.isOnScreen && $0.windowLayer == 0 && $0.frame.width >= 1 && $0.frame.height >= 1
        }) else { return }
        let config = SCStreamConfiguration()
        config.width = 16
        config.height = 16
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        _ = try? await SCScreenshotManager.captureSampleBuffer(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
    }

    // Only during an actual gesture. Capture the region behind the native
    // window, excluding the window itself. Never persist these buffers.
    func backdrop(for info: WindowInfo) async throws -> [Backdrop] {
        if content == nil { await refreshContent() }
        guard let content, let target = content.windows.first(where: { $0.windowID == info.id })
        else { throw CaptureError.windowNotShareable }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        guard !own.isEmpty, target.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier
        else { throw CaptureError.windowNotShareable }
        var result: [Backdrop] = []
        let area = info.frame.insetBy(dx: -200, dy: -200).integral
        for display in content.displays {
            let screen = display.frame
            let rect = area.intersection(screen)
            guard !rect.isEmpty else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [target])
            let config = SCStreamConfiguration()
            config.sourceRect = rect.offsetBy(dx: -screen.minX, dy: -screen.minY)
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int((rect.width * scale).rounded())
            config.height = Int((rect.height * scale).rounded())
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.displayP3
            config.showsCursor = false
            try Task.checkCancellation()
            config.queueDepth = 4
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            let output = LiveOutput(id: info.id, size: rect.size,
                                    pixels: CGSize(width: config.width, height: config.height),
                                    scale: scale, shadow: false)
            let stream = try LiveCapture(filter: filter, config: config, output: output)
            result.append(Backdrop(stream: stream, rect: rect, screen: screen))
        }
        guard !result.isEmpty else { throw CaptureError.emptySample }
        let deadline = CACurrentMediaTime() + 0.15
        while result.contains(where: { $0.pixels == nil }) {
            for source in result where source.pixels == nil { _ = source.update() }
            if result.allSatisfy({ $0.pixels != nil }) { break }
            guard CACurrentMediaTime() < deadline else { throw CaptureError.emptySample }
            try await Task.sleep(for: .milliseconds(4))
        }
        return result
    }

    /// Room around the window for its shadow (an active window's reaches ~56 pt sideways and ~72 pt down).
    private static let shadowRoom: CGFloat = 100

    /// Captures the window with its native shadow, so the overlay's shadow is the real one and nothing
    /// changes when the real window takes over. Falls back to the bare window if it can't be located.
    private var bareWindow: (id: CGWindowID, size: CGSize, until: CFTimeInterval)?

    func capture(_ info: WindowInfo, shadow: Bool = true) async throws -> CapturedFrame {
        try Task.checkCancellation()
        var window = content?.windows.first { $0.windowID == info.id }
        if window == nil {
            window = await refreshContent()?.windows.first { $0.windowID == info.id }
        }
        guard let window else { throw CaptureError.windowNotShareable }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let windowPixels = CGSize(width: (info.frame.width * scale).rounded(), height: (info.frame.height * scale).rounded())
        let room = (Self.shadowRoom * scale).rounded()

        let skipShadow = bareWindow.map { $0.id == info.id && $0.size == windowPixels && CACurrentMediaTime() < $0.until } ?? false
        if shadow && !skipShadow {
            let sample = try await SCScreenshotManager.captureSampleBuffer(
                contentFilter: filter, configuration: configuration(width: windowPixels.width + 2 * room,
                                                                    height: windowPixels.height + 2 * room, shadow: true))
            try Task.checkCancellation()
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sample),
               let (windowRect, shadow) = await Self.snapshotGeometry(pixelBuffer, size: windowPixels, scale: scale) {
                return CapturedFrame(windowID: info.id, pixelBuffer: pixelBuffer, pointSize: info.frame.size,
                                     windowRect: windowRect, shadow: shadow, capturedAt: CACurrentMediaTime())
            }
            // Translucent windows otherwise pay for two screenshots on every grab.
            bareWindow = (info.id, windowPixels, CACurrentMediaTime() + 2)
        }
        try Task.checkCancellation()
        let bare = try await SCScreenshotManager.captureSampleBuffer(
            contentFilter: filter, configuration: configuration(width: windowPixels.width, height: windowPixels.height, shadow: false))
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(bare) else { throw CaptureError.emptySample }
        return CapturedFrame(windowID: info.id, pixelBuffer: pixelBuffer, pointSize: info.frame.size,
                             windowRect: CGRect(origin: .zero, size: windowPixels), shadow: ShadowInsets(),
                             capturedAt: CACurrentMediaTime())
    }

    func liveCapture(for frame: CapturedFrame, mode: CaptureMode) -> LiveCapture? {
        let width = CVPixelBufferGetWidth(frame.pixelBuffer)
        let height = CVPixelBufferGetHeight(frame.pixelBuffer)
        let system = ProcessInfo.processInfo
        guard let fps = mode.framesPerSecond(pixels: width * height, lowPower: system.isLowPowerModeEnabled,
                                             hot: system.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue),
              let window = content?.windows.first(where: { $0.windowID == frame.windowID }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let pixels = CGSize(width: (frame.pointSize.width * scale).rounded(),
                            height: (frame.pointSize.height * scale).rounded())
        guard abs(pixels.width - frame.windowRect.width) <= 2,
              abs(pixels.height - frame.windowRect.height) <= 2 else { return nil }
        let shadow = width > Int(pixels.width) || height > Int(pixels.height)
        let config = configuration(width: CGFloat(width), height: CGFloat(height), shadow: shadow)
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        config.queueDepth = 4
        config.capturesAudio = false
        let output = LiveOutput(id: frame.windowID, size: frame.pointSize, pixels: pixels, scale: scale, shadow: shadow)
        return try? LiveCapture(filter: filter, config: config, output: output)
    }

    private func configuration(width: CGFloat, height: CGFloat, shadow: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(1, Int(width))
        config.height = max(1, Int(height))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = !shadow
        // Unscaled, window and shadow land 1:1 in the top-left corner of the buffer.
        config.scalesToFit = false
        config.captureResolution = .best
        return config
    }

    /// Locking a GPU-backed surface can wait for the GPU. Keep that wait off the event tap.
    private nonisolated static func snapshotGeometry(_ buffer: CVPixelBuffer, size: CGSize, scale: CGFloat) async
        -> (CGRect, ShadowInsets)? {
        locateWindow(in: buffer, size: size, scale: scale)
    }

    /// Finds the window inside a capture that includes its shadow: the opaque run across the middle row and
    /// column, which must match the window size. The shadow is the non-transparent part around it.
    /// Returns nil for windows that aren't opaque there (translucent terminals, HUDs…).
    nonisolated static func locateWindow(in buffer: CVPixelBuffer, size: CGSize, scale: CGFloat) -> (CGRect, ShadowInsets)? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA, scale > 0,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { base[y * bytesPerRow + x * 4 + 3] }

        // The shadow is ~15-40 pt at the top and ~20-60 pt at the sides, so these always cross the window.
        let row = min(height - 1, Int(size.height / 2 + 30 * scale))
        let column = min(width - 1, Int(size.width / 2 + 40 * scale))
        let xs = 0..<width, ys = 0..<height
        guard let left = xs.first(where: { alpha($0, row) >= 250 }), let right = xs.last(where: { alpha($0, row) >= 250 }),
              let top = ys.first(where: { alpha(column, $0) >= 250 }), let bottom = ys.last(where: { alpha(column, $0) >= 250 }),
              abs(CGFloat(right - left + 1) - size.width) <= 2, abs(CGFloat(bottom - top + 1) - size.height) <= 2 else { return nil }

        let shadowLeft = xs.first { alpha($0, row) > 0 } ?? left
        let shadowRight = xs.last { alpha($0, row) > 0 } ?? right
        let shadowTop = ys.first { alpha(column, $0) > 0 } ?? top
        let shadowBottom = ys.last { alpha(column, $0) > 0 } ?? bottom
        let shadow = ShadowInsets(left: CGFloat(left - shadowLeft) / scale, top: CGFloat(top - shadowTop) / scale,
                                  right: CGFloat(shadowRight - right) / scale, bottom: CGFloat(shadowBottom - bottom) / scale)
        return (CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1), shadow)
    }
}

@MainActor
final class LiveCapture {
    private let stream: SCStream
    private let startup: Task<Bool, Never>
    private let output: LiveOutput
    private(set) var hasDeliveredFrame = false

    fileprivate init(filter: SCContentFilter, config: SCStreamConfiguration, output: LiveOutput) throws {
        self.output = output
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        self.stream = stream
        try stream.addStreamOutput(output, type: .screen,
                                   sampleHandlerQueue: DispatchQueue(label: "wobbly.live", qos: .userInitiated))
        startup = Task {
            guard !Task.isCancelled else { return false }
            do {
                try await stream.startCapture()
                return true
            } catch {
                return false // The initial snapshot remains usable.
            }
        }
    }

    func take() -> CapturedFrame? {
        guard let frame = output.frames.take() else { return nil }
        hasDeliveredFrame = true
        return frame
    }

    deinit {
        // A short drag can end before ScreenCaptureKit finishes starting.
        startup.cancel()
        Task { [startup, stream] in
            if await startup.value { try? await stream.stopCapture() }
        }
    }
}

private final class LiveOutput: NSObject, SCStreamOutput {
    let frames = LatestFrame<CapturedFrame>()
    let id: CGWindowID
    let size: CGSize
    let pixels: CGSize
    let scale: CGFloat
    let shadow: Bool

    init(id: CGWindowID, size: CGSize, pixels: CGSize, scale: CGFloat, shadow: Bool) {
        self.id = id
        self.size = size
        self.pixels = pixels
        self.scale = scale
        self.shadow = shadow
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return }

        let rect: CGRect
        let insets: ShadowInsets
        if shadow {
            guard let geometry = WindowCapture.locateWindow(in: buffer, size: pixels, scale: scale) else { return }
            (rect, insets) = geometry
        } else {
            guard CVPixelBufferGetWidth(buffer) == Int(pixels.width),
                  CVPixelBufferGetHeight(buffer) == Int(pixels.height) else { return }
            rect = CGRect(origin: .zero, size: pixels)
            insets = ShadowInsets()
        }
        frames.publish(CapturedFrame(windowID: id, pixelBuffer: buffer, pointSize: size,
                                     windowRect: rect, shadow: insets, capturedAt: CACurrentMediaTime()))
    }
}
