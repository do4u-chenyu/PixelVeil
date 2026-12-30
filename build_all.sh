#!/bin/bash
# 一键打包：先出未签名 IPA（iOS），再出自检 + DMG（macOS）。
# 版本号取自根目录 VERSION 文件（唯一来源，两个产物自动同步）。
# 用法：./build_all.sh
set -euo pipefail
cd "$(dirname "$0")"

source ./version.sh
echo "==> 版本号：${VERSION}（BUILD ${BUILD}）"

echo "==> 清理旧打包文件"
rm -rf dist build/ipa_stage build/ipa_build.log build/PixelVeil-*-unsigned.ipa dist/PixelVeil-*.dmg 2>/dev/null || true

./build_ipa.sh
./build_dmg.sh

echo
echo "==> 全部完成："
ls -lh "build/PixelVeil-${VERSION}-unsigned.ipa" "dist/PixelVeil-${VERSION}.dmg"
