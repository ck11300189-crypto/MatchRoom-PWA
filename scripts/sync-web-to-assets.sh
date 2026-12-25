#!/usr/bin/env bash
# 把 web/ 前端同步到 Android WebView 的 assets 目錄。
# web/ 是唯一來源；不要直接改 app/src/main/assets/ 裡的副本，
# 下次執行本腳本會被覆蓋。可重複執行（idempotent）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC_DIR="$ROOT_DIR/web"
DST_DIR="$ROOT_DIR/app/src/main/assets"

FILES=(
  index.html
  app.js
  auth.js
  style.css
  manifest.webmanifest
  sw.js
)

# 中央地圖／選車等增量模組（存在才同步，不存在不報錯）。
OPTIONAL_FILES=(
  central.js
  features.js
  i18n.js
  templates.js
)

# 先確認來源齊全，缺檔就停下來，不要同步到一半。
missing=0
for f in "${FILES[@]}"; do
  if [[ ! -f "$SRC_DIR/$f" ]]; then
    echo "錯誤：找不到來源檔案 web/$f" >&2
    missing=1
  fi
done
if [[ ! -d "$SRC_DIR/icons" ]]; then
  echo "錯誤：找不到來源目錄 web/icons/" >&2
  missing=1
fi
if [[ "$missing" -ne 0 ]]; then
  exit 1
fi

mkdir -p "$DST_DIR/icons"

echo "同步 web/ -> app/src/main/assets/"
for f in "${FILES[@]}"; do
  cp -f "$SRC_DIR/$f" "$DST_DIR/$f"
  echo "  web/$f -> app/src/main/assets/$f"
done
for f in "${OPTIONAL_FILES[@]}"; do
  if [[ -f "$SRC_DIR/$f" ]]; then
    cp -f "$SRC_DIR/$f" "$DST_DIR/$f"
    echo "  web/$f -> app/src/main/assets/$f"
  else
    echo "  （略過 web/$f：檔案不存在）"
  fi
done

# 圖示：逐檔複製並列出（不刪 assets/icons 裡的其他檔案）。
shopt -s nullglob
for icon in "$SRC_DIR"/icons/*; do
  [[ -f "$icon" ]] || continue
  name="$(basename "$icon")"
  cp -f "$icon" "$DST_DIR/icons/$name"
  echo "  web/icons/$name -> app/src/main/assets/icons/$name"
done

echo "同步完成。"
