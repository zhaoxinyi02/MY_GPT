#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build/native"
APP="$ROOT/dist/Mac MCP.app"
CONTENTS="$APP/Contents"
SDK="$(xcrun --show-sdk-path)"
VERSION="${MAC_MCP_VERSION:-3.0.0}"
BUILD_NUMBER="${MAC_MCP_BUILD:-3}"

bash "$ROOT/scripts/download-frpc.sh"

rm -rf "$BUILD" "$APP"
mkdir -p "$BUILD" "$CONTENTS/MacOS" "$CONTENTS/Resources/runtime"

swiftc \
  -parse-as-library \
  -O \
  -target arm64-apple-macos13.0 \
  -I "$SDK/usr/include" \
  -Xcc -fmodule-map-file="$ROOT/NativeApp/CSQLite/module.modulemap" \
  -lsqlite3 \
  -framework SwiftUI \
  -framework AppKit \
  -framework Security \
  -framework UniformTypeIdentifiers \
  "$ROOT/NativeApp/MacMCPApp.swift" \
  "$ROOT/NativeApp/RuntimeManager.swift" \
  "$ROOT/NativeApp/CoreRuntime.swift" \
  "$ROOT/NativeApp/NativeMCPServer.swift" \
  "$ROOT/NativeApp/ContentView.swift" \
  -o "$CONTENTS/MacOS/MacMCP"

cp "$ROOT/app/assets/mac-mcp.icns" "$CONTENTS/Resources/mac-mcp.icns"
cp "$ROOT/app/assets/mac-mcp-app.png" "$CONTENTS/Resources/app-icon.png"
cp "$ROOT/app/assets/brand-mark.png" "$CONTENTS/Resources/brand-mark.png"
cp "$ROOT/app/assets/menubar-template.png" "$CONTENTS/Resources/menubar-template.png"
cp "$ROOT/app/assets/platform-chatgpt.png" "$CONTENTS/Resources/platform-chatgpt.png"
cp "$ROOT/app/assets/platform-claude.png" "$CONTENTS/Resources/platform-claude.png"

mkdir -p "$CONTENTS/Resources/runtime/bin/frp" "$CONTENTS/Resources/runtime/config"
cp "$ROOT/bin/frp/frpc" "$CONTENTS/Resources/runtime/bin/frp/frpc"
cp "$ROOT/bin/frp/LICENSE" "$CONTENTS/Resources/runtime/bin/frp/LICENSE"
cp "$ROOT/config/examples/frpc.toml.example" "$CONTENTS/Resources/runtime/config/frpc.toml"
cp "$ROOT/.env.example" "$CONTENTS/Resources/runtime/.env"
cp "$ROOT/.env.example" "$CONTENTS/Resources/runtime/.env.example"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>CFBundleDisplayName</key><string>Mac MCP</string>
  <key>CFBundleExecutable</key><string>MacMCP</string>
  <key>CFBundleIconFile</key><string>mac-mcp.icns</string>
  <key>CFBundleIdentifier</key><string>com.lansuan.macmcp</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Mac MCP</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>__VERSION__</string>
  <key>CFBundleVersion</key><string>__BUILD__</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

sed -i '' "s/__VERSION__/$VERSION/; s/__BUILD__/$BUILD_NUMBER/" "$CONTENTS/Info.plist"

chmod 755 "$CONTENTS/MacOS/MacMCP" "$CONTENTS/Resources/runtime/bin/frp/frpc"
xattr -cr "$APP"
codesign --force --deep --sign - "$APP"
echo "$APP"
