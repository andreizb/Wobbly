// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import WobblyCore
import CoreMedia
import CoreVideo
import QuartzCore
import ScreenCaptureKit

/// How far a window's shadow reaches past each edge, in points.
struct ShadowInsets: Equatable, Sendable {
    var left: CGFloat = 0, top: CGFloat = 0, right: CGFloat = 0, bottom: CGFloat = 0

    func differs(from other: ShadowInsets) -> Bool {
        max(abs(left - other.left), abs(top - other.top), abs(right - other.right), abs(bottom - other.bottom)) > 2
    }
}

/// Immutable and backed by an IOSurface: safe to pass between tasks.
struct CapturedFrame: @unchecked Sendable {
    let windowID: CGWindowID
    /// Keep a live stream tied to the process that supplied its initial still.
    let ownerPID: pid_t?
    let isTemplate: Bool
    /// The window plus its native shadow around it.
    let pixelBuffer: CVPixelBuffer
    /// Size of the window itself, without the shadow.
    let pointSize: CGSize
    /// Where the window sits in `pixelBuffer`, in pixels.
    let windowRect: CGRect
    let shadow: ShadowInsets
    let capturedAt: CFTimeInterval
    /// Share of interior samples with 0 < alpha < 255, or -1 if unmeasured.
    let translucentPercent: Double
    let displayBound: Bool
    let appearance: CVPixelBuffer?
    let recoveredPercent: Double

    init(windowID: CGWindowID, pixelBuffer: CVPixelBuffer, pointSize: CGSize,
         windowRect: CGRect, shadow: ShadowInsets, capturedAt: CFTimeInterval,
         translucentPercent: Double = -1, displayBound: Bool = false,
         appearance: CVPixelBuffer? = nil, recoveredPercent: Double = 0, ownerPID: pid_t? = nil, isTemplate: Bool = false) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.isTemplate = isTemplate
        self.pixelBuffer = pixelBuffer
        self.pointSize = pointSize
        self.windowRect = windowRect
        self.shadow = shadow
        self.capturedAt = capturedAt
        self.translucentPercent = translucentPercent
        self.displayBound = displayBound
        self.appearance = appearance
        self.recoveredPercent = recoveredPercent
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
    // SCStreamConfiguration.backgroundColor is unretained.
    private static let transparent = CGColor(gray: 0, alpha: 0)

    private(set) var content: SCShareableContent?
    private var windows: [CGWindowID: SCWindow] = [:]

    private func verifiedWindow(_ id: CGWindowID, pid: pid_t) -> SCWindow? {
        guard let window = windows[id], window.owningApplication?.processID == pid else { return nil }
        return window
    }

    private struct GlassCacheKey: Hashable {
        let id: CGWindowID
        let pid: pid_t
        let width: Int
        let height: Int

        init(_ info: WindowInfo) {
            id = info.id
            pid = info.pid
            width = Int((info.frame.width * 2).rounded())
            height = Int((info.frame.height * 2).rounded())
        }
    }

    private var lastOutline: (template: OutlineTemplate, expires: CFTimeInterval)?
    private var outlineRevision = 0
    private var preparation: Task<Void, Never>?
    private var glassCache: [GlassCacheKey: (fit: GlassFit, updatedAt: CFTimeInterval)] = [:]

    func cachedGlass(for info: WindowInfo) -> GlassFit? {
        let now = CACurrentMediaTime()
        glassCache = glassCache.filter { now - $0.value.updatedAt <= 120 }
        return glassCache[GlassCacheKey(info)]?.fit
    }

    func storeGlass(_ fit: GlassFit, for info: WindowInfo) {
        let now = CACurrentMediaTime()
        let key = GlassCacheKey(info)
        glassCache = glassCache.filter { $0.key.id != info.id && now - $0.value.updatedAt <= 120 }
        glassCache[key] = (fit, now)
        while glassCache.count > 8, let oldest = glassCache.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key {
            glassCache.removeValue(forKey: oldest)
        }
    }

    func evictGlass(for info: WindowInfo) {
        glassCache = glassCache.filter { $0.key.id != info.id }
    }

    func clearGlassCache() {
        glassCache.removeAll()
    }

    func display(for info: WindowInfo) -> SCDisplay? {
        content?.displays.first { $0.frame.contains(info.frame) }
    }

    func backdrop(for info: WindowInfo, bounds: CGRect) -> BackdropFeed? {
        guard let content, let window = verifiedWindow(info.id, pid: info.pid) else { return nil }
        return BackdropFeed(content: content, window: window, info: info, bounds: bounds)
    }

    func hasOwnApplication() -> Bool {
        guard let content else { return false }
        let pid = ProcessInfo.processInfo.processIdentifier
        return content.applications.contains(where: { $0.processID == pid }) ||
            content.windows.contains(where: { $0.owningApplication?.processID == pid })
    }

