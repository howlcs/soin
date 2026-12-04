#!/bin/sh
# Builds soin.app as one universal binary (Apple Silicon + Intel).
# Needs Xcode (Swift 5.10+) and cmake.
#   scripts/build.sh            build only, into build/soin.app
#   scripts/build.sh --install  build, then replace /Applications/soin.app
set -eu
cd "$(dirname "$0")/.."
app=build/soin.app

echo "==> mod-tools (universal)"
cmake -S mod-tools -B mod-tools/build -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" -DCMAKE_OSX_DEPLOYMENT_TARGET=10.15 >/dev/null
cmake --build mod-tools/build -j "$(sysctl -n hw.ncpu)" >/dev/null

echo "==> tests"
(cd app && swift test -q 2>&1 | tail -1)

echo "==> soin (universal)"
(cd app && swift build -c release --arch arm64 --arch x86_64 -q)
bin="$(cd app && swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/soin"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/soin"
strip -x "$app/Contents/MacOS/soin"
# SwiftPM records the deployment target (14.0) as the SDK version, so AppKit
# would run soin in the pre-Liquid Glass look. Record the real SDK instead.
sdk="$(xcrun --sdk macosx --show-sdk-version)"
vtool -set-build-version macos 14.0 "$sdk" -replace -output "$app/Contents/MacOS/soin" "$app/Contents/MacOS/soin"
cp mod-tools/build/mod-tools "$app/Contents/MacOS/mod-tools"
cp app/Resources/Info.plist "$app/Contents/Info.plist"
cp app/Resources/AppIcon.icns app/Resources/logo.png "$app/Contents/Resources/"
codesign --force --deep -s - "$app"
lipo -info "$app/Contents/MacOS/soin" "$app/Contents/MacOS/mod-tools"
du -sh "$app"

if [ "${1:-}" = "--install" ]; then
  if pgrep -xq soin; then echo "Quit soin first." >&2; exit 1; fi
  rm -rf /Applications/soin.app
  ditto "$app" /Applications/soin.app
  echo "Installed /Applications/soin.app"
fi
