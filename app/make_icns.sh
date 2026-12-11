#!/bin/bash
# 由 1024 母版生成 FanControl.icns
# 用法: ./make_icns.sh <1024.png> <out.icns>
set -e
SRC="$1"
OUT="$2"
[ -f "$SRC" ] || { echo "找不到 $SRC"; exit 1; }

TMP=$(mktemp -d)
SET="$TMP/FanControl.iconset"
mkdir -p "$SET"

# macOS 图标集要求的 10 个尺寸
for pair in "16 16x16" "32 16x16@2x" "32 32x32" "64 32x32@2x" \
            "128 128x128" "256 128x128@2x" "256 256x256" "512 256x256@2x" \
            "512 512x512" "1024 512x512@2x"; do
  px=${pair%% *}
  name=${pair##* }
  sips -z "$px" "$px" "$SRC" --out "$SET/icon_${name}.png" >/dev/null
done

iconutil -c icns "$SET" -o "$OUT"
rm -rf "$TMP"
echo "生成 $OUT ($(du -h "$OUT" | cut -f1))"
