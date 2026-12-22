# Wobbly for macOS

Compiz-style wobbly windows for macOS. Drag a window and it deforms elastically, then settles at the destination. Optional effects also play when a window is maximized or resized.

This fork explores responsive Metal rendering, live window content, native window shadows, and translucent window materials. It has no third-party package dependencies. Like upstream, it uses the private Accessibility function `_AXUIElementGetWindow` to match window IDs.

**Development snapshot:** The current changes are experimental. Automated tests cover mesh physics, capture geometry, frame composition, and drag state transitions. Real-window responsiveness, visual fidelity, translucent materials and multi-display behavior still need on-device verification. This is not a new binary release.

## Usage

- Drag from the title bar, or hold the configured shortcut (⌃⌘ by default) and drag from anywhere.
- The menu bar icon provides presets, physics and mesh controls, capture modes, optional resize and maximize effects, and the latest drag measurement.
- Automatic (default), Live and Snapshot determine whether to request live window content. Capture availability and thermal conditions can affect the result.

The effect uses ScreenCaptureKit and Metal. It attempts to mask the original window with a captured backdrop and draw the deforming window and its shadow as a single composition. The original window is placed at the destination during restoration. When capture or presentation fails, the controller falls back to native movement. Translucent materials use an estimated appearance and are not guaranteed to match macOS exactly.

The numeric last-drag report stored locally includes capture and presentation durations, frame counts, and fallback status. It is not a measurement of physical display latency.

## Permissions

| Permission | Why |
|---|---|
| Accessibility | Identify and move windows and coordinate mouse gestures. |
| Screen Recording | Capture window content and backdrop pixels for the animation. |

## Building

Requires macOS 14 or later and Xcode 26 or later.

```sh
swift build
swift test -c release
scripts/build-app.sh
```

The build script packages `build/Wobbly.app` and signs it with an Apple Development identity if available, or with `SIGN_IDENTITY` when specified. Otherwise it uses ad-hoc signing. It does not install the application.

Run `WOBBLY_BENCH=1 swift test -c release --filter PerformanceTests` for the optional CPU mesh benchmark. A logged-in display is required for the packaged executable's `--verify-mesh` rendering probe. Neither test establishes real-window input-to-display latency. Check actual drags, graceful fallback, release position, visual transitions, and display crossings before distributing a new release.

## Credits

- The wobbly model comes from the Compiz wobbly plugin by David Reveman (Novell), with the spring model by Kristian Høgsberg.
- The physics, presets and resize effect are ported from the GNOME Shell extension [Compiz windows effect](https://github.com/hermes83/compiz-windows-effect) by Mauro Pepe.
- The trick for hiding the real window comes from [AeroSpace](https://github.com/nikitabobko/AeroSpace).

## License

Wobbly is licensed under the [GNU General Public License v3.0 or later](LICENSE). The resize effect is ported from Compiz windows effect, which is GPL-3.0-or-later, so Wobbly is a derivative work under the same license. Third-party notices are in [NOTICE](NOTICE).
