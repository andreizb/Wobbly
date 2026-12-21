// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics

enum WindowHandoff {
    static func isLayoutChord(_ flags: CGEventFlags) -> Bool {
        flags.contains([.maskSecondaryFn, .maskControl])
    }

    // A one-pixel intersection at the parking point isn't a usable window.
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

    static func externalMove(from parked: CGRect, to current: CGRect?, screens: [CGRect]) -> Bool {
        guard let current, !reachable(parked, on: screens), reachable(current, on: screens) else { return false }
        return hasMoved(from: parked, to: current)
    }

    static func hasMoved(from parked: CGRect, to current: CGRect?) -> Bool {
        guard let current else { return false }
        return abs(parked.minX - current.minX) > 2 || abs(parked.minY - current.minY) > 2
    }
}
