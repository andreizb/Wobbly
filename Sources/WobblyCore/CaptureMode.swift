// Wobbly — Compiz-style wobbly windows for macOS
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import os

public enum CaptureMode: String, CaseIterable {
    case automatic, live, snapshot

    /// Limit capture bandwidth independently of the display link driving the mesh.
    public func framesPerSecond(pixels: Int, lowPower: Bool, hot: Bool) -> Int32? {
        guard pixels > 0, self != .snapshot else { return nil }
        if self == .automatic {
            guard !lowPower, !hot, pixels <= 12_000_000 else { return nil }
            if pixels > 4_000_000 { return 30 }
        }
        return 60
    }
}

/// Single-slot handoff. A slow display must never queue a history of screen surfaces.
public final class LatestFrame<Frame: Sendable>: Sendable {
    private let slot = OSAllocatedUnfairLock<Frame?>(initialState: nil)

    public init() {}

    public func publish(_ frame: Frame) {
        slot.withLock { $0 = frame }
    }

    public func take() -> Frame? {
        slot.withLock { frame in
            defer { frame = nil }
            return frame
        }
    }
}
