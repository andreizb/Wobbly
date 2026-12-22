// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Foundation

/// Native macOS first-launch and permissions setup window.
/// Shown automatically only when required permissions are not yet granted;
/// never interrupts upgrades or repeat launches once configured.
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let settings: Settings
    private let loginItem: LoginItemService
    private let onPermissionsChanged: () -> Void

    private var pollTimer: Timer?
    private var requestedScreenCapture = false
    private var autoCloseScheduled = false

    private let accessibilityBadge = NSImageView()
    private let accessibilityStatus = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton(title: "Grant Access…", target: nil, action: nil)

    private let screenBadge = NSImageView()
    private let screenStatus = NSTextField(labelWithString: "")
    private let screenButton = NSButton(title: "Grant Access…", target: nil, action: nil)
    private let relaunchButton = NSButton(title: "Relaunch Wobbly", target: nil, action: nil)

    private let loginBadge = NSImageView()
    private let loginStatus = NSTextField(labelWithString: "")
    private let loginSwitch = NSSwitch()
    private let loginApproveButton = NSButton(title: "Open Login Items…", target: nil, action: nil)

    private let doneButton = NSButton(title: "Continue in Menu Bar", target: nil, action: nil)

    init(settings: Settings, loginItem: LoginItemService, onPermissionsChanged: @escaping () -> Void) {
        self.settings = settings
        self.loginItem = loginItem
        self.onPermissionsChanged = onPermissionsChanged

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 472, height: 376),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Wobbly Setup"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()

        super.init(window: window)
        window.delegate = self
        buildUI()
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        autoCloseScheduled = false
        refresh()
        startPolling()
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
    }

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(autoCloseIfReady: true) }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func buildUI() {
        guard let window else { return }

        let background = NSVisualEffectView(frame: window.contentRect(forFrameRect: window.frame))
        background.material = .windowBackground
        background.blendingMode = .behindWindow
        background.state = .active
        window.contentView = background

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 16
        root.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: background.topAnchor, constant: 28),
            root.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -24),
            root.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -20),
        ])

        // Header
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 14

        let iconView = NSImageView()
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 52),
            iconView.heightAnchor.constraint(equalToConstant: 52),
        ])

        let titleStack = NSStackView()
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 3

        let title = NSTextField(labelWithString: "Welcome to Wobbly")
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        let subtitle = NSTextField(wrappingLabelWithString: "Wobbly runs quietly in your menu bar. Grant the two macOS permissions below so windows can deform smoothly during drags.")
        subtitle.font = .systemFont(ofSize: 12.5)
        subtitle.textColor = .secondaryLabelColor
        titleStack.addArrangedSubview(title)
        titleStack.addArrangedSubview(subtitle)

        header.addArrangedSubview(iconView)
        header.addArrangedSubview(titleStack)
        root.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Permission & Login Item cards
        accessibilityButton.target = self
        accessibilityButton.action = #selector(grantAccessibility)
        accessibilityButton.bezelStyle = .rounded

        screenButton.target = self
        screenButton.action = #selector(grantScreenCapture)
        screenButton.bezelStyle = .rounded

        relaunchButton.target = self
        relaunchButton.action = #selector(relaunchApp)
        relaunchButton.bezelStyle = .rounded
        relaunchButton.isHidden = true

        loginSwitch.target = self
        loginSwitch.action = #selector(toggleLoginItem)

        loginApproveButton.target = self
        loginApproveButton.action = #selector(openLoginItems)
        loginApproveButton.bezelStyle = .rounded
        loginApproveButton.isHidden = true

        let cards = NSStackView()
        cards.orientation = .vertical
        cards.alignment = .leading
        cards.spacing = 10
        cards.translatesAutoresizingMaskIntoConstraints = false

        let axCard = makeCard(
            badge: accessibilityBadge,
            title: "Accessibility",
            detail: "Detects window drags and restores windows at the drop point.",
            status: accessibilityStatus,
            trailingViews: [accessibilityButton]
        )
        let scCard = makeCard(
            badge: screenBadge,
            title: "Screen Recording",
            detail: "Captures live window pixels and translucency in memory only.",
            status: screenStatus,
            trailingViews: [relaunchButton, screenButton]
        )
        let loginCard = makeCard(
            badge: loginBadge,
            title: "Start at Login",
            detail: "Registers Wobbly with macOS Login Items so it starts automatically.",
            status: loginStatus,
            trailingViews: [loginApproveButton, loginSwitch]
        )

        for card in [axCard, scCard, loginCard] {
            cards.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: cards.widthAnchor).isActive = true
        }
        root.addArrangedSubview(cards)
        cards.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Footer
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 12

        let hint = NSTextField(labelWithString: "Look for the wave icon in your menu bar.")
        hint.font = .systemFont(ofSize: 11.5)
        hint.textColor = .tertiaryLabelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        doneButton.target = self
        doneButton.action = #selector(dismissWindow)
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"

        footer.addArrangedSubview(hint)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(doneButton)
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    private func makeCard(
        badge: NSImageView,
        title: String,
        detail: String,
        status: NSTextField,
        trailingViews: [NSView]
    ) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderWidth = 1
        box.borderColor = NSColor.separatorColor.withAlphaComponent(0.35)
        box.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.55)
        box.contentViewMargins = NSSize(width: 12, height: 10)

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false

        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 22),
            badge.heightAnchor.constraint(equalToConstant: 22),
        ])

        let textCol = NSStackView()
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 2

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .firstBaseline
        titleRow.spacing = 6

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        status.font = .systemFont(ofSize: 11.5, weight: .medium)
        titleRow.addArrangedSubview(titleLabel)
        titleRow.addArrangedSubview(status)

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor

        textCol.addArrangedSubview(titleRow)
        textCol.addArrangedSubview(detailLabel)
        textCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let actions = NSStackView(views: trailingViews)
        actions.orientation = .horizontal
        actions.spacing = 6
        actions.setContentHuggingPriority(.required, for: .horizontal)

        row.addArrangedSubview(badge)
        row.addArrangedSubview(textCol)
        row.addArrangedSubview(actions)

        let container = NSView()
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        box.contentView = container
        return box
    }

    func refresh(autoCloseIfReady: Bool = false) {
        let axGranted = Permissions.accessibilityGranted(prompt: false)
        let scGranted = Permissions.screenCaptureGranted
        let loginState = loginItem.state

        configureBadge(accessibilityBadge, granted: axGranted, fallbackSymbol: "hand.raised.circle")
        accessibilityStatus.stringValue = axGranted ? "Granted" : "Required"
        accessibilityStatus.textColor = axGranted ? .systemGreen : .systemOrange
        accessibilityButton.isHidden = axGranted

        configureBadge(screenBadge, granted: scGranted, fallbackSymbol: "rectangle.dashed.badge.record")
        if scGranted {
            screenStatus.stringValue = "Granted"
            screenStatus.textColor = .systemGreen
            screenButton.isHidden = true
            relaunchButton.isHidden = true
        } else if requestedScreenCapture {
            screenStatus.stringValue = "Relaunch may be needed after enabling"
            screenStatus.textColor = .systemOrange
            screenButton.isHidden = false
            relaunchButton.isHidden = false
        } else {
            screenStatus.stringValue = "Required"
            screenStatus.textColor = .systemOrange
            screenButton.isHidden = false
            relaunchButton.isHidden = true
        }

        switch loginState {
        case .enabled:
            configureBadge(loginBadge, granted: true, fallbackSymbol: "power.circle")
            loginStatus.stringValue = "Enabled"
            loginStatus.textColor = .systemGreen
            loginSwitch.state = .on
            loginSwitch.isEnabled = true
            loginSwitch.isHidden = false
            loginApproveButton.isHidden = true
        case .requiresApproval:
            configureBadge(loginBadge, granted: false, fallbackSymbol: "exclamationmark.circle")
            loginStatus.stringValue = "Approval Needed in System Settings"
            loginStatus.textColor = .systemOrange
            loginSwitch.state = .on
            loginSwitch.isEnabled = true
            loginSwitch.isHidden = true
            loginApproveButton.isHidden = false
        case .notRegistered:
            configureBadge(loginBadge, granted: false, fallbackSymbol: "power.circle")
            loginStatus.stringValue = "Off"
            loginStatus.textColor = .secondaryLabelColor
            loginSwitch.state = .off
            loginSwitch.isEnabled = true
            loginSwitch.isHidden = false
            loginApproveButton.isHidden = true
        case .unavailable:
            configureBadge(loginBadge, granted: false, fallbackSymbol: "power.circle")
            loginStatus.stringValue = "Install in Applications to enable"
            loginStatus.textColor = .secondaryLabelColor
            loginSwitch.state = .off
            loginSwitch.isEnabled = false
            loginSwitch.isHidden = false
            loginApproveButton.isHidden = true
        }

        let allReady = axGranted && scGranted
        doneButton.title = allReady ? "Done" : "Continue in Menu Bar"
        if allReady {
            onPermissionsChanged()
            if autoCloseIfReady && !autoCloseScheduled && window?.isVisible == true {
                autoCloseScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self, Permissions.accessibilityGranted(prompt: false), Permissions.screenCaptureGranted else { return }
                    self.close()
                }
            }
        }
    }

    private func configureBadge(_ view: NSImageView, granted: Bool, fallbackSymbol: String) {
        let name = granted ? "checkmark.circle.fill" : fallbackSymbol
        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        view.contentTintColor = granted ? .systemGreen : .secondaryLabelColor
    }

    @objc private func grantAccessibility() {
        _ = Permissions.accessibilityGranted(prompt: true)
        Permissions.openPrivacySettings("Privacy_Accessibility")
        refresh()
    }

    @objc private func grantScreenCapture() {
        requestedScreenCapture = true
        CGRequestScreenCaptureAccess()
        Permissions.openPrivacySettings("Privacy_ScreenCapture")
        refresh()
    }

    @objc private func toggleLoginItem() {
        let enable = loginSwitch.state == .on
        _ = loginItem.setEnabled(enable, settings: settings)
        refresh()
    }

    @objc private func openLoginItems() {
        loginItem.openSystemSettings()
    }

    @objc private func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["--relaunch"]
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in }
    }

    @objc private func dismissWindow() {
        close()
    }
}
