#!/bin/bash
# 构建 QuotaPrewarm.app（菜单栏应用，无 Dock 图标）。
# 用法：./scripts/build-app.sh            → 产物在 build/QuotaPrewarm.app
#       ./scripts/build-app.sh --install  → 另外复制到 ~/Applications 并启动
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/QuotaPrewarm"
APP=build/QuotaPrewarm.app
VERSION=0.1.0

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/QuotaPrewarm"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.weilanx.quota-prewarm</string>
  <key>CFBundleName</key><string>QuotaPrewarm</string>
  <key>CFBundleDisplayName</key><string>额度预热</string>
  <key>CFBundleExecutable</key><string>QuotaPrewarm</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
# 本地自用：ad-hoc 签名即可（不公证、不发布）
codesign --force --sign - "$APP" >/dev/null
echo "已生成 $APP"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$HOME/Applications"
  pkill -x QuotaPrewarm 2>/dev/null || true
  rm -rf "$HOME/Applications/QuotaPrewarm.app"
  cp -R "$APP" "$HOME/Applications/"
  open "$HOME/Applications/QuotaPrewarm.app"
  echo "已安装到 ~/Applications/QuotaPrewarm.app 并启动"
fi
