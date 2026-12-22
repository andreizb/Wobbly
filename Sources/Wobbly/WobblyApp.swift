// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit

@main
struct WobblyApp {
    @MainActor
    static func main() {
        let probe = CommandLine.arguments.contains("--verify-mesh")
        guard !probe || CGMainDisplayID() != 0 else {
            print("A logged-in display is required for the mesh test.")
            exit(2)
        }
        let app = NSApplication.shared
        if probe {
            app.setActivationPolicy(.accessory)
            exit(MeshCheck.run() ? 0 : 1)
        }
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("io.github.jsgrrchg.Wobbly.input.lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { close(fd) }
        // Build 33 introduced a flag which could silently disable all deformation.
        UserDefaults.standard.removeObject(forKey: "fullMesh")
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
