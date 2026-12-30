#!/bin/bash
# PixelVeil iOS — 生成未签名 IPA（需用 Sideloadly / AltStore / Xcode 自有账号重签后安装到真机）
# 用法：./build_ipa.sh            # 输出到 build/PixelVeil-<版本>-unsigned.ipa
set -euo pipefail
cd "$(dirname "$0")"

source "$(dirname "$0")/version.sh"
sync_version_config
DERIVED="build/dd_dev"
APP="$DERIVED/Build/Products/Release-iphoneos/PixelVeil.app"
mkdir -p build

echo "==> 构建 arm64 Release（未签名）"
# 用显式共享 scheme PixelVeilIOS：自动生成的 target scheme 与 SPM 产品 scheme 同名（PixelVeil），
# 直接 -scheme PixelVeil 会随机解析到只编库不编 App 的包 scheme。
if ! xcodebuild -project PixelVeilIOS.xcodeproj -scheme PixelVeilIOS -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" build \
  > build/ipa_build.log 2>&1; then
  tail -40 build/ipa_build.log
  exit 1
fi
tail -5 build/ipa_build.log

STAGE="build/ipa_stage"
rm -rf "$STAGE" "build/PixelVeil-${VERSION}-unsigned.ipa"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"

echo "==> 打包 IPA"
(cd "$STAGE" && zip -qry "../PixelVeil-${VERSION}-unsigned.ipa" Payload)
echo "完成：build/PixelVeil-${VERSION}-unsigned.ipa"