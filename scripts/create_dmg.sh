#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/HarnessStudio.app"
DMG="$ROOT/dist/HarnessStudio.dmg"
STAGING="$ROOT/.build/dmg-root"

if [ ! -d "$APP" ]; then
    "$ROOT/scripts/build_app.sh"
fi

rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
cat > "$STAGING/安装说明.txt" <<'TXT'
HarnessStudio

1. 将「HarnessStudio.app」拖入 Applications 文件夹。
2. 从「应用程序」启动。
3. 若 macOS 提示无法验证开发者，请在 Finder 中右键应用 →「打开」。
4. 打开 设置 → 模型，选择或添加模型并填写 API 密钥（存入钥匙串）。

默认工作区：~/HarnessStudio/workspace（可在 设置 → 通用 中更改）。
TXT

rm -f "$DMG"
hdiutil create -volname "HarnessStudio" -srcfolder "$STAGING" -ov -format UDZO -imagekey zlib-level=9 "$DMG"
codesign --force --sign - "$DMG" >/dev/null 2>&1 || true
hdiutil verify "$DMG"
echo ""
echo "Built: $DMG"
ls -lh "$DMG"
