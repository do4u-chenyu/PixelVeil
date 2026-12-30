#!/bin/bash
# 版本号唯一来源：仓库根目录的 VERSION 文件（例如 1.3.3）。
# build_ipa.sh / build_dmg.sh 引用本文件并调用 sync_version_config 自动同步到工程配置；
# 后续升级版本只需修改 VERSION 一个位置（第 3 段自动作为构建号 BUILD）。

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "VERSION 文件内容无效：$VERSION（应为 X.Y.Z）" >&2
  exit 1
fi
BUILD="${VERSION##*.}"

sync_version_config() {
  local pbx="$ROOT/PixelVeilIOS.xcodeproj/project.pbxproj"
  local yml="$ROOT/project.yml"
  perl -pi -e "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = $VERSION;/" "$pbx"
  perl -pi -e "s/CURRENT_PROJECT_VERSION = [^;]+;/CURRENT_PROJECT_VERSION = $BUILD;/" "$pbx"
  perl -pi -e "s/MARKETING_VERSION: \"[^\"]+\"/MARKETING_VERSION: \"$VERSION\"/" "$yml"
  perl -pi -e "s/CURRENT_PROJECT_VERSION: \"[^\"]+\"/CURRENT_PROJECT_VERSION: \"$BUILD\"/" "$yml"
}
