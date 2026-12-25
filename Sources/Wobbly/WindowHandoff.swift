// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics

enum WindowHandoff {
    // Fn-Control by itself does not own the gesture. Preserve Control-click menus,
    // Command-dragging toolbar items and other modified clicks.
    static func permitsTitleDrag(_ flags: CGEventFlags) -> Bool {
        let modifiers = flags.intersection(DragModifier.relevantFlags)
        return modifiers.isEmpty || (modifiers == .maskControl && flags.contains(.maskSecondaryFn))
    }

    static func isLayoutChord(_ flags: CGEventFlags) -> Bool {
        flags.contains([.maskSecondaryFn, .maskControl])
    }

    /// The modifiers alone are never a command. Match only macOS layout hotkeys.
    static func isLayoutCommand(_ flags: CGEventFlags, keyCode: Int64) -> Bool {
        guard isLayoutChord(flags), !flags.contains(.maskCommand) else { return false }
        switch keyCode {
        case 8, 3, 15, 123...126: return true  // C, F, R, arrows
        default: return false
        }
    }

    static func isCandidate(_ point: CGPoint, in frame: CGRect) -> Bool {
        frame.contains(point) && point.y - frame.minY <= 120
    }

    static func sameSize(_ current: CGRect, _ initial: CGRect) -> Bool {
        abs(current.width - initial.width) < 1 && abs(current.height - initial.height) < 1
    }

    /// A press becomes a drag only after at least one point of pointer movement.
    /// No ScreenCaptureKit work starts before that, so hovering, plain clicks,
    /// and settings or toolbar tab presses never begin a capture.
    struct DragStartGate {
        private var origin: CGPoint?
        private var started = false

        mutating func press(at point: CGPoint) {
            origin = point
            started = false
        }

        mutating func moved(to point: CGPoint) -> Bool {
            if started { return true }
            guard let origin, hypot(point.x - origin.x, point.y - origin.y) >= 1 else { return false }
            started = true
            return true
        }

        mutating func release() {
            origin = nil
            started = false
        }
    }

    static func dragOrigin(cursor: CGPoint, grip: CGPoint) -> CGPoint {
        CGPoint(x: (cursor.x - grip.x).rounded(), y: (cursor.y - grip.y).rounded())
    }

    /// An unreachable title alone does not mean the body disappeared, e.g.
    /// when a user grabs a toolbar and moves it above the visible frame.
    static func atParkingPosition(_ frame: CGRect, on screens: [CGRect]) -> Bool {
        guard !screens.isEmpty, !frame.isEmpty else { return false }
        return screens.allSatisfy {
            let overlap = frame.intersection($0)
            return overlap.isNull || overlap.width <= 2 || overlap.height <= 2
        }
    }

    static func reachable(_ frame: CGRect, on screens: [CGRect]) -> Bool {
        let bar = CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: min(32, frame.height)))
        return screens.contains {
            let visible = bar.intersection($0)
            return !visible.isNull && visible.width >= min(96, bar.width) && visible.height >= min(20, bar.height)
        }
    }

    // Keep a reachable grab on its current screen. Never teleport a window to
    // a distant display merely because the pointer crossed a gap in the layout.
    static func safeOrigin(_ frame: CGRect, cursor: CGPoint, screens: [CGRect]) -> CGPoint {
        guard !reachable(frame, on: screens), let first = screens.first else { return frame.origin }
        let screen = screens.first(where: { $0.contains(cursor) }) ?? screens.min { a, b in
            func distance(_ rect: CGRect) -> CGFloat {
                let x = min(max(cursor.x, rect.minX), rect.maxX)
                let y = min(max(cursor.y, rect.minY), rect.maxY)
                return hypot(cursor.x - x, cursor.y - y)
            }
            return distance(a) < distance(b)
        } ?? first
        let width = min(160, frame.width, screen.width)
        return CGPoint(x: min(max(frame.minX, screen.minX + width - frame.width), screen.maxX - width),
                       y: min(max(frame.minY, screen.minY), screen.maxY - min(40, screen.height)))
    }

    static func hasMoved(from native: CGRect, to current: CGRect?) -> Bool {
        guard let current else { return false }
        return abs(native.minX - current.minX) > 2 || abs(native.minY - current.minY) > 2
    }
}
