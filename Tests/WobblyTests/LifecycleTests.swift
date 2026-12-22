// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ServiceManagement
import XCTest
import WobblyCore
@testable import Wobbly

private final class MockLoginItemBackend: LoginItemBackend {
    var status: SMAppService.Status
    var registerCalls = 0
    var unregisterCalls = 0
    var openSettingsCalls = 0
    var shouldThrow = false

    init(status: SMAppService.Status = .notRegistered) {
        self.status = status
    }

    func register() throws {
        registerCalls += 1
        if shouldThrow { throw NSError(domain: "WobblyTest", code: 1) }
        status = .enabled
    }

    func unregister() throws {
        unregisterCalls += 1
        if shouldThrow { throw NSError(domain: "WobblyTest", code: 2) }
        status = .notRegistered
    }

    func openSystemSettings() {
        openSettingsCalls += 1
    }
}

final class LifecycleTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "io.github.jsgrrchg.Wobbly.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testSettingsPreservedAcrossReinitialization() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let before = Settings(defaults: defaults)
        before.enabled = false
        before.titleBarDrag = false
        before.modifier = .optionCommand
        before.captureMode = .live
        before.shadow = false
        before.preset = .exaggerated
        before.tilesX = 12
        before.tilesY = 10
        before.maximizeEffect = false
        before.resizeEffect = true
        before.loginItemInitialized = true

        // Simulate launching an upgraded binary reading the same UserDefaults domain.
        let after = Settings(defaults: defaults)
        XCTAssertEqual(after.enabled, false)
        XCTAssertEqual(after.titleBarDrag, false)
        XCTAssertEqual(after.modifier, .optionCommand)
        XCTAssertEqual(after.captureMode, .live)
        XCTAssertEqual(after.shadow, false)
        XCTAssertEqual(after.preset, .exaggerated)
        XCTAssertEqual(after.tilesX, 12)
        XCTAssertEqual(after.tilesY, 10)
        XCTAssertEqual(after.maximizeEffect, false)
        XCTAssertEqual(after.resizeEffect, true)
        XCTAssertEqual(after.loginItemInitialized, true)
    }

    func testInstalledBundleEligibilityRejectsDiskImagesTempAndBuildPaths() {
        XCTAssertFalse(LoginItemService.isInstalledAppBundle(url: URL(fileURLWithPath: "/Volumes/Wobbly/Wobbly.app")))
        XCTAssertFalse(LoginItemService.isInstalledAppBundle(url: URL(fileURLWithPath: "/tmp/Wobbly.app")))
        XCTAssertFalse(LoginItemService.isInstalledAppBundle(url: URL(fileURLWithPath: "/private/tmp/Wobbly.app")))
        XCTAssertFalse(LoginItemService.isInstalledAppBundle(
            url: URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/1234/d/Wobbly.app")))
        XCTAssertFalse(LoginItemService.isInstalledAppBundle(
            url: URL(fileURLWithPath: "/opt/wobbly/.build/release/Wobbly")))
    }

    @MainActor
    func testLoginItemRegistersOnceOnFirstLaunchAndRespectsOptOutOnUpgrade() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Create a real bundle path outside NSTemporaryDirectory? Use a local fake bundle
        // inside ~/Library/Caches only temporarily and clean up immediately, or test via a
        // mock bundle dir outside /tmp (~/Library/Caches/wobbly-test-<uuid>/Wobbly.app).
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let testRoot = caches.appendingPathComponent("wobbly-lifecycle-test-\(UUID().uuidString)")
        let fakeApp = testRoot.appendingPathComponent("Wobbly.app")
        let contents = fakeApp.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        defer { try? FileManager.default.removeItem(at: testRoot) }

        XCTAssertTrue(LoginItemService.isInstalledAppBundle(url: fakeApp))

        let settings = Settings(defaults: defaults)
        let backend = MockLoginItemBackend(status: .notRegistered)
        let service = LoginItemService(backend: backend, bundleURL: fakeApp)

        // First launch registers automatically.
        let firstState = service.registerOnFirstLaunchIfNeeded(settings: settings)
        XCTAssertEqual(firstState, .enabled)
        XCTAssertEqual(backend.registerCalls, 1)
        XCTAssertTrue(settings.loginItemInitialized)

        // User turns Launch at Login off.
        XCTAssertTrue(service.setEnabled(false, settings: settings))
        XCTAssertEqual(service.state, .notRegistered)
        XCTAssertEqual(backend.unregisterCalls, 1)

        // Subsequent launch / upgrade must NOT force re-registration.
        let afterUpgrade = service.registerOnFirstLaunchIfNeeded(settings: settings)
        XCTAssertEqual(afterUpgrade, .notRegistered)
        XCTAssertEqual(backend.registerCalls, 1)

        // Requires approval maps cleanly and opens Login Items settings.
        backend.status = .requiresApproval
        XCTAssertEqual(service.state, .requiresApproval)
        service.openSystemSettings()
        XCTAssertEqual(backend.openSettingsCalls, 1)
    }

    func testInstanceIdentityEncodingAndUpgradeDetection() throws {
        let v1 = InstanceIdentity(pid: 1234, version: "0.3.2", build: "45", inode: 999111, bundlePath: "/Applications/Wobbly.app")
        let parsed = try XCTUnwrap(InstanceIdentity.parse(v1.encoded()))
        XCTAssertEqual(parsed, v1)

        let sameBinary = InstanceIdentity(pid: 5678, version: "0.3.2", build: "45", inode: 999111, bundlePath: "/Applications/Wobbly.app")
        XCTAssertFalse(v1.isReplacedBy(sameBinary))

        let upgradedInode = InstanceIdentity(pid: 5678, version: "0.3.2", build: "45", inode: 999222, bundlePath: "/Applications/Wobbly.app")
        XCTAssertTrue(v1.isReplacedBy(upgradedInode))

        let upgradedBuild = InstanceIdentity(pid: 5678, version: "0.3.2", build: "46", inode: 999111, bundlePath: "/Applications/Wobbly.app")
        XCTAssertTrue(v1.isReplacedBy(upgradedBuild))
    }

    @MainActor
    func testSingleInstanceLockDistinguishesSameBinaryFromUpgradeHandoff() throws {
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wobbly-lock-test-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: lockURL) }

        let oldID = InstanceIdentity(pid: 1001, version: "0.3.2", build: "45", inode: 100, bundlePath: "/Applications/Wobbly.app")
        var heldLock: SingleInstanceLock?
        switch SingleInstanceLock.acquire(at: lockURL, identity: oldID, bundleIdentifier: nil) {
        case .acquired(let lock):
            heldLock = lock
        default:
            return XCTFail("Expected initial lock acquisition to succeed")
        }
        XCTAssertNotNil(heldLock)

        // Same binary launching again must NOT terminate the running instance.
        var terminateCalls = 0
        let sameID = InstanceIdentity(pid: 1002, version: "0.3.2", build: "45", inode: 100, bundlePath: "/Applications/Wobbly.app")
        switch SingleInstanceLock.acquire(at: lockURL, identity: sameID, bundleIdentifier: nil, terminateExisting: { _ in
            terminateCalls += 1
            return true
        }) {
        case .alreadyRunningSameInstance:
            break
        default:
            XCTFail("Expected .alreadyRunningSameInstance when same binary relaunches")
        }
        XCTAssertEqual(terminateCalls, 0)

        // Upgraded binary launching terminates the old instance and acquires the lock cleanly.
        let newID = InstanceIdentity(pid: 1003, version: "0.3.2", build: "46", inode: 200, bundlePath: "/Applications/Wobbly.app")
        var terminatedPID: pid_t?
        switch SingleInstanceLock.acquire(at: lockURL, identity: newID, bundleIdentifier: nil, terminateExisting: { pid in
            terminatedPID = pid
            heldLock = nil // Simulate old process exiting and releasing flock
            return true
        }, timeoutSeconds: 1.0) {
        case .acquired(let newLock):
            XCTAssertEqual(terminatedPID, 1001)
            _ = newLock
        default:
            XCTFail("Expected upgraded binary to take over lock cleanly")
        }
    }
}
