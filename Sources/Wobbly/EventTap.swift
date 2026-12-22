// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation

/// Ownership is decided exactly once per press. Releasing either modifier
/// cannot hand a half-consumed mouse sequence back to another app.
struct MouseSequence {
    private(set) var owned = false

    mutating func begin(owned: Bool) { self.owned = owned }

    mutating func consume(_ type: CGEventType) -> Bool {
        guard type == .leftMouseDragged || type == .leftMouseUp else { return false }
        defer { if type == .leftMouseUp { owned = false } }
        return owned
    }
}

/// Session-level mouse event tap. Requires the Accessibility permission because it can
/// swallow events (if the handler returns true, the app underneath never receives them).
final class EventTap: @unchecked Sendable {
    static let replayMarker: Int64 = 0x574F4242
    typealias Handler = @MainActor (CGEventType, CGEvent) -> Bool

    var onDisabled: (@MainActor () -> Void)?
    private let settings = Settings()
    // Accessed only by the input thread.
    private var sequence = MouseSequence()
    private let handler: Handler
    private var tap: CFMachPort?
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var lastHover: UInt64 = 0

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func start() -> Bool {
        guard tap == nil else { return true }
        let types: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged, .keyDown, .mouseMoved]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        self.tap = tap
        // Never put a blocking event tap on the run loop that acquires Metal
        // drawables or starts ScreenCaptureKit. A slow draw must not stall macOS.
        let worker = Thread { [self] in
            let current = CFRunLoopGetCurrent()!
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            lock.lock()
            guard self.tap === tap else { lock.unlock(); return }
            loop = current
            CFRunLoopAddSource(current, source, .defaultMode)
            CGEvent.tapEnable(tap: tap, enable: true)
            lock.unlock()
            CFRunLoopRun()
            CFRunLoopRemoveSource(current, source, .defaultMode)
        }
        worker.name = "Wobbly input"
        worker.qualityOfService = .userInteractive
        worker.start()
        return true
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let loop { CFRunLoopStop(loop) }
        loop = nil
        tap = nil
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            lock.unlock()
            sequence.begin(owned: false)
            DispatchQueue.main.async { [weak self] in self?.onDisabled?() }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker { return false }
        if type == .mouseMoved {
            guard !sequence.owned, event.timestamp &- lastHover >= 30_000_000 else { return false }
            lastHover = event.timestamp
        }
        // Only preflight a chord press. Modifier release has no gesture semantics.
        if type == .flagsChanged && (!WindowHandoff.isLayoutChord(event.flags) || sequence.owned) {
            return false
        }
        if type == .keyDown && !WindowHandoff.isLayoutCommand(event.flags,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode)) { return false }
        if type == .leftMouseDown {
            sequence.begin(owned: false)
            if settings.enabled && (settings.modifier.matches(event.flags) || (settings.titleBarDrag && WindowHandoff.permitsTitleDrag(event.flags))) {
                // Validate title bars before taking ownership of the mouse sequence.
                let owned = DispatchQueue.main.sync { handler(type, event) }
                sequence.begin(owned: owned)
                return owned
            }
        }
        let consume = sequence.consume(type)
        guard let copy = event.copy() else { return consume }
        DispatchQueue.main.async { [weak self] in _ = self?.handler(type, copy) }
        return consume
    }
}

private func eventTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
    let swallow = tap.handle(type: type, event: event)
    return swallow ? nil : Unmanaged.passUnretained(event)
}
