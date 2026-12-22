// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit

/// One ephemeral appearance reference at pickup. The isolated window texture
/// remains authoritative for the silhouette and all partially transparent pixels.
@MainActor
enum VisibleWindow {
    /// These are the only diagnostics, with 100 added for a post-capture failure.
    /// No user content, window metadata, process IDs, or coordinates are logged.
    enum Status: Int, Sendable {
        case started = 1, checking, capturing, captured, success, capturingFallback
        case unsupported = 10, cancelled, permission, inactive, outsideDisplay
        case cursorInCrop, noImage, invalidImage, displayChanged, invalidTarget
        case malformed = 20, missing, identity, moved, unshareable
        case foreground, dock, cursor, overlay, staleOverlay, listFailure, fractionalPixel
        case overlayUnavailable, filterUnavailable, overlayChanged, filteredSuccess
    }

    struct Display: Equatable, Sendable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let usable: CGRect
        let scale: CGFloat
    }

    private nonisolated static func containing(_ frame: CGRect, displays: [Display]) -> Display? {
        guard !frame.isNull, !frame.isInfinite, !frame.isEmpty else { return nil }
        let matches = displays.filter { !$0.frame.intersection(frame).isEmpty }
        guard matches.count == 1, let screen = matches.first, screen.id != 0,
              screen.frame.contains(frame), screen.usable.contains(frame),
              screen.scale.isFinite, screen.scale > 0 else { return nil }
        return screen
    }

    /// Half-point positions are exact backing pixels on Retina. Never expand
    /// the crop (e.g. to integral point bounds) or sample a neighbouring pixel.
    private nonisolated static func aligned(_ frame: CGRect, on display: Display) -> Bool {
        let x = frame.minX - display.frame.minX
        let y = frame.minY - display.frame.minY
        return [x, y, frame.width, frame.height].allSatisfy { Int(exactly: $0 * display.scale) != nil }
    }

    nonisolated static func singleDisplay(for frame: CGRect, displays: [Display]) -> Display? {
        guard let display = containing(frame, displays: displays), aligned(frame, on: display) else { return nil }
        return display
    }

    /// Only known idle mesh surfaces may be ignored. An active mesh, a menu
    /// from this same process and any other application's panel still block.
    private static var emptyOverlays = Set<CGWindowID>()

    static func transparentOverlay(_ window: NSWindow, active: Bool) {
        guard let id = CGWindowID(exactly: window.windowNumber), id != kCGNullWindowID else { return }
        if active && window.ignoresMouseEvents && !window.isOpaque && !window.hasShadow {
            emptyOverlays.insert(id)
        } else {
            emptyOverlays.remove(id)
        }
    }

    /// A process name or a bundle identifier alone is insufficient to identify
    /// the system Dock. Resolve it for each fresh stack in case it relaunched.
    private static func systemDock() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
            !$0.isTerminated && $0.bundleIdentifier == "com.apple.dock" &&
            $0.executableURL?.standardizedFileURL.path == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
        }?.processIdentifier
    }

    struct Overlay: Hashable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        let layer: Int
    }

    enum Plan: Equatable, Sendable {
        case ready(Set<Overlay>)
        case blocked(Status)
    }

    /// The original unfiltered eligibility check still rejects every unknown panel.
    nonisolated static func stackStatus(_ info: WindowInfo, entries: [[String: Any]],
                                        emptyOverlays: Set<CGWindowID> = [], cursor: CGPoint? = nil,
                                        display: Display? = nil, systemDockPID: pid_t? = nil) -> Status {
        switch plan(info, entries: entries, emptyOverlays: emptyOverlays, cursor: cursor,
                    display: display, systemDockPID: systemDockPID) {
        case .ready(let panels): return panels.isEmpty ? .success : .overlay
        case .blocked(let reason): return reason
        }
    }

    /// The input is CGWindowList's front-to-back, on-screen list.
    nonisolated static func plan(_ info: WindowInfo, entries: [[String: Any]],
                                 emptyOverlays: Set<CGWindowID> = [], cursor: CGPoint? = nil,
                                 display: Display? = nil, systemDockPID: pid_t? = nil) -> Plan {
        var overlays = Set<Overlay>()
        guard info.id != kCGNullWindowID, info.pid > 0 else { return .blocked(.invalidTarget) }
        for item in entries {
            guard let id = item[kCGWindowNumber as String] as? UInt32,
                  let layer = item[kCGWindowLayer as String] as? Int,
                  let alpha = item[kCGWindowAlpha as String] as? Double, (0...1).contains(alpha),
                  let dict = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  !rect.isNull, !rect.isInfinite else { return .blocked(.malformed) }
            if id == info.id {
                guard let sharing = item[kCGWindowSharingState as String] as? Int,
                      sharing == 1 || sharing == 2 else { return .blocked(.unshareable) }
                guard layer == 0, alpha > 0,
                      item[kCGWindowOwnerPID as String] as? Int32 == info.pid,
                      item[kCGWindowIsOnscreen as String] as? Bool == true else { return .blocked(.identity) }
                return rect == info.frame ? .ready(overlays) : .blocked(.moved)
            }
            if alpha == 0 || rect.isEmpty { continue }
            if layer == 0 {
                // Another layer-0 window far away on screen cannot occlude or cast
                // a drop shadow onto the target frame.
                if rect.insetBy(dx: -100, dy: -100).intersection(info.frame).isEmpty { continue }
                return .blocked(.foreground)
            }
            if rect.intersection(info.frame).isEmpty { continue }
            let owner = item[kCGWindowOwnerPID as String] as? Int32
            if emptyOverlays.contains(id), owner == ProcessInfo.processInfo.processIdentifier { continue }
            if layer == Int(CGWindowLevelForKey(.dockWindow)) {
                // Ignore only the display-sized placeholder. A panel, Dock
                // bar, magnified icon or different display cannot match.
                guard let display, display.id != 0, rect == display.frame,
                      display.frame.contains(info.frame), display.usable.contains(info.frame),
                      let dock = systemDockPID, dock > 0, dock != info.pid, owner == dock,
                      item[kCGWindowOwnerName as String] as? String == "Dock",
                      item[kCGWindowIsOnscreen as String] as? Bool == true else { return .blocked(.dock) }
                continue
            }
            // macOS may list a Window Server cursor when screen sharing is
            // active. Only the exact cursor level, owner, size and hotspot
            // qualify. The screenshot explicitly omits this cursor.
            if layer == Int(CGWindowLevelForKey(.cursorWindow)) {
                guard let cursor, item[kCGWindowOwnerName as String] as? String == "Window Server",
                      rect.width <= 128, rect.height <= 128,
                      rect.insetBy(dx: -2, dy: -2).contains(cursor) else { return .blocked(.cursor) }
                continue
            }
            // Collect only live, identified positive-layer panels. The
            // reference requires an exact SCWindow exclusion for every ID.
            guard layer > 0, id != kCGNullWindowID, let owner, owner > 0,
                  item[kCGWindowIsOnscreen as String] as? Bool == true,
                  overlays.insert(Overlay(id: id, pid: owner, layer: layer)).inserted
            else { return .blocked(.overlay) }
        }
        return .blocked(.missing)
    }

    nonisolated static func unobstructed(_ info: WindowInfo, entries: [[String: Any]],
                                         emptyOverlays: Set<CGWindowID> = [], cursor: CGPoint? = nil) -> Bool {
        stackStatus(info, entries: entries, emptyOverlays: emptyOverlays, cursor: cursor) == .success
    }

    private static func clearStack(_ info: WindowInfo, on display: Display, excludesCursor: Bool) async -> Plan {
        let knownClear = emptyOverlays
        let result = await stackSnapshot(info, empty: knownClear, display: display, dock: systemDock(),
                                         excludesCursor: excludesCursor)
        guard !Task.isCancelled else { return .blocked(.cancelled) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid else { return .blocked(.inactive) }
        return knownClear.isSubset(of: emptyOverlays) ? result : .blocked(.staleOverlay)
    }

    private nonisolated static func stackSnapshot(_ info: WindowInfo, empty: Set<CGWindowID>,
                                                  display: Display, dock: pid_t?, excludesCursor: Bool) async -> Plan {
        guard !Task.isCancelled else { return .blocked(.cancelled) }
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]] else { return .blocked(.listFailure) }
        let cursor = excludesCursor ? CGEvent(source: nil)?.location : nil
        let nowClear = await emptyOverlays
        return plan(info, entries: entries, emptyOverlays: empty.union(nowClear), cursor: cursor,
                    display: display, systemDockPID: dock)
    }

    /// A cached SCWindow is only an exclusion handle, never evidence of
    /// current visibility. Both live stack checks supply that independently.
    private static func exclusions(_ panels: Set<Overlay>, target: WindowInfo,
                                   content: SCShareableContent?) -> [SCWindow]? {
        guard let content else { return nil }
        var matched = Set<Overlay>(), windows: [SCWindow] = []
        var verified = false
        let ids = Set(panels.map(\.id))
        guard ids.count == panels.count, !ids.contains(target.id) else { return nil }
        for item in content.windows {
            if item.windowID == target.id {
                guard !verified, item.owningApplication?.processID == target.pid, item.windowLayer == 0 else { return nil }
                verified = true
            } else if ids.contains(item.windowID) {
                guard let pid = item.owningApplication?.processID else { return nil }
                let identity = Overlay(id: item.windowID, pid: pid, layer: item.windowLayer)
                guard panels.contains(identity), matched.insert(identity).inserted else { return nil }
                windows.append(item)
            }
        }
        return verified && matched == panels ? windows : nil
    }

    private static func currentDisplay(_ info: WindowInfo) -> Display? {
        let displays = NSScreen.screens.map { screen -> Display in
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            let id = (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? 0
            let full = screen.cgFrame
            let top = full.minY + screen.safeAreaInsets.top
            let safe = CGRect(x: full.minX, y: top, width: full.width, height: max(0, full.maxY - top))
            return Display(id: id, frame: full, usable: screen.cgVisibleFrame.intersection(safe),
                           scale: screen.backingScaleFactor)
        }
        return containing(info.frame, displays: displays)
    }

    @available(macOS 14.0, *)
    private static func directFilter(_ scDisplay: SCDisplay?, matching display: Display,
                                     excluding windows: [SCWindow] = []) -> SCContentFilter? {
        // The shareable-content snapshot may predate a display layout or scale change.
        guard let scDisplay, scDisplay.displayID == display.id, scDisplay.frame == display.frame else { return nil }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: windows)
        if #available(macOS 14.2, *) { filter.includeMenuBar = false }
        guard CGFloat(filter.pointPixelScale) == display.scale,
              filter.contentRect.size == display.frame.size else { return nil }
        return filter
    }

    /// Rect-only capture before macOS 26 offers no cursor configuration.
    private static func cursorIsClear(of frame: CGRect) -> Bool {
        guard let pointer = CGEvent(source: nil)?.location else { return false }
        return !frame.insetBy(dx: -128, dy: -128).contains(pointer)
    }

    private nonisolated static func convertFallback(_ image: CGImage) async -> CVPixelBuffer? {
        GlassMap.converted(image)
    }

    static func reference(_ info: WindowInfo, display scDisplay: SCDisplay?, content: SCShareableContent? = nil,
                          refreshContent: (@MainActor () async -> SCShareableContent?)? = nil,
                          status: @escaping (Int) -> Void = { _ in }) async -> CVPixelBuffer? {
        func stop(_ reason: Status, after: Bool = false) -> CVPixelBuffer? {
            status(reason.rawValue + (after ? 100 : 0))
            return nil
        }
        status(Status.started.rawValue)
        guard #available(macOS 14.0, *) else { return stop(.unsupported) }
        guard !Task.isCancelled else { return stop(.cancelled) }
        guard info.pid > 0, info.pid != ProcessInfo.processInfo.processIdentifier,
              info.id != kCGNullWindowID else { return stop(.invalidTarget) }
        guard CGPreflightScreenCaptureAccess() else { return stop(.permission) }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == info.pid else { return stop(.inactive) }
        guard let display = currentDisplay(info), info.frame != display.frame else { return stop(.outsideDisplay) }
        guard aligned(info.frame, on: display) else { return stop(.fractionalPixel) }
        let width = Int(info.frame.width * display.scale), height = Int(info.frame.height * display.scale)
        var filter = directFilter(scDisplay, matching: display)
        let excludesCursor: Bool
        if #available(macOS 26.0, *) { excludesCursor = true } else { excludesCursor = filter != nil }
        status(Status.checking.rawValue)
        let before = await clearStack(info, on: display, excludesCursor: excludesCursor)
        let panels: Set<Overlay>
        switch before {
        case .blocked(let reason): return stop(reason)
        case .ready(let values): panels = values
        }
        if !panels.isEmpty {
            var activeContent = content
            var activeSCDisplay = scDisplay
            var windows = exclusions(panels, target: info, content: activeContent)
            if windows == nil, let refreshContent {
                activeContent = await refreshContent()
                guard !Task.isCancelled else { return stop(.cancelled) }
                activeSCDisplay = activeContent?.displays.first { $0.displayID == display.id }
                windows = exclusions(panels, target: info, content: activeContent)
            }
            guard let windows else { return stop(.overlayUnavailable) }
            // Never drop through to the unfiltered rect screenshot on failure.
            var filtered = directFilter(activeSCDisplay, matching: display, excluding: windows)
            if filtered == nil, let refreshContent, activeContent === content {
                activeContent = await refreshContent()
                guard !Task.isCancelled else { return stop(.cancelled) }
                activeSCDisplay = activeContent?.displays.first { $0.displayID == display.id }
                if let refreshedWindows = exclusions(panels, target: info, content: activeContent) {
                    filtered = directFilter(activeSCDisplay, matching: display, excluding: refreshedWindows)
                }
            }
            guard let filtered else { return stop(.filterUnavailable) }
            filter = filtered
        }
        guard !Task.isCancelled else { return stop(.cancelled) }
        guard currentDisplay(info) == display else { return stop(.displayChanged) }
        guard excludesCursor || cursorIsClear(of: info.frame) else { return stop(.cursorInCrop) }
        var direct: CVPixelBuffer?
        var image: CGImage?
        if let filter {
            // SCStreamConfiguration consumes display-local points, including
            // fractional Retina positions. Output dimensions are backing pixels.
            let config = SCStreamConfiguration()
            config.sourceRect = info.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            config.width = width
            config.height = height
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.displayP3
            config.captureResolution = .best
            config.minimumFrameInterval = .zero
            config.showsCursor = false
            config.scalesToFit = false
            if #available(macOS 14.2, *) { config.includeChildWindows = false }
            status(Status.capturing.rawValue)
            if let sample = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) {
                direct = CMSampleBufferGetImageBuffer(sample)
            }
        } else if #available(macOS 26.0, *) {
            status(Status.capturingFallback.rawValue)
            let config = SCScreenshotConfiguration()
            config.width = width
            config.height = height
            config.showsCursor = false
            config.includeChildWindows = false
            config.displayIntent = .local
            config.dynamicRange = .sdr
            config.fileURL = nil
            let capture = try? await SCScreenshotManager.captureScreenshot(rect: info.frame, configuration: config)
            image = capture?.sdrImage
        } else if #available(macOS 15.2, *) {
            status(Status.capturingFallback.rawValue)
            image = try? await SCScreenshotManager.captureImage(in: info.frame)
        } else {
            return stop(.unsupported)
        }
        guard !Task.isCancelled else { return stop(.cancelled, after: true) }
        guard direct != nil || image != nil else { return stop(.noImage) }
        status(Status.captured.rawValue)
        if let direct {
            guard CVPixelBufferGetWidth(direct) == width, CVPixelBufferGetHeight(direct) == height,
                  CVPixelBufferGetPixelFormatType(direct) == kCVPixelFormatType_32BGRA
            else { return stop(.invalidImage, after: true) }
        } else if let image {
            guard !image.isMask, image.colorSpace != nil, image.width == width, image.height == height
            else { return stop(.invalidImage, after: true) }
        }
        guard excludesCursor || cursorIsClear(of: info.frame) else { return stop(.cursorInCrop, after: true) }
        let after = await clearStack(info, on: display, excludesCursor: excludesCursor)
        if case .blocked(let reason) = after { return stop(reason, after: true) }
        guard after == before else { return stop(.overlayChanged, after: true) }
        guard !Task.isCancelled else { return stop(.cancelled, after: true) }
        guard currentDisplay(info) == display else { return stop(.displayChanged, after: true) }
        if let image { direct = await convertFallback(image) }
        guard !Task.isCancelled else { return stop(.cancelled, after: true) }
        guard let direct else { return stop(.invalidImage, after: true) }
        status(panels.isEmpty ? Status.success.rawValue : Status.filteredSuccess.rawValue)
        return direct
    }
}
