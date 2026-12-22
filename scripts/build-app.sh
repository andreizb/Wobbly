#!/usr/bin/env bash
# Copyright (C) 2026 José Gurruchaga
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Builds and packages build/Wobbly.app as a universal binary (Apple Silicon and Intel).
# Prefers Developer ID Application (with timestamp), then Apple Development, then ad-hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
ARCHS=(--arch arm64 --arch x86_64)
swift build -c "$CONFIG" "${ARCHS[@]}"
BIN_DIR="$(swift build -c "$CONFIG" "${ARCHS[@]}" --show-bin-path)"

APP="build/Wobbly.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Wobbly" "$APP/Contents/MacOS/Wobbly"
chmod 755 "$APP/Contents/MacOS/Wobbly"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp LICENSE NOTICE "$APP/Contents/Resources/"

# Icon Composer icon: actool generates Assets.car (Liquid Glass) + Wobbly.icns when Xcode is installed;
# fall back to sips + iconutil on Macs with Command Line Tools only.
if xcrun --find actool >/dev/null 2>&1; then
  PARTIAL_PLIST="$(mktemp -t wobbly-icon)"
  trap 'rm -f "$PARTIAL_PLIST"' EXIT
  xcrun actool Resources/Wobbly.icon --compile "$APP/Contents/Resources" --platform macosx \
      --minimum-deployment-target 14.0 --app-icon Wobbly \
      --output-partial-info-plist "$PARTIAL_PLIST" > /dev/null
else
  ICONSET_DIR="$(mktemp -d -t wobbly-iconset)"
  trap 'rm -rf "$ICONSET_DIR"' EXIT
  ICONSET="$ICONSET_DIR/Wobbly.iconset"
  mkdir -p "$ICONSET"
  SRC_PNG="Resources/Wobbly.icon/Assets/icono.png"
  for spec in 16:icon_16x16.png 32:icon_16x16@2x.png 32:icon_32x32.png 64:icon_32x32@2x.png \
              128:icon_128x128.png 256:icon_128x128@2x.png 256:icon_256x256.png \
              512:icon_256x256@2x.png 512:icon_512x512.png 1024:icon_512x512@2x.png; do
    px="${spec%%:*}"
    name="${spec#*:}"
    sips -z "$px" "$px" "$SRC_PNG" --out "$ICONSET/$name" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Wobbly.icns"
fi

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
  IDENTITY="$SIGN_IDENTITY"
else
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  IDENTITY="$(printf '%s\n' "$IDENTITIES" | awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
  if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(printf '%s\n' "$IDENTITIES" | awk -F'"' '/Apple Development:/ { print $2; exit }')"
  fi
fi

SIGN_ARGS=(--force --options runtime)
if [[ "${IDENTITY:-}" == Developer\ ID\ Application:* ]]; then
  SIGN_ARGS+=(--timestamp)
fi
codesign "${SIGN_ARGS[@]}" --sign "${IDENTITY:--}" "$APP"
codesign --verify --deep --strict "$APP"
echo "Signed with: ${IDENTITY:-ad-hoc}"
echo "$APP"
