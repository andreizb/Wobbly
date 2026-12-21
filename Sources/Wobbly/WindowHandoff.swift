// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics

enum WindowHandoff {
    static func isLayoutChord(_ flags: CGEventFlags) -> Bool {
        flags.contains([.maskSecondaryFn, .maskControl])
    }

    static func hasMoved(from parked: CGRect, to current: CGRect?) -> Bool {
        guard let current else { return false }
        return abs(parked.minX - current.minX) > 2 || abs(parked.minY - current.minY) > 2
    }
}
