// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
@preconcurrency import ApplicationServices

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Access to other apps' windows through the public Accessibility API.
/// Every call is IPC with the owning app, so they run on that app's `queue` and never on the main thread.
enum AXBridge {
    private static let queuesLock = NSLock()
    private static var queues: [pid_t: DispatchQueue] = [:]

    /// One serial queue per app: calls to the same app keep their order, but a slow app
    /// can't hold up the window the user has just grabbed in another one.
    static func queue(for pid: pid_t) -> DispatchQueue {
        queuesLock.lock()
        defer { queuesLock.unlock() }
        if let queue = queues[pid] { return queue }
        let queue = DispatchQueue(label: "wobbly.ax.\(pid)", qos: .userInteractive)
        queues[pid] = queue
        return queue
    }

    static func queue(for element: AXUIElement) -> DispatchQueue {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return queue(for: pid)
    }

    static func findWindow(_ info: WindowInfo, hitPoint: CGPoint) -> AXUIElement? {
        let app = AXUIElementCreateApplication(info.pid)
        AXUIElementSetMessagingTimeout(app, 0.25)

        var value: CFTypeRef?
        let windows = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success
            ? value as? [AXUIElement] ?? [] : []
        // Exact match: identical frames are common (maximized or tiled windows of the same app on other Spaces).
        if let exact = windows.first(where: { windowID(of: $0) == info.id }) { return exact }

        // Fallback: what the app says is under the cursor can only be on the current Space.
        if let hit = hitTest(info.pid, at: hitPoint, timeout: 0.25),
           let window = role(of: hit) == kAXWindowRole as String ? hit : element(hit, kAXWindowAttribute) {
            return window
        }

        // Last resort: frame match, but only if unambiguous. Guessing could move the wrong window.
        let candidates = windows.filter { frame(of: $0).map { matches($0, info.frame) } ?? false }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// CGWindowID behind an AX window (private, but stable for years and used by yabai, AeroSpace, AltTab…).
    static func windowID(of window: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(window, &id) == .success ? id : nil
    }

    private static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    private static let draggableRoles: Set<String> = [
        kAXWindowRole as String, kAXToolbarRole as String, kAXGroupRole as String, kAXStaticTextRole as String,
    ]

    /// Bounded title validation only for the explicit Fn-Control gesture.
    /// This probe only checks the Accessibility target.
    final class TitleProbe: @unchecked Sendable {
        private let info: WindowInfo
        private let point: CGPoint
        private let start = ProcessInfo.processInfo.systemUptime
        private let started = DispatchGroup()
        private let done = DispatchGroup()
        private var window: AXUIElement?

        init(_ info: WindowInfo, at point: CGPoint) {
            self.info = info
            self.point = point
            started.enter()
            done.enter()
            AXBridge.queue(for: info.pid).async { [self] in
                started.leave()
                defer { done.leave() }
                guard ProcessInfo.processInfo.systemUptime - start < 0.1 else { return }
                window = AXBridge.titleBarWindow(info, at: point)
            }
        }

        func matches(_ candidate: WindowInfo, at location: CGPoint) -> Bool {
            info.pid == candidate.pid && info.id == candidate.id && info.frame == candidate.frame &&
            point == location && ProcessInfo.processInfo.systemUptime - start < 0.25
        }

        func result() -> AXUIElement? {
            // A blocked application must not hold up the global event tap.
            let now = DispatchTime.now()
            guard started.wait(timeout: now + .milliseconds(2)) == .success,
                  done.wait(timeout: now + .milliseconds(24)) == .success else { return nil }
            return window
        }
    }

    private final class ResultBox: @unchecked Sendable { var window: AXUIElement? }

    static func shortcutCandidate(_ info: WindowInfo, at point: CGPoint) -> AXUIElement? {
        let box = ResultBox()
        let group = DispatchGroup()
        queue(for: info.pid).async(group: group) {
            guard let window = findWindow(info, hitPoint: point), windowID(of: window) == info.id else { return }
            AXUIElementSetMessagingTimeout(window, 0.18)
            guard !isFullScreen(window) else { return }
            box.window = window
        }
        guard group.wait(timeout: .now() + .milliseconds(32)) == .success else { return nil }
        return box.window
    }

    static func titleBarCandidate(_ info: WindowInfo, at point: CGPoint, prepared: TitleProbe? = nil) -> AXUIElement? {
        if let prepared, prepared.matches(info, at: point) { return prepared.result() }
        return TitleProbe(info, at: point).result()
    }

    /// Return the hit-tested window so the drag can reuse it after checking the CGWindowID.
    /// The bar height is inferred from the close button, which macOS centers vertically in it;
    /// windows without a close button (games, borderless windows) are skipped.
    /// Called from the event tap, so it uses a short timeout.
    static func titleBarWindow(_ info: WindowInfo, at point: CGPoint) -> AXUIElement? {
        guard let hit = hitTest(info.pid, at: point, timeout: 0.1).map({ limit($0, 0.1) }),
              let window = draggableWindow(from: hit),
              let close = element(window, kAXCloseButtonAttribute).map({ limit($0, 0.1) }),
              let closeFrame = frame(of: close),
              info.frame.contains(CGPoint(x: closeFrame.midX, y: closeFrame.midY)) else { return nil }

        let height = 2 * (closeFrame.midY - info.frame.minY)
        guard height >= 20, height <= 120, point.y - info.frame.minY <= height else { return nil }
        guard !hasFocusedSheet(window, pid: info.pid),
              windowID(of: window).map({ $0 == info.id }) ?? (frame(of: window).map { matches($0, info.frame) } ?? false),
              !isFullScreen(window) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.18)
        return window
    }

