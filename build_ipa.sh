#!/bin/bash
# PixelVeil iOS — 生成未签名 IPA（需用 Sideloadly / AltStore / Xcode 自有账号重签后安装到真机）
# 用法：./build_ipa.sh            # 输出到 build/PixelVeil-<版本>-unsigned.ipa
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(grep -m1 MARKETING_VERSION project.yml | sed -E 's/.*"([^"]+)".*/\1/')
DERIVED="build/dd_dev"
APP="$DERIVED/Build/Products/Release-iphoneos/PixelVeil.app"

echo "==> 构建 arm64 Release（未签名）"
xcodebuild -project PixelVeilIOS.xcodeproj -scheme PixelVeil -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build | tail -5

STAGE="build/ipa_stage"
rm -rf "$STAGE" "build/PixelVeil-${VERSION}-unsigned.ipa"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"

echo "==> 打包 IPA"
(cd "$STAGE" && zip -qry "../PixelVeil-${VERSION}-unsigned.ipa" Payload)
echo "完成：build/PixelVeil-${VERSION}-unsigned.ipa"