    func hasWindows(_ ids: Set<CGWindowID>) -> Bool {
        guard !ids.isEmpty else { return true }
        guard let content else { return false }
        let known = Set(content.windows.map(\.windowID))
        return ids.isSubset(of: known)
    }

    func ensureContent(for info: WindowInfo, overlayIDs: Set<CGWindowID> = []) async -> Bool {
        if verifiedWindow(info.id, pid: info.pid) != nil && hasOwnApplication() && hasWindows(overlayIDs) {
            return true
        }
        await refreshContent()
        return verifiedWindow(info.id, pid: info.pid) != nil && hasOwnApplication() && hasWindows(overlayIDs)
    }

    func capturePlates(for info: WindowInfo, shadow: ShadowInsets = BackdropFeed.defaultShadowPadding,
                       overlayIDs: Set<CGWindowID> = []) async -> [BackdropSample] {
        guard !Task.isCancelled, await ensureContent(for: info, overlayIDs: overlayIDs),
              let content, let window = verifiedWindow(info.id, pid: info.pid) else { return [] }
        let targets = BackdropFeed.plateBounds(for: info.frame, shadow: shadow, displays: BackdropFeed.currentDisplays())
        guard !targets.isEmpty else { return [] }
        var samples: [BackdropSample] = []
        samples.reserveCapacity(targets.count)
        for target in targets {
            guard !Task.isCancelled,
                  let sample = await BackdropFeed.captureInitial(content: content, window: window,
                                                                 info: info, bounds: target.bounds) else { return [] }
            samples.append(sample)
        }
        return samples
    }

    func backdropFeeds(for info: WindowInfo, bounds: [CGRect]) -> [BackdropFeed] {
        guard let content, let window = verifiedWindow(info.id, pid: info.pid) else { return [] }
        return bounds.compactMap { BackdropFeed(content: content, window: window, info: info, bounds: $0) }
    }

    func diffuse(for info: WindowInfo, bounds: CGRect, blur: DiffuseBlur = .fine) -> DiffuseFeed? {
        guard let content else { return nil }
        return DiffuseFeed(content: content, info: info, bounds: bounds, blur: blur)
    }

    func captureDiffuse(for info: WindowInfo, bounds: CGRect, blur: DiffuseBlur = .fine) async -> BackdropSample? {
        guard !Task.isCancelled, let content else { return nil }
        return await DiffuseFeed.captureInitial(content: content, info: info, bounds: bounds, blur: blur)
    }

    func outline(for info: WindowInfo, shadow: Bool) -> OutlineTemplate? {
        guard let lastOutline, lastOutline.expires > CACurrentMediaTime(),
              lastOutline.template.matches(info, shadow: shadow), canReference(info) else { return nil }
        return lastOutline.template
    }

    // Only the native shadow and silhouette may survive a drag. Neither
    // window RGB nor the visible-reference buffer is kept in this cache.
    func prepareOutline(from frame: CapturedFrame) {
        guard !frame.isTemplate, frame.appearance == nil, frame.ownerPID != nil,
              frame.shadow != ShadowInsets() else { return }
        preparation?.cancel()
        outlineRevision &+= 1
        lastOutline = nil
        let revision = outlineRevision
        preparation = Task { [weak self] in
            let template = await OutlineTemplate.make(frame)
            guard let self, self.outlineRevision == revision else { return }
            self.preparation = nil
            guard let template, !Task.isCancelled else { return }
            self.lastOutline = (template, CACurrentMediaTime() + 4)
            DispatchQueue.main.asyncAfter(deadline: .now()+4) { [weak self] in
                guard let self, self.outlineRevision == revision else { return }
                self.lastOutline = nil
            }
        }
    }

    func canReference(_ info: WindowInfo) -> Bool {
        verifiedWindow(info.id, pid: info.pid) != nil
    }

    /// Cached preflight only. The caller still checks current visibility before sampling.
    func canReferenceIfActive(_ info: WindowInfo) -> Bool {
        guard let window = verifiedWindow(info.id, pid: info.pid) else { return false }
        return window.isOnScreen && window.windowLayer == 0
    }

    private var refreshTask: Task<SCShareableContent?, Never>?

    /// Fetching the shareable content list takes tens of ms, so it is cached and refreshed ahead of time
    /// (at launch, on app activation, Space changes and new windows). It includes windows on every Space,
    /// so switching Spaces doesn't leave the cache without the windows the user is about to drag.
    @discardableResult
    func refreshContent() async -> SCShareableContent? {
        if let refreshTask { return await refreshTask.value }
        let task = Task<SCShareableContent?, Never> { [weak self] in
            // Include desktop windows so display-level live capture can exclude
            // every other window (including wallpaper) without triggering macOS's
            // single-window sharing indicator over the window's traffic lights.
            guard let result = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                else { return nil }
            // Publish the index before waking any callers sharing this refresh.
            var index: [CGWindowID: SCWindow] = [:]
            for window in result.windows { index[window.windowID] = window }
            self?.content = result
            self?.windows = index
            return result
        }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        return result
    }