    /// During Customize Toolbar, Safari still hit-tests parts of the toolbar as draggable
    /// groups. Leave the entire gesture to the app while its sheet owns this window.
    private static func hasFocusedSheet(_ window: AXUIElement, pid: pid_t) -> Bool {
        let app = limit(AXUIElementCreateApplication(pid), 0.1)
        guard let focus = element(app, kAXFocusedUIElementAttribute).map({ limit($0, 0.1) }) else { return false }
        let sheet: AXUIElement
        if role(of: focus) == kAXSheetRole as String {
            sheet = focus
        } else {
            guard let top = element(focus, kAXTopLevelUIElementAttribute).map({ limit($0, 0.1) }),
                  !CFEqual(top, window), role(of: top) == kAXSheetRole as String else { return false }
            sheet = top
        }
        // Some apps omit the owning window. Prefer native input in that case.
        guard let owner = element(sheet, kAXWindowAttribute) else { return true }
        return CFEqual(owner, window)
    }

    /// Walks up from `hit` to its window and returns it only if every element on the way is draggable.
    /// The hit test returns the deepest element, which is often plain text or a group inside a control:
    /// the title of a Chromium tab is an `AXStaticText` whose parent is the tab itself (`AXRadioButton`).
    private static func draggableWindow(from hit: AXUIElement) -> AXUIElement? {
        var current = hit
        for _ in 0..<8 {
            // Fetch both in a single round trip per ancestor on the mouse-down path.
            var result: CFArray?
            let keys = [kAXRoleAttribute, kAXParentAttribute] as CFArray
            if AXUIElementCopyMultipleAttributeValues(current, keys, [], &result) == .success,
               let values = result as? [AnyObject], values.count == 2, let role = values[0] as? String {
                guard draggableRoles.contains(role) else { return nil }
                if role == kAXWindowRole as String { return current }
                guard CFGetTypeID(values[1]) == AXUIElementGetTypeID() else { return nil }
                current = limit(values[1] as! AXUIElement, 0.1)
            } else {
                // Some non-AppKit apps only implement individual attribute requests.
                guard let role = role(of: current), draggableRoles.contains(role) else { return nil }
                if role == kAXWindowRole as String { return current }
                guard let parent = element(current, kAXParentAttribute) else { return nil }
                current = limit(parent, 0.1)
            }
        }
        return nil
    }

    /// Asks the owning app rather than the system-wide element, so transparent layers from other apps
    /// (screen recorders, for example) don't get in the way. `WindowLocator` has already checked that
    /// the window is frontmost.
    private static func hitTest(_ pid: pid_t, at point: CGPoint, timeout: Float) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
    }

    /// Elements obtained from another one don't inherit its messaging timeout: without this, a busy app
    /// could block the event tap for the system default of several seconds. Only for queries: windows
    /// that will be moved keep the default so a slow app still gets the move.
    private static func limit(_ element: AXUIElement, _ timeout: Float) -> AXUIElement {
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    static func frame(of window: AXUIElement) -> CGRect? {
        guard let origin = point(window, kAXPositionAttribute), let size = size(window) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    static func setPosition(_ window: AXUIElement, _ point: CGPoint) {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }

    static func isFullScreen(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success else { return false }
        return (value as? Bool) ?? false
    }

    static func raise(_ window: AXUIElement, pid: pid_t) {
        // Make it the app's main window first, so activating the app doesn't jump to a Space with another of its windows.
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func point(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    private static func size(_ element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }
}

/// Moves a window along with the mouse, keeping only the latest requested position
/// so dozens of AX calls don't pile up if the app is slow to respond.
final class CoalescingMover {
    private let lock = NSLock()
    private var pending: (AXUIElement, CGPoint)?
    private var scheduled = false
    private let write: (AXUIElement, CGPoint) -> Void

    init(write: @escaping (AXUIElement, CGPoint) -> Void = AXBridge.setPosition) {
        self.write = write
    }

    // Cancel an outstanding position write before a system layout command.
    func cancelPending() {
        lock.lock()
        pending = nil
        lock.unlock()
    }

    func move(_ window: AXUIElement, to point: CGPoint, pid: pid_t? = nil) {
        lock.lock()
        pending = (window, point)
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        guard needsSchedule else { return }

        let queue = pid.map { AXBridge.queue(for: $0) } ?? AXBridge.queue(for: window)
        queue.async { [self] in
            lock.lock()
            let job = pending
            pending = nil
            scheduled = false
            lock.unlock()
            if let (window, point) = job { write(window, point) }
        }
    }
}
