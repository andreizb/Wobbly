# Wobbly for macOS

Compiz-style wobbly windows for macOS. Drag a window and it deforms elastically at up to 120 Hz, then settles smoothly at the destination. Optional effects also play when a window is maximized or resized.

This fork uses Metal rendering, live ScreenCaptureKit window content, native window shadows, calibrated per-window translucency and blur matching, and zero third-party package dependencies. Like upstream, it uses the private Accessibility function `_AXUIElementGetWindow` to match window IDs.

## Install or Upgrade

Install or upgrade `/Applications/Wobbly.app` directly with a single command:

```sh
curl -fsSL https://raw.githubusercontent.com/andreizb/wobbly-macos/main/install.sh | bash
```

What the installer does:

- Requires **macOS 14.0 or later** (Apple Silicon or Intel) and **Xcode Command Line Tools** (or Xcode). No Homebrew, `sudo`, separate helper installers, or manual configuration.
- Resolves the target commit once, downloads and validates the GitHub source archive in a private temporary directory, builds a self-contained `Wobbly.app`, verifies its code signature and Metal rendering probe, and atomically installs or swaps `/Applications/Wobbly.app`.
- **Upgrades cleanly:** preserves all saved `UserDefaults` preferences, keeps your existing code-signing identity when present in Keychain (so macOS preserves Accessibility and Screen Recording permissions across upgrades), stops the running instance safely, and rolls back automatically if verification fails.
- Removes every temporary download, source copy, build output, and compiler cache on exit, error, or interruption. No persistent checkout is left behind.

### Audited / Pinned Commit Install & Options

To inspect the script and pin an exact 40-character commit SHA from the GitHub Commits page:

```sh
ref=REPLACE_WITH_COMMIT_SHA
curl --disable --fail --show-error --location --proto '=https' --proto-redir '=https' \
  "https://raw.githubusercontent.com/andreizb/wobbly-macos/$ref/install.sh" -o ./install.sh
less ./install.sh
WOBBLY_REF="$ref" bash ./install.sh
```

Useful installer flags (can also be passed via `curl -fsSL … | bash -s -- <flags>`):

| Command | Action |
|---|---|
| `--verify` | Verify `/Applications/Wobbly.app` (bundle layout, signature, architecture, running state) without modifying it. |
| `--check` | Run the repository cleanliness audit, installer unit tests, and full Swift test suite in a temporary workspace without installing. |
| `--uninstall` | Stop Wobbly and remove `/Applications/Wobbly.app` (preserves preferences; add `--purge-preferences` to remove them). |
| `--universal` | Build a universal `arm64 + x86_64` bundle instead of the host architecture. |
| `--sign-identity "<name>"` | Sign with a specific Keychain identity (for example `Developer ID Application: …`) or `-` for ad-hoc. |

When signed with a `Developer ID Application` identity, setting `WOBBLY_NOTARIZE=1` along with `NOTARY_KEYCHAIN_PROFILE` (or `APPLE_ID`, `APPLE_TEAM_ID`, and `APPLE_APP_SPECIFIC_PASSWORD`) also notarizes and staples `Wobbly.app` via `xcrun notarytool` and `xcrun stapler`.

## First Launch & Permissions

On first launch, Wobbly opens a native macOS Setup Assistant if required permissions are not yet granted, and automatically registers **Launch at Login** via Apple's native `SMAppService.mainApp` API (which you can toggle anytime in the menu bar or **System Settings → General → Login Items & Extensions**). Subsequent launches and upgrades start quietly in the menu bar once permissions are granted.

| Permission | Why |
|---|---|
| Accessibility | Detect window drags and restore windows smoothly at the drop destination. |
| Screen Recording | Capture live window frames and backdrop pixels in memory only during drags (nothing is saved to disk). |

## Usage

- Drag from the title bar, or hold the configured shortcut (`⌃⌘` by default) and drag from anywhere inside a window.
- Click the wave icon (`water.waves`) in the menu bar for presets, physics and mesh sliders, capture mode (`Automatic`, `Live`, `Snapshot`), maximize/resize effects, **Launch at Login**, and **Permissions & Setup…**.
- When capture or presentation cannot proceed, Wobbly falls back cleanly to native macOS window movement.

## Local Development

```sh
swift test -c release
WOBBLY_SOURCE_DIR="$PWD" bash install.sh --check
scripts/build-app.sh
```

Run `WOBBLY_BENCH=1 swift test -c release --filter PerformanceTests` for the CPU mesh benchmark, or run the built executable with `--verify-mesh` in a logged-in macOS graphical session to execute the Metal offscreen and presentation checks.

## Credits

- The wobbly model comes from the Compiz wobbly plugin by David Reveman (Novell), with the spring model by Kristian Høgsberg.
- The physics, presets, and resize effect are ported from the GNOME Shell extension [Compiz windows effect](https://github.com/hermes83/compiz-windows-effect) by Mauro Pepe.
- The window-masking approach builds on ideas from [AeroSpace](https://github.com/nikitabobko/AeroSpace).

## License

Wobbly is licensed under the [GNU General Public License v3.0 or later](LICENSE). The resize effect is ported from Compiz windows effect, which is GPL-3.0-or-later, so Wobbly is a derivative work under the same license. Third-party notices are in [NOTICE](NOTICE).