    /// The first capture in a process is much slower than the rest: take a tiny one at launch
    /// so the first drag doesn't pay for it. Also ensure our own process is visible in the cache.
    func warmUp() async {
        guard let window = await refreshContent()?.windows.first(where: {
            $0.isOnScreen && $0.windowLayer == 0 && $0.frame.width >= 1 && $0.frame.height >= 1
        }) else { return }
        let config = configuration(width: 16, height: 16, shadow: false)
        config.scalesToFit = true
        _ = try? await SCScreenshotManager.captureSampleBuffer(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        if !hasOwnApplication() {
            try? await Task.sleep(nanoseconds: 120_000_000)
            await refreshContent()
        }
    }

    /// Room around the window for its shadow (an active window's reaches ~56 pt sideways and ~72 pt down).
    private static let shadowRoom: CGFloat = 100

    func capture(_ info: WindowInfo, shadow: Bool = true, overlayIDs: Set<CGWindowID> = []) async throws -> CapturedFrame {
        try Task.checkCancellation()
        if verifiedWindow(info.id, pid: info.pid) == nil || !hasWindows(overlayIDs) {
            await refreshContent()
            try Task.checkCancellation()
        }
        guard let window = verifiedWindow(info.id, pid: info.pid) else { throw CaptureError.windowNotShareable }

        // Prefer the exact same display-exclude compositor path as LiveCapture
        // whenever the window has full shadow room inside a single display, so
        // pickup RGB and native rim match live frames with zero brightness shift.
        if shadow, let content, hasWindows(overlayIDs),
           let display = content.displays.first(where: { d in
               d.frame.contains(info.frame) &&
               info.frame.minX - d.frame.minX >= 64 && d.frame.maxX - info.frame.maxX >= 64 &&
               info.frame.minY - d.frame.minY >= 32 && d.frame.maxY - info.frame.maxY >= 80
           }) {
            let excluded = content.windows.filter { $0.windowID != window.windowID }
            let dispFilter = SCContentFilter(display: display, excludingWindows: excluded)
            if #available(macOS 14.2, *) { dispFilter.includeMenuBar = false }
            let scale = CGFloat(dispFilter.pointPixelScale)
            let crop = info.frame.insetBy(dx: -Self.shadowRoom, dy: -Self.shadowRoom).intersection(display.frame)
            let sr = crop.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            let winPixels = CGSize(width: (info.frame.width * scale).rounded(),
                                   height: (info.frame.height * scale).rounded())
            if scale.isFinite, scale > 0,
               Int(exactly: sr.minX * scale) != nil, Int(exactly: sr.minY * scale) != nil,
               let cw = Int(exactly: sr.width * scale), let ch = Int(exactly: sr.height * scale),
               cw >= Int(winPixels.width), ch >= Int(winPixels.height) {
                let config = configuration(width: CGFloat(cw), height: CGFloat(ch), shadow: true)
                config.sourceRect = sr
                config.ignoreShadowsDisplay = false
                config.ignoreGlobalClipDisplay = false
                if let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: dispFilter, configuration: config) {
                    try Task.checkCancellation()
                    let hint = CGPoint(x: ((info.frame.minX - crop.minX) * scale).rounded(),
                                       y: ((info.frame.minY - crop.minY) * scale).rounded())
                    if let pixelBuffer = CMSampleBufferGetImageBuffer(sample),
                       let (rect, insets, percent) = await Self.snapshotGeometry(pixelBuffer, size: winPixels, scale: scale, hint: hint) {
                        try Task.checkCancellation()
                        return CapturedFrame(windowID: info.id, pixelBuffer: pixelBuffer, pointSize: info.frame.size,
                                             windowRect: rect, shadow: insets, capturedAt: CACurrentMediaTime(),
                                             translucentPercent: percent, ownerPID: info.pid)
                    }
                }
            }
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let windowPixels = CGSize(width: (info.frame.width * scale).rounded(), height: (info.frame.height * scale).rounded())
        guard shadow else {
            return try await captureBare(info, filter: filter, size: windowPixels, scale: scale)
        }

        // A second snapshot contends with a valid padded capture. Request
        // a bare surface only if this shot fails or cannot be registered.
        let room = (Self.shadowRoom * scale).rounded()
        let config = configuration(width: windowPixels.width + 2 * room, height: windowPixels.height + 2 * room, shadow: true)
        let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        if let sample, let pixelBuffer = CMSampleBufferGetImageBuffer(sample),
           let (rect, insets, percent) = await Self.snapshotGeometry(pixelBuffer, size: windowPixels, scale: scale,
                    hint: Self.frameHint(sample, size: windowPixels, scale: scale)) {
            try Task.checkCancellation()
            return CapturedFrame(windowID: info.id, pixelBuffer: pixelBuffer, pointSize: info.frame.size,
                                 windowRect: rect, shadow: insets, capturedAt: CACurrentMediaTime(),
                                 translucentPercent: percent, ownerPID: info.pid)
        }
        try Task.checkCancellation()
        guard verifiedWindow(info.id, pid: info.pid) != nil else { throw CaptureError.windowNotShareable }
        return try await captureBare(info, filter: filter, size: windowPixels, scale: scale)
    }

    /// This last resort is independent of the window's position on the desktop.
    /// A bare surface can retain its own edge pixels, but not an external shadow.
    private func captureBare(_ info: WindowInfo, filter: SCContentFilter, size: CGSize, scale: CGFloat) async throws
        -> CapturedFrame {
        try Task.checkCancellation()
        let bare = try await SCScreenshotManager.captureSampleBuffer(
            contentFilter: filter, configuration: configuration(width: size.width, height: size.height, shadow: false))
        try Task.checkCancellation()
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(bare),
              CVPixelBufferGetWidth(pixelBuffer) == Int(size.width),
              CVPixelBufferGetHeight(pixelBuffer) == Int(size.height),
              let percent = await Self.validSnapshot(pixelBuffer, scale: scale) else { throw CaptureError.emptySample }
        try Task.checkCancellation()
        return CapturedFrame(windowID: info.id, pixelBuffer: pixelBuffer, pointSize: info.frame.size,
                             windowRect: CGRect(origin: .zero, size: size), shadow: ShadowInsets(),
                             capturedAt: CACurrentMediaTime(), translucentPercent: percent, ownerPID: info.pid)
    }

    /// With the pointer still down, try a second, window-only compositing
    /// path if the independent capture has no useful interior alpha. Discard
    /// it if it arrives after pickup or the original alignment changed.
    func transparentAlternative(_ info: WindowInfo, original: CapturedFrame) async -> CapturedFrame? {
        guard original.translucentPercent >= 0, original.translucentPercent < 1,
              !Task.isCancelled,
              let display = content?.displays.first(where: { $0.frame.contains(info.frame) }),
              original.windowID == info.id, original.ownerPID == info.pid,
              let window = verifiedWindow(info.id, pid: info.pid),
              WindowLocator.frame(of: info.id) == info.frame else { return nil }
        // An include list, never a screen grab. No desktop, other windows, Dock or menu.
        let filter = SCContentFilter(display: display, including: [window])
        if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        let scale = CGFloat(filter.pointPixelScale)
        let crop = info.frame.insetBy(dx: -84, dy: -84).intersection(display.frame)
        let dimensions = CGSize(width: (info.frame.width * scale).rounded(),
                                height: (info.frame.height * scale).rounded())
        guard scale >= 1, dimensions == original.windowRect.size,
              crop.width > info.frame.width, crop.height > info.frame.height else { return nil }
        let config = configuration(width: crop.width * scale, height: crop.height * scale, shadow: true)
        config.sourceRect = crop.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        config.ignoreShadowsDisplay = false
        config.ignoreGlobalClipDisplay = false
        guard let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config),
              !Task.isCancelled, let buffer = CMSampleBufferGetImageBuffer(sample),
              let (rect, insets, percent) = await Self.snapshotGeometry(buffer, size: dimensions, scale: scale),
              !Task.isCancelled, WindowLocator.frame(of: info.id) == info.frame,
              Self.improvesAlpha(original: original.translucentPercent, alternative: percent, rect: rect,
                                 expected: CGRect(x: (info.frame.minX - crop.minX) * scale,
                                                  y: (info.frame.minY - crop.minY) * scale, width: dimensions.width,
                                                  height: dimensions.height)) else { return nil }
        return CapturedFrame(windowID: info.id, pixelBuffer: buffer, pointSize: info.frame.size,
                             windowRect: rect, shadow: insets, capturedAt: CACurrentMediaTime(),
                             translucentPercent: percent, displayBound: true, ownerPID: info.pid)
    }

