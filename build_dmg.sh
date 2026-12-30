#!/bin/bash
# 在 macOS 上一键产出 PixelVeil.dmg。
# 前置：Xcode 命令行工具（xcode-select --install）
# 用法：./build_dmg.sh            # 打本机架构
#       UNIVERSAL=1 ./build_dmg.sh # 打 arm64 + x86_64 通用包
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="PixelVeil"
BUNDLE_ID="com.pixelveil.app"
source "$(dirname "$0")/version.sh"
sync_version_config
DIST="dist"
APP="$DIST/$APP_NAME.app"

echo "== 0/5 环境检查 =="
if ! command -v swift >/dev/null 2>&1; then
  echo "缺少 Swift 工具链，请先执行：xcode-select --install"
  exit 1
fi
sw_vers
swift --version

echo "== 1/5 自检（不通过则不打包）=="
swift build -c release --product pixelveil-selftest
SELFTEST_BIN="$(swift build -c release --show-bin-path)/pixelveil-selftest"
"$SELFTEST_BIN"

echo "== 2/5 构建 App =="
if [ "${UNIVERSAL:-0}" = "1" ]; then
  swift build -c release --product "$APP_NAME" --arch arm64 --arch x86_64
  BINPATH="$(swift build -c release --show-bin-path --arch arm64 --arch x86_64)"
else
  swift build -c release --product "$APP_NAME"
  BINPATH="$(swift build -c release --show-bin-path)"
fi
echo "产物目录：$BINPATH"

echo "== 3/5 组装 .app =="
rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINPATH/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
chmod +x "$APP/Contents/MacOS/$APP_NAME"

# SwiftPM 资源包（vectors.json 在 PixelVeilCore 里）
shopt -s nullglob
for b in "$BINPATH"/*.bundle; do
  cp -R "$b" "$APP/Contents/Resources/"
  cp -R "$b" "$APP/Contents/MacOS/"
done
shopt -u nullglob

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>PixelVeil</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>$APP_NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>PixelVeil 1.1 — 像素分块置乱（非加密）</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

echo "== 4/5 临时签名（ad-hoc）=="
codesign --force --deep --sign - "$APP" 2>/dev/null || \
  echo "ad-hoc 签名失败（不影响本地运行，可自行用开发者证书重签）"

echo "== 5/5 生成 DMG =="
DMG="$DIST/$APP_NAME-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "PixelVeil" -srcfolder "$APP" -ov -format UDZO "$DMG" >/dev/null
ls -lh "$DMG"
shasum -a 256 "$DMG" | awk '{print "sha256: "$1}'

echo
echo "完成：$DMG"
echo "首次打开若被 Gatekeeper 拦：右键 → 打开，或执行"
echo "  xattr -dr com.apple.quarantine \"$APP\""
