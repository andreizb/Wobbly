// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Foundation
import ServiceManagement

enum LoginItemState: Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case unavailable
}

protocol LoginItemBackend {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

struct SystemLoginItemBackend: LoginItemBackend {
    var status: SMAppService.Status { SMAppService.mainApp.status }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Manages native background/login registration via `SMAppService.mainApp`.
/// Never registers non-bundle binaries, temporary test builds, or mounted disk images.
@MainActor
final class LoginItemService {
    private let backend: LoginItemBackend
    private let bundleURL: URL

    init(backend: LoginItemBackend = SystemLoginItemBackend(),
         bundleURL: URL = Bundle.main.bundleURL) {
        self.backend = backend
        self.bundleURL = bundleURL
    }

    /// True only when running from a persistent `.app` bundle (e.g. `/Applications/Wobbly.app`).
    nonisolated static func isInstalledAppBundle(url: URL = Bundle.main.bundleURL) -> Bool {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.pathExtension == "app" else { return false }
        let path = resolved.path
        if path.hasPrefix("/Volumes/") || path.hasPrefix("/private/tmp/") || path.hasPrefix("/tmp/") {
            return false
        }
        if path.contains("/AppTranslocation/") || path.contains("/.build/") {
            return false
        }
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        if !tempRoot.isEmpty && path.hasPrefix(tempRoot) {
            return false
        }
        let plist = resolved.appendingPathComponent("Contents/Info.plist")
        return FileManager.default.isReadableFile(atPath: plist.path)
    }

    var isEligibleForRegistration: Bool {
        Self.isInstalledAppBundle(url: bundleURL)
    }

    var state: LoginItemState {
        guard isEligibleForRegistration else { return .unavailable }
        switch backend.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .notRegistered
        case .notFound:
            return .unavailable
        @unknown default:
            return .unavailable
        }
    }

    /// On first launch of an installed `.app` bundle, register once with Login Items.
    /// Upgrades and subsequent launches preserve the user's choice even if disabled.
    @discardableResult
    func registerOnFirstLaunchIfNeeded(settings: Settings) -> LoginItemState {
        guard isEligibleForRegistration else { return .unavailable }
        guard !settings.loginItemInitialized else { return state }
        settings.loginItemInitialized = true
        if state == .notRegistered {
            try? backend.register()
        }
        return state
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, settings: Settings) -> Bool {
        guard isEligibleForRegistration else { return false }
        settings.loginItemInitialized = true
        do {
            if enabled {
                try backend.register()
            } else {
                try backend.unregister()
            }
            return true
        } catch {
            NSLog("Wobbly: login item update failed: %@", error.localizedDescription)
            return false
        }
    }

    func openSystemSettings() {
        backend.openSystemSettings()
    }
}
