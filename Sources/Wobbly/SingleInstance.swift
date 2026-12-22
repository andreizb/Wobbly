// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Darwin
import Foundation

extension Notification.Name {
    static let wobblyReopenRequested = Notification.Name("io.github.jsgrrchg.Wobbly.reopen")
}

struct InstanceIdentity: Equatable, Sendable {
    let pid: pid_t
    let version: String
    let build: String
    let inode: UInt64
    let bundlePath: String

    func encoded() -> String {
        "pid=\(pid)\nversion=\(version)\nbuild=\(build)\ninode=\(inode)\nbundle=\(bundlePath)\n"
    }

    static func parse(_ text: String) -> InstanceIdentity? {
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let value = String(line[line.index(after: eq)...])
            fields[key] = value
        }
        guard let pidText = fields["pid"], let pid = pid_t(pidText), pid > 0,
              let inodeText = fields["inode"], let inode = UInt64(inodeText) else {
            return nil
        }
        return InstanceIdentity(
            pid: pid,
            version: fields["version"] ?? "",
            build: fields["build"] ?? "",
            inode: inode,
            bundlePath: fields["bundle"] ?? ""
        )
    }

    /// True when the newly launched binary differs from the already-running instance
    /// (for example after replacing `/Applications/Wobbly.app` during an upgrade).
    func isReplacedBy(_ incoming: InstanceIdentity) -> Bool {
        if inode != 0 && incoming.inode != 0 && inode != incoming.inode { return true }
        if !build.isEmpty && !incoming.build.isEmpty && build != incoming.build { return true }
        if !version.isEmpty && !incoming.version.isEmpty && version != incoming.version { return true }
        if !bundlePath.isEmpty && !incoming.bundlePath.isEmpty && bundlePath != incoming.bundlePath { return true }
        return false
    }

    static func current(bundle: Bundle = .main, pid: pid_t = getpid()) -> InstanceIdentity {
        let info = bundle.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        let bundlePath = bundle.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        var inode: UInt64 = 0
        if let execPath = bundle.executablePath {
            var st = stat()
            if stat(execPath, &st) == 0 {
                inode = UInt64(st.st_ino)
            }
        }
        return InstanceIdentity(pid: pid, version: version, build: build, inode: inode, bundlePath: bundlePath)
    }
}

/// Coordinates a single active Wobbly instance per user session.
/// - Same binary relaunched: notifies the running instance to surface itself and exits cleanly.
/// - Replaced/upgraded binary launched while an older version is still running: gracefully
///   terminates the older Wobbly process, acquires the lock, and takes over seamlessly.
final class SingleInstanceLock {
    enum Acquisition {
        case acquired(SingleInstanceLock)
        case alreadyRunningSameInstance
        case busy
    }

    private let fd: Int32

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close(fd)
    }

    static func defaultURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("io.github.jsgrrchg.Wobbly.input.lock")
    }

    @MainActor
    static func acquire(
        at url: URL = defaultURL(),
        identity: InstanceIdentity = .current(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        allowSameInstanceTakeover: Bool = false,
        terminateExisting: ((pid_t) -> Bool)? = nil,
        timeoutSeconds: TimeInterval = 4.0
    ) -> Acquisition {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .busy }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            writeIdentity(identity, to: fd)
            return .acquired(SingleInstanceLock(fd: fd))
        }

        let existing = readIdentity(from: fd)
        if let existing, existing.pid != identity.pid,
           (allowSameInstanceTakeover || existing.isReplacedBy(identity)) {
            let stopper = terminateExisting ?? { pid in
                guard let running = NSRunningApplication(processIdentifier: pid),
                      bundleIdentifier == nil || running.bundleIdentifier == bundleIdentifier else {
                    return false
                }
                return running.terminate()
            }
            if stopper(existing.pid) {
                let deadline = Date().addingTimeInterval(timeoutSeconds)
                while Date() < deadline {
                    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                        writeIdentity(identity, to: fd)
                        return .acquired(SingleInstanceLock(fd: fd))
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            close(fd)
            return .busy
        }

        close(fd)
        return .alreadyRunningSameInstance
    }

    private static func writeIdentity(_ identity: InstanceIdentity, to fd: Int32) {
        let data = Data(identity.encoded().utf8)
        ftruncate(fd, 0)
        lseek(fd, 0, SEEK_SET)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, raw.count)
        }
    }

    private static func readIdentity(from fd: Int32) -> InstanceIdentity? {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = pread(fd, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let text = String(decoding: buffer.prefix(count), as: UTF8.self)
        return InstanceIdentity.parse(text)
    }
}
