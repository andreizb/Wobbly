# Wobbly

Compiz-style wobbly windows for macOS. Drag a window and it wobbles like jelly, then settles where you drop it. Optional effects also play when a window is maximized or resized.

This fork adds live window content during drags and leaves toolbar customization to the app. It has no third-party package dependencies. Like upstream, it uses the private Accessibility function `_AXUIElementGetWindow` to match window IDs.

https://github.com/user-attachments/assets/40bc5530-d253-4d47-bc57-3eccdac83d70

## Installing

Requires macOS 14 or later, on Apple Silicon or Intel.

Build this fork from source using the instructions below. Upstream releases do not include these changes.

## Usage

- **Drag from the title bar** as usual, or
- **Hold the shortcut** (⌃⌘ by default) and drag a window from anywhere.

The menu bar icon lets you pick a preset (Subtle, Realistic, Exaggerated, Extreme), fine-tune friction, spring, speedup, mass and mesh density, and toggle the shadow and the maximize and resize effects.

### Window Content

Choose a mode from the menu bar. Changes apply to the next drag.

- **Automatic** requests up to 60 fps for buffers up to 4 megapixels and 30 fps up to 12 megapixels, including shadow padding. Larger captures, Low Power Mode and serious or critical thermal pressure use a snapshot.
- **Live** requests up to 60 fps even on large displays. It can use more power and memory.
- **Snapshot** (default) keeps the window content still while the mesh animates.

Drags start with a screenshot. After 90 ms the app can start a video-only ScreenCaptureKit stream for that window. If no usable frame arrives, the screenshot stays visible. Resize and maximize effects use screenshots. The animation follows the cursor's display refresh rate independently of capture speed.

### Responsiveness

After the pointer pauses for 20 ms, Wobbly checks the title bar via Accessibility without capturing pixels. A click at the same point on the same window can reuse this check for 500 ms. A cold check has a 12 ms total budget, including at most 2 ms waiting for the queue. A timeout lets macOS handle the gesture normally. Grabbing the same spot within 250 ms of release can reuse the settling animation. You can start a title-bar drag with Fn and Control held, or press and release them during a drag. Center, Fill, Return to Previous Size and arrow shortcuts hand control to macOS.

The menu shows the latest successful drag's mouse-down handler time and the first overlay presentation measured from the first accepted drag event. A dash means no presentation timestamp is available. These values stay in memory. The first rigid move may precede the overlay.

Run `WOBBLY_BENCH=1 swift test -c release --filter PerformanceTests` for the CPU mesh benchmark and the simulated busy-app fallback. Neither measures end-to-end display latency.

## Permissions

| Permission | Why |
|---|---|
| **Accessibility** | Handle mouse gestures, recognize Fn-Control layout shortcuts and move windows. No keystrokes are stored. |
| **Screen Recording** | Capture the window and stream the area behind it during the effect. Without it, windows move rigidly. |

## How it works

During an effect, ScreenCaptureKit streams a cropped region of the display excluding Wobbly and the target window. This may include other apps, and macOS can show a recording indicator even with Snapshot window content. Frames stay in memory and are never saved or transmitted. Metal draws the live background and the warped window together. The original window remains on its display, then moves to the drop point. If the background is unavailable or the window moves beyond the captured area during startup, dragging continues without deformation.

## Building

Requires macOS 14 or later and Xcode 26 or later.

```sh
swift build                # build
swift test                 # run the physics and capture tests
scripts/build-app.sh       # package and sign build/Wobbly.app
```

`build-app.sh` signs with your "Apple Development" identity if you have one, or with `SIGN_IDENTITY` if set. Otherwise it falls back to ad-hoc signing, in which case macOS asks for permissions again after every build.

## Credits

- The wobbly model comes from the Compiz wobbly plugin by David Reveman (Novell), with the spring model by Kristian Høgsberg.
- The physics, presets and resize effect are ported from the GNOME Shell extension [Compiz windows effect](https://github.com/hermes83/compiz-windows-effect) by Mauro Pepe.
- The trick for hiding the real window comes from [AeroSpace](https://github.com/nikitabobko/AeroSpace).

## License

Wobbly is licensed under the [GNU General Public License v3.0 or later](LICENSE). The resize effect is ported from Compiz windows effect, which is GPL-3.0-or-later, so Wobbly is a derivative work under the same license. Third-party notices are in [NOTICE](NOTICE).