    nonisolated static func improvesAlpha(original: Double, alternative: Double,
                                         rect: CGRect, expected: CGRect) -> Bool {
        original >= 0 && original < 1 && alternative >= original + 1 && alternative <= 100 &&
        !rect.isEmpty && rect.size == expected.size &&
        abs(rect.minX - expected.minX) <= 1 && abs(rect.minY - expected.minY) <= 1
    }

    func liveCapture(for info: WindowInfo, frame: CapturedFrame, mode: CaptureMode,
                     overlayIDs: Set<CGWindowID>) -> LiveCapture? {
        guard let content, let pid = frame.ownerPID, pid == info.pid, frame.windowID == info.id,
              let window = verifiedWindow(info.id, pid: pid),
              let display = content.displays.first(where: { $0.frame.contains(info.frame) }),
              hasWindows(overlayIDs) else { return nil }
        // Exclude every window except the target (including wallpaper and our
        // own overlays) on a display filter. This delivers the same 1:1 Retina
        // isolated pixels and rounded-corner alpha as desktopIndependentWindow
        // without causing macOS to draw its window-sharing pill over the traffic lights.
        let excluded = content.windows.filter { $0.windowID != window.windowID }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        let scale = CGFloat(filter.pointPixelScale)
        let sourceRect = info.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        guard scale.isFinite, scale > 0,
              Int(exactly: sourceRect.minX * scale) != nil,
              Int(exactly: sourceRect.minY * scale) != nil,
              let pw = Int(exactly: sourceRect.width * scale),
              let ph = Int(exactly: sourceRect.height * scale),
              pw >= 8, ph >= 8,
              abs(CGFloat(pw) - frame.windowRect.width) <= 2,
              abs(CGFloat(ph) - frame.windowRect.height) <= 2 else { return nil }
        let pixels = CGSize(width: pw, height: ph)
        let system = ProcessInfo.processInfo
        guard let fps = mode.framesPerSecond(pixels: pw * ph,
                                             lowPower: system.isLowPowerModeEnabled,
                                             hot: system.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue)
        else { return nil }
        let config = configuration(width: pixels.width, height: pixels.height, shadow: false)
        config.sourceRect = sourceRect
        // Keep ignoreShadowsDisplay = false so macOS preserves the native 1pt
        // light-gray specular inner border rim along all four edges and corners.
        config.ignoreShadowsDisplay = false
        config.ignoreGlobalClipDisplay = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        config.queueDepth = 4
        config.capturesAudio = false
        let output = LiveOutput(id: info.id, pid: pid, size: frame.pointSize, pixels: pixels, scale: scale, shadow: false)
        return try? LiveCapture(filter: filter, config: config, output: output)
    }

