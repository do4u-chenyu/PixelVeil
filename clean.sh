#!/bin/bash
# 清理打包产物与临时文件。
# 用法：./clean.sh         # 清理 build/、dist/（Xcode 派生数据、IPA 暂存、构建日志、IPA/DMG 产物）
#       ./clean.sh --all   # 同时清理 .build（SwiftPM 编译缓存，下次编译会重新构建）
set -euo pipefail
cd "$(dirname "$0")"

TARGETS=(build dist)
if [ "${1:-}" = "--all" ]; then
  TARGETS+=(.build)
fi

for t in "${TARGETS[@]}"; do
  if [ -e "$t" ]; then
    rm -rf "$t"
    echo "已删除 ${t}"
  else
    echo "跳过 ${t}（不存在）"
  fi
done
echo "清理完成"
