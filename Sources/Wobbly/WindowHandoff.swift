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

    // Only the very same previously hit-tested point may reuse the native window.
    static func canRegrab(anchor: CGPoint?, local: CGPoint, elapsed: Double) -> Bool {
        guard let anchor, elapsed >= 0, elapsed <= 0.25 else { return false }
        return hypot(anchor.x - local.x, anchor.y - local.y) <= 2
    }

    // Include a final outstanding AX move and the native shadow.
    static func cover(native: CGRect, requested: CGPoint) -> CGRect {
        native.union(CGRect(origin: requested, size: native.size)).insetBy(dx: -72, dy: -88).integral
    }

    // A one-pixel intersection isn't a usable window.
    static func reachable(_ frame: CGRect, on screens: [CGRect]) -> Bool {
        let bar = CGRect(origin: frame.origin, size: CGSize(width: frame.width, height: min(32, frame.height)))
        return screens.contains {
            let visible = bar.intersection($0)
            return !visible.isNull && visible.width >= min(96, bar.width) && visible.height >= min(20, bar.height)
        }
    }

    static func safeOrigin(_ frame: CGRect, cursor: CGPoint, screens: [CGRect]) -> CGPoint {
        guard !reachable(frame, on: screens), let first = screens.first else { return frame.origin }
        let screen = screens.first(where: { $0.contains(cursor) }) ?? screens.first(where: { $0.intersects(frame) }) ?? first
        let width = min(160, frame.width, screen.width)
        return CGPoint(x: min(max(frame.minX, screen.minX + width - frame.width), screen.maxX - width),
                       y: min(max(frame.minY, screen.minY), screen.maxY - min(40, screen.height)))
    }

    static func externalMove(from native: CGRect, to current: CGRect?, covered: CGRect, elapsed: Double) -> Bool {
        guard let current, hasMoved(from: native, to: current) else { return false }
        // An outstanding rigid AX move can land just after the first composite.
        return !covered.contains(current) || elapsed > 0.1
    }

    static func hasMoved(from native: CGRect, to current: CGRect?) -> Bool {
        guard let current else { return false }
        return abs(native.minX - current.minX) > 2 || abs(native.minY - current.minY) > 2
    }
}