    private func configuration(width: CGFloat, height: CGFloat, shadow: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(1, Int(width))
        config.height = max(1, Int(height))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.displayP3
        config.showsCursor = false
        config.shouldBeOpaque = false
        config.backgroundColor = Self.transparent
        config.ignoreGlobalClipSingleWindow = true
        config.ignoreShadowsSingleWindow = !shadow
        // Unscaled, window and shadow land 1:1 in the top-left corner of the buffer.
        config.scalesToFit = false
        config.captureResolution = .best
        return config
    }

    /// The attachment describes points on the captured surface, not the
    /// location of the window on the desktop. Ignore padded or scaled rects.
    nonisolated static func frameHint(_ sample: CMSampleBuffer, size: CGSize, scale: CGFloat) -> CGPoint? {
        guard let first = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first else { return nil }
        for key in [SCStreamFrameInfo.boundingRect, .contentRect] {
            guard let raw = first[key] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: raw as CFDictionary),
                  (rect.width * scale).rounded() == size.width, (rect.height * scale).rounded() == size.height else { continue }
            return CGPoint(x: (rect.minX * scale).rounded(), y: (rect.minY * scale).rounded())
        }
        return nil
    }

    /// Locking a GPU-backed surface can wait for the GPU. Keep that wait off the event tap.
    private nonisolated static func snapshotGeometry(_ buffer: CVPixelBuffer, size: CGSize, scale: CGFloat,
                                                       hint: CGPoint? = nil) async -> (CGRect, ShadowInsets, Double)? {
        inspectWindow(in: buffer, size: size, scale: scale, measure: true, hint: hint)
    }

    private nonisolated static func validSnapshot(_ buffer: CVPixelBuffer, scale: CGFloat) async -> Double? {
        inspectBare(buffer, scale: scale)
    }

    /// The caller already holds a read-only surface lock. Sample cell centres in
    /// the actual window body, six points away from the border on every side.
    /// No pixel values leave this routine. Fully clear holes do not count as glass.
    private nonisolated static func interiorPercent(_ base: UnsafePointer<UInt8>, stride: Int,
                                                    x: Int, y: Int, width: Int, height: Int,
                                                    scale: CGFloat) -> Double {
        guard scale.isFinite, scale > 0, scale * 12 < CGFloat(min(width, height)) else { return -1 }
        let inset = Int((6 * scale).rounded(.up))
        let w = width - 2 * inset, h = height - 2 * inset
        guard w > 0, h > 0 else { return -1 }
        let columns = min(24, w), rows = min(16, h)
        var partial = 0
        for j in 0..<rows {
            let py = y + inset + (2 * j + 1) * h / (2 * rows)
            let row = py * stride
            for i in 0..<columns {
                let px = x + inset + (2 * i + 1) * w / (2 * columns)
                let value = base[row + 4 * px + 3]
                if value > 0 && value < 255 { partial += 1 }
            }
        }
        return 100 * Double(partial) / Double(rows * columns)
    }

    /// Reject blank surfaces before covering the real window. Include all four edges
    /// in the sparse sample so a clear interior with a visible rim is valid.
    nonisolated static func containsContent(_ buffer: CVPixelBuffer) -> Bool {
        inspectBare(buffer, scale: nil) != nil
    }

    /// A nil scale is the live-video path. It validates content but skips telemetry.
    nonisolated static func inspectBare(_ buffer: CVPixelBuffer, scale: CGFloat?) -> Double? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for i in 0...16 {
            let row = (height - 1) * i / 16 * stride
            for j in 0...16 where base[row + (width - 1) * j / 16 * 4 + 3] > 0 {
                guard let scale else { return -1 }
                return interiorPercent(base, stride: stride, x: 0, y: 0, width: width, height: height, scale: scale)
            }
        }
        return nil
    }

    /// Test the boundary of the *known* window frame. A pixel outside it can be
    /// part of a nearly opaque stroke, even if its alpha equals that of the body.
    /// Search outwards only when there is a separate, visible colour/alpha seam
    /// and a sharp rise from the shadow. A featureless oversized image must fail.
    @inline(__always)
    private nonisolated static func edge(_ base: UnsafePointer<UInt8>, at index: Int, inward: Int,
                                         available: Int, allowRim: Bool) -> Bool {
        let inside = Int(base[index + 3])
        if available == 0 { return inside >= 12 }
        let adjacent = index - inward
        let outer = Int(base[adjacent + 3])
        if inside - outer >= 12 { return true }
        guard allowRim, outer > 0 else { return false }

        // One- or two-pixel exterior outline. Check alpha before colour to
        // avoid extra loads while scanning long, flat stretches of margin.
        let prior = available > 1 ? Int(base[adjacent - inward + 3]) : 0
        let beyond = available > 2 ? Int(base[adjacent - 2 * inward + 3]) : 0
        let sharp = outer - prior >= 12 || (available >= 2 && prior - beyond >= 12 && outer >= beyond + 12)
        let antialiased = inside > outer && ((outer > prior && inside - prior >= 12) ||
            (available >= 2 && outer >= prior && prior > beyond && inside - beyond >= 12))
        guard sharp || antialiased else { return false }
        if inside != outer { return true }
        for channel in 0..<3 where abs(Int(base[index + channel]) - Int(base[adjacent + channel])) >= 4 {
            return true
        }
        return false
    }

    /// Keep exact, high-confidence frames on the fast path. For faint or
    /// expanded outlines, vote again with stroke support. Both passes require
    /// simultaneous opposing edges at the same native span on many scanlines.
    private nonisolated static func edgePair(extent: Int, span: Int, crossExtent: Int, crossSpan: Int,
                                              matches: (Int, Int, Bool) -> Bool) -> Int? {
        let spacing = max(1, crossSpan / 10)
        for allowRim in [false, true] {
            var best: (start: Int, votes: Int)?
            var second = 0
            for start in 0...(extent - span) {
                var votes = 0
                for cross in stride(from: spacing / 2, to: crossExtent, by: spacing) {
                    if matches(start, cross, allowRim) { votes += 1 }
                }
                if votes > (best?.votes ?? 0) {
                    second = best?.votes ?? 0
                    best = (start, votes)
                } else {
                    second = max(second, votes)
                }
            }
            if let best, best.votes >= 4, second * 4 < best.votes * 3 { return best.start }
        }
        return nil
    }

    /// Last resort for an opaque exterior stroke indistinguishable from the
    /// body. A size match alone cannot distinguish that stroke from a capture
    /// of the wrong window. Require the soft falloff of a real drop shadow
    /// before allowing up to two extra backing pixels at either end.
    private nonisolated static func paddedBodyOrigin(width: Int, height: Int, w: Int, h: Int,
                                                    scale: CGFloat, alpha: (Int, Int) -> Int) -> (Int, Int)? {
        guard w >= 128, h >= 96, width - w >= 16, height - h >= 16 else { return nil }

        func line(extent: Int, span: Int, sample: (Int) -> Int) -> Int? {
            // Only scan the padding. The plateau must cover the expected
            // span even before accounting for the possible exterior stroke.
            guard let lo = (0...(extent - span)).first(where: { sample($0) >= 244 }),
                  let hi = ((span - 1)..<extent).last(where: { sample($0) >= 244 }) else { return nil }
            let extra = hi - lo + 1 - span
            guard (0...4).contains(extra), lo >= 8, extent - hi - 1 >= 8 else { return nil }

            func shadow(_ edge: Int, outward: Int, available: Int) -> Bool {
                // Skip anti-aliased pixels contiguous with the opaque stroke.
                let near = sample(edge + 3 * outward)
                guard near >= 5, sample(edge) - near >= 64 else { return false }
                var previous = near, drops = 0, nonzero = 1
                for n in 4...min(available, 192) {
                    let value = sample(edge + n * outward)
                    // Permit quantization noise but not a second solid edge
                    // or a uniform alpha rectangle ending in a hard cutoff.
                    guard value <= previous + 2, previous - value <= max(3, near / 3) else { return false }
                    if value > 0 {
                        nonzero += 1
                        if value < previous { drops += 1 }
                    }
                    previous = value
                    if value == 0 { break }
                }
                return nonzero >= 5 && drops >= 3 && near - previous >= max(4, near / 3)
            }
            guard shadow(lo, outward: -1, available: lo),
                  shadow(hi, outward: 1, available: extent - hi - 1) else { return nil }
            var opaque = 0
            for n in 1...9 where sample(lo + n * span / 10) >= 244 { opaque += 1 }
            guard opaque >= 8 else { return nil }

            // Split an indistinguishable outline evenly. If there is a spare
            // pixel, prefer the origin on a whole display point. The returned
            // body always has the exact requested dimensions.
            let start = lo + extra / 2
            if extra % 2 == 1, scale > 1 {
                func distance(_ i: Int) -> CGFloat {
                    let point = CGFloat(i) / scale
                    return abs(point.rounded() - point)
                }
                if distance(start + 1) < distance(start) { return start + 1 }
            }
            return start
        }

        // The native image may be off-centre in its padded IOSurface.
        func consensus(extent: Int, span: Int, scan: (Int) -> Int?) -> Int? {
            var votes: [Int: Int] = [:]
            for cross in stride(from: span / 5, to: extent - span / 5, by: max(1, span / 12)) {
                if let origin = scan(cross) { votes[origin, default: 0] += 1 }
            }
            guard let best = votes.max(by: { $0.value < $1.value }), best.value >= 6,
                  votes.allSatisfy({ $0.key == best.key || $0.value * 2 < best.value }) else { return nil }
            return best.key
        }
        func row(_ y: Int) -> Int? { line(extent: width, span: w) { alpha($0, y) } }
        func column(_ x: Int) -> Int? { line(extent: height, span: h) { alpha(x, $0) } }
        guard let left = consensus(extent: height, span: h, scan: row),
              let top = consensus(extent: width, span: w, scan: column) else { return nil }
        var agreement = 0
        for n in 2...8 where row(top + n * h / 10) == left && column(left + n * w / 10) == top {
            agreement += 1
        }
        return agreement >= 6 ? (left, top) : nil
    }

    nonisolated static func locateWindow(in buffer: CVPixelBuffer, size: CGSize, scale: CGFloat) -> (CGRect, ShadowInsets)? {
        guard let (rect, shadow, _) = inspectWindow(in: buffer, size: size, scale: scale, measure: false) else { return nil }
        return (rect, shadow)
    }

    nonisolated static func inspectWindow(in buffer: CVPixelBuffer, size: CGSize, scale: CGFloat,
                                           measure: Bool, hint: CGPoint? = nil) -> (CGRect, ShadowInsets, Double)? {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              scale.isFinite, scale > 0, let w = Int(exactly: size.width), let h = Int(exactly: size.height),
              w >= 8, h >= 8, w <= width, h <= height,
              CGFloat(width - w) <= 202 * scale, CGFloat(height - h) <= 202 * scale,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        func alpha(_ x: Int, _ y: Int) -> Int { Int(base[y * rowBytes + x * 4 + 3]) }
        func horizontalPair(_ x: Int, _ y: Int, _ allowRim: Bool) -> Bool {
            let first = y * rowBytes + x * 4
            return edge(base, at: first, inward: 4, available: x, allowRim: allowRim) &&
                edge(base, at: first + (w - 1) * 4, inward: -4, available: width - x - w, allowRim: allowRim)
        }
        func verticalPair(_ y: Int, _ x: Int, _ allowRim: Bool) -> Bool {
            let first = y * rowBytes + x * 4
            return edge(base, at: first, inward: rowBytes, available: y, allowRim: allowRim) &&
                edge(base, at: first + (h - 1) * rowBytes, inward: -rowBytes, available: height - y - h, allowRim: allowRim)
        }
        // A size-matched metadata hint is useful for same-colour opaque
        // outlines. It is not sufficient by itself. Verify a transition inside
        // a two-pixel band along all four sides before using it as an origin.
        func verifiedHint() -> (Int, Int)? {
            guard let hint, let l = Int(exactly: hint.x), let t = Int(exactly: hint.y),
                  l >= 0, l <= width - w, t >= 0, t <= height - h else { return nil }
            let r = l + w - 1, b = t + h - 1
            var across = 0, down = 0
            for n in 2...6 {
                let x = l + w * n / 8, y = t + h * n / 8
                if max(alpha(l, y), alpha(l + 2, y)) - (l < 3 ? 0 : alpha(l - 3, y)) >= 12,
                   max(alpha(r, y), alpha(r - 2, y)) - (r + 3 >= width ? 0 : alpha(r + 3, y)) >= 12 { across += 1 }
                if max(alpha(x, t), alpha(x, t + 2)) - (t < 3 ? 0 : alpha(x, t - 3)) >= 12,
                   max(alpha(x, b), alpha(x, b - 2)) - (b + 3 >= height ? 0 : alpha(x, b + 3)) >= 12 { down += 1 }
            }
            return across >= 4 && down >= 4 ? (l, t) : nil
        }
        func verifiedEdges() -> (Int, Int)? {
            guard let l = edgePair(extent: width, span: w, crossExtent: height, crossSpan: h, matches: horizontalPair),
                  let t = edgePair(extent: height, span: h, crossExtent: width, crossSpan: w, matches: verticalPair) else { return nil }
            // Confirm both detected pairs belong to this same rectangle.
            var horizontal = 0, vertical = 0
            for n in 2...6 {
                if horizontalPair(l, t + n * h / 8, true) { horizontal += 1 }
                if verticalPair(t, l + n * w / 8, true) { vertical += 1 }
            }
            return horizontal >= 3 && vertical >= 3 ? (l, t) : nil
        }
        guard let (left, top) = verifiedHint() ?? verifiedEdges() ??
            paddedBodyOrigin(width: width, height: height, w: w, h: h, scale: scale, alpha: alpha) else { return nil }
        let right = left + w, bottom = top + h
        var before = 0, after = 0, above = 0, below = 0
        for n in 2...6 {
            let x = left + n * w / 8, y = top + n * h / 8
            // Keep the entire native shadow and exterior border. All coordinates
            // above are pixels. Only the mesh outset is measured in points.
            if let edge = (0..<left).first(where: { alpha($0, y) != 0 }) { before = max(before, left - edge) }
            if let edge = (right..<width).last(where: { alpha($0, y) != 0 }) { after = max(after, edge - right + 1) }
            if let edge = (0..<top).first(where: { alpha(x, $0) != 0 }) { above = max(above, top - edge) }
            if let edge = (bottom..<height).last(where: { alpha(x, $0) != 0 }) { below = max(below, edge - bottom + 1) }
        }
        let shadow = ShadowInsets(left: CGFloat(before) / scale, top: CGFloat(above) / scale,
                                  right: CGFloat(after) / scale, bottom: CGFloat(below) / scale)
        let percent = measure ? interiorPercent(base, stride: rowBytes, x: left, y: top,
                                                width: w, height: h, scale: scale) : -1
        return (CGRect(x: left, y: top, width: w, height: h), shadow, percent)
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
    let pid: pid_t
    let size: CGSize
    let pixels: CGSize
    let scale: CGFloat
    let shadow: Bool

    init(id: CGWindowID, pid: pid_t, size: CGSize, pixels: CGSize, scale: CGFloat, shadow: Bool) {
        self.id = id
        self.pid = pid
        self.size = size
        self.pixels = pixels
        self.scale = scale
        self.shadow = shadow
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let status = first[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return }

        if let contentScale = first[.contentScale] as? Double, abs(contentScale - 1.0) > 0.02 {
            return
        }
        if let rawScreen = first[.screenRect] as? NSDictionary,
           let screenRect = CGRect(dictionaryRepresentation: rawScreen as CFDictionary),
           abs(screenRect.width - size.width) >= 1 || abs(screenRect.height - size.height) >= 1 {
            return
        }

        let rect: CGRect
        let insets: ShadowInsets
        if shadow {
            let hint = WindowCapture.frameHint(sample, size: pixels, scale: scale)
            guard let (body, shadow, _) = WindowCapture.inspectWindow(in: buffer, size: pixels, scale: scale, measure: false,
                                                                      hint: hint) else { return }
            (rect, insets) = (body, shadow)
        } else {
            guard CVPixelBufferGetWidth(buffer) == Int(pixels.width),
                  CVPixelBufferGetHeight(buffer) == Int(pixels.height),
                  WindowCapture.containsContent(buffer) else { return }
            rect = CGRect(origin: .zero, size: pixels)
            insets = ShadowInsets()
        }
        frames.publish(CapturedFrame(windowID: id, pixelBuffer: buffer, pointSize: size,
                                     windowRect: rect, shadow: insets, capturedAt: CACurrentMediaTime(), ownerPID: pid))
    }
}
