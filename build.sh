#!/bin/sh
# Build ParsecResync.app with plain swiftc (no Xcode project — PLAN section 9).
# Usage:
#   ./build.sh          compile, assemble bundle, ad-hoc sign, zip to dist/
#   ./build.sh test     run the headless test suite first, then build
set -eu
cd "$(dirname "$0")"

if [ "${1:-}" = "test" ]; then
  ./test.sh
fi

APP_NAME="ParsecResync"
BUNDLE_ID="io.github.jef1056.parsecresync"
VERSION="1.0"
BUILD_DIR=".build"
APP_DIR="dist/$APP_NAME.app"

rm -rf "$APP_DIR"
mkdir -p "$BUILD_DIR" "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

# 1. Compile. MenuBarExtra builds cleanly with plain swiftc + -parse-as-library.
# Set the deployment target explicitly. Without -target, swiftc stamps the
# build host's OS version into the binary (minos), and LaunchServices then
# refuses to launch the app on any Mac running an older version — even though
# Info.plist claims LSMinimumSystemVersion 14.0.
swiftc -O -parse-as-library -target "$(uname -m)-apple-macos14.0" \
  Sources/*.swift -o "$BUILD_DIR/$APP_NAME"

# 2. Assemble the bundle.
cp "$BUILD_DIR/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHumanReadableCopyright</key>
    <string>MIT License. Bundles displayplacer (MIT).</string>
</dict>
</plist>
PLIST

# 2b. App icon (assets/AppIcon.icns, generated from docs/logo.svg).
if [ -f assets/AppIcon.icns ]; then
  cp assets/AppIcon.icns "$APP_DIR/Contents/Resources/"
fi

# 3. Embed the displayplacer binary (MIT) so target Macs need no Homebrew.
DP_SRC="/opt/homebrew/Cellar/displayplacer/1.4.0/bin/displayplacer"
DP_LICENSE="/opt/homebrew/Cellar/displayplacer/1.4.0/LICENSE"
if [ ! -x "$DP_SRC" ]; then
  DP_SRC="$(command -v displayplacer || true)"
fi
if [ -n "$DP_SRC" ] && [ -x "$DP_SRC" ]; then
  cp "$DP_SRC" "$APP_DIR/Contents/Resources/displayplacer"
  [ -f "$DP_LICENSE" ] && cp "$DP_LICENSE" "$APP_DIR/Contents/Resources/displayplacer-LICENSE.txt"
else
  echo "WARNING: displayplacer not found; the app falls back to a system copy." >&2
fi

# 3b. memscan: root memory reader for parsecd via task_for_pid + vm_read.
# It does not stop parsecd, so scans cause no client-visible stall.
clang -O2 -o "$APP_DIR/Contents/Resources/memscan" memscan.c

# 3c. MediaRemoteAdapter.framework: the system-level media pause. macOS 15.4+
# gates direct MRMediaRemote access to com.apple.* bundle ids, so the app runs
# the MR call inside /usr/bin/perl (com.apple.perl), which the daemon trusts.
# One "send 1" pauses whatever owns now playing: Spotify, Music, QuickTime,
# IINA, Safari, and Chrome/YouTube. Vendored from ungive/mediaremote-adapter.
MRA="vendor/mediaremote-adapter"
FW="$APP_DIR/Contents/Resources/MediaRemoteAdapter.framework"
mkdir -p "$FW"
clang -dynamiclib -fobjc-arc -fvisibility=default -target "$(uname -m)-apple-macos14.0" \
  -I"$MRA/include" -I"$MRA/src" \
  "$MRA"/src/adapter/*.m "$MRA"/src/private/MediaRemote.m "$MRA"/src/utility/*.m \
  -framework Foundation -framework AppKit -framework UniformTypeIdentifiers \
  -install_name "@rpath/MediaRemoteAdapter.framework/MediaRemoteAdapter" \
  -o "$FW/MediaRemoteAdapter"
cat > "$FW/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>MediaRemoteAdapter</string>
<key>CFBundleIdentifier</key><string>com.vandenbe.MediaRemoteAdapter</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>0.9.1</string>
</dict></plist>
PLIST
cp "$MRA/bin/mediaremote-adapter.pl" "$APP_DIR/Contents/Resources/"
codesign -s - --force "$FW"

# 4. Ad-hoc sign: embedded binaries first, then the bundle.
if [ -f "$APP_DIR/Contents/Resources/displayplacer" ]; then
  codesign -s - --force "$APP_DIR/Contents/Resources/displayplacer"
fi
codesign -s - --force "$APP_DIR/Contents/Resources/memscan"
codesign -s - --force "$APP_DIR"

# 5. Zip for distribution. Install.command is the double-click installer:
#    macOS runs .command files in Terminal, so the user needs no shell skills.
rm -f dist/$APP_NAME.zip
cp install.sh "dist/Install.command"
chmod +x "dist/Install.command"
(cd dist && zip -qry "$APP_NAME.zip" "$APP_NAME.app" "Install.command")

echo "Built $APP_DIR and dist/$APP_NAME.zip"