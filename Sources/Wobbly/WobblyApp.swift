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
        let instanceLock: SingleInstanceLock
        let relaunching = CommandLine.arguments.contains("--relaunch")
        switch SingleInstanceLock.acquire(allowSameInstanceTakeover: relaunching) {
        case .acquired(let lock):
            instanceLock = lock
        case .alreadyRunningSameInstance:
            DistributedNotificationCenter.default().postNotificationName(
                .wobblyReopenRequested, object: nil, userInfo: nil, deliverImmediately: true)
            return
        case .busy:
            return
        }
        // Build 33 introduced a flag which could silently disable all deformation.
        UserDefaults.standard.removeObject(forKey: "fullMesh")
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(instanceLock) {
            app.run()
        }
    }
}
