#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd)"
APP_DIR="$PKG_DIR/.build/IkesuDev.app"
IKESU_DEV_BIN="$PKG_DIR/.build/ikesu-dev"

BUILD_ONLY=0
BUILD_CONFIG="release"
HAS_EXPLICIT_BIN=0
APP_ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--build-only" ]]; then
    BUILD_ONLY=1
  elif [[ "$arg" == "--debug" ]]; then
    BUILD_CONFIG="debug"
  else
    if [[ "$arg" == "--ikesu-bin" ]]; then
      HAS_EXPLICIT_BIN=1
    fi
    APP_ARGS+=("$arg")
  fi
done

mkdir -p "$PKG_DIR/.build"
(cd "$REPO_ROOT" && go build -o "$IKESU_DEV_BIN" ./cmd/ikesu)

cd "$PKG_DIR"
env -u DEVELOPER_DIR swift build -c "$BUILD_CONFIG"

BIN_PATH="$(env -u DEVELOPER_DIR swift build -c "$BUILD_CONFIG" --show-bin-path)/IkesuClient"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/IkesuClient"
if [[ -f "$PKG_DIR/Resources/AppIcon.icns" ]]; then
  cp "$PKG_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.kazuph.ikesu.client.dev</string>
  <key>CFBundleName</key>
  <string>Ikesu Dev</string>
  <key>CFBundleExecutable</key>
  <string>IkesuClient</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleVersion</key>
  <string>0.1.0</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
</dict>
</plist>
PLIST
touch "$APP_DIR"

if [[ "$BUILD_ONLY" -eq 1 ]]; then
  echo "Built: $APP_DIR"
  echo "Built ikesu-dev: $IKESU_DEV_BIN"
  exit 0
fi

if [[ "$HAS_EXPLICIT_BIN" -eq 0 ]]; then
  APP_ARGS+=(--ikesu-bin "$IKESU_DEV_BIN")
fi

exec env -u IKESU_PANE_ID -u IKESU_SOCKET_PATH -u IKESU_SESSION -u IKESU_BIN_PATH \
  "$APP_DIR/Contents/MacOS/IkesuClient" "${APP_ARGS[@]}"
