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

- **Automatic** requests up to 60 fps for buffers up to 4 megapixels and 30 fps up to 12 megapixels. Larger captures, Low Power Mode and serious or critical thermal pressure use a snapshot.
- **Live** requests up to 60 fps even on large displays. It can use more power and memory.
- **Snapshot** (default) keeps the window content still while the mesh animates.

Drags start with a screenshot. After 90 ms the app can start a video-only ScreenCaptureKit stream for that window. If no usable frame arrives, the screenshot stays visible. Resize and maximize effects use screenshots. The animation follows the cursor's display refresh rate independently of capture speed.

### Responsiveness

Ordinary title-bar drags go straight to macOS. Wobbly watches the selected window for actual movement. A stationary toolbar, a tab being rearranged, a click or a resize does not start a title animation. Only explicit drag-anywhere shortcuts and validated Fn-Control title grabs use Accessibility to move the window. Layout commands stop rendering.

The menu shows time from the first drag event to observed movement and to the first presented overlay frame. The latest result replaces the previous numeric sample in the local lastDragMetrics preference. A negative firstFrameMS means Metal never reported presentation. No keystrokes, positions or app identifiers are included.

Run `WOBBLY_BENCH=1 swift test -c release --filter PerformanceTests` for the CPU mesh benchmark and the simulated busy-app fallback. Neither measures end-to-end display latency.

### One on-device comparison

Choose **Compare Drags…** in the Wobbly menu. Use the same window, size, grip and route for three steady drags of about two seconds each. Wait for the window to settle between passes. If two displays are available, cross their seam on each pass. Release away from snapping zones.

1. Drag the title bar normally. This pass only observes native movement, with no capture or effect.
2. Repeat the drag with the effect enabled automatically.
3. Start with Fn and Control held, release both halfway through and keep dragging.

Open **Drag Measurements** in the menu. The comparison stays in memory. Motion latency starts at the first drag event and ends when WindowServer first reports a changed origin. It is an observation, not a physical display timestamp. Metal latency ends at the drawable's presentation timestamp on the grip display. First warp measures the first presented mesh displaced by at least one point. Peak after modifier release uses only drawables submitted after both modifiers came up and presented before mouse-up. During-drag intervals exclude settling and separate display transitions. A missing timestamp is shown as a dash. Drop error measures the distance between the position implied by the original grip at mouse-up and the window observed 120 ms later. Travel after release uses the actual frame at mouse-up as its reference.

Check the overlay visually for a visible pause, double edges, a corner flash or a jump on release. Confirm continued deformation after modifier release and compare the native and animated motion intervals. A missed presentation, missing second display or missing modifier release leaves that part unverified. Local replay and CPU benchmarks cannot establish display latency.

## Permissions

| Permission | Why |
|---|---|
| **Accessibility** | Handle mouse gestures, recognize Fn-Control layout shortcuts and move windows. No keystrokes are stored. |
| **Screen Recording** | Capture the individual window for the animation. Without it, windows move rigidly. |

## How it works

The real window stays visible throughout. Metal stretches the trailing edge outward while keeping the leading edge flush with the native window. This limits inward deformation and leaves the desktop behind it visible without a display capture. The grip and settled regions fade back to the original surface. Only the target window is sampled for the effect. If a capture fails, the native title drag continues.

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
