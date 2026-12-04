#!/usr/bin/env bash
set -euo pipefail

# 一键安装脚本：
# 1. 若传入已解压的 OpenClashWidget.app 路径，直接安装并注册小组件；
# 2. 否则从当前仓库源码使用本机 Swift CommandLineTools 编译并安装。

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="OpenClashWidget"
EXT_NAME="OpenClashWidgetExtension"
EXT_BUNDLE_ID="io.github.openclashwidget.widget"
INSTALL_DEST="/Applications/$APP_NAME.app"

if [[ "${1:-}" != "" && -d "${1}" ]]; then
    SRC_APP="$1"
    SRC_REAL="$(cd "$SRC_APP" && pwd -P)"
    DEST_REAL="$INSTALL_DEST"
    if [[ -d "$INSTALL_DEST" ]]; then
        DEST_REAL="$(cd "$INSTALL_DEST" && pwd -P)"
    fi

    echo "==> Installing prebuilt app from $SRC_APP..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    pluginkit -r "$INSTALL_DEST/Contents/PlugIns/$EXT_NAME.appex" 2>/dev/null || true
    if [[ "$SRC_REAL" != "$DEST_REAL" ]]; then
        rm -rf "$INSTALL_DEST"
        cp -R "$SRC_APP" "$INSTALL_DEST"
    else
        echo "==> Source app is already in $INSTALL_DEST, skipping copy."
    fi
    xattr -cr "$INSTALL_DEST"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_DEST" || true
    pluginkit -a "$INSTALL_DEST/Contents/PlugIns/$EXT_NAME.appex" || true
    pluginkit -e use -i "$EXT_BUNDLE_ID" || true
else
    echo "==> Building and installing from source..."
    "$ROOT_DIR/scripts/build_app.sh" --install
fi

sleep 1
open -n "$INSTALL_DEST"
echo "==> OpenClashWidget 已启动！"
echo "    1. 点击顶部菜单栏状态图标进入设置（如有 Secret 请填入）。"
echo "    2. 在桌面空白处右键 → 「编辑小组件」 → 搜索 OpenClash 添加原生桌面小组件。"
