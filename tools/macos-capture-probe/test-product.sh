#!/bin/bash
# 从 Actions 产出的 DMG 安装并测试 gankinterview 的窗口捕获保护。
#
# 用法：
#   ./test-product.sh <dmg 路径>     # 挂载、安装、启动、测一遍
#   ./test-product.sh                # 已经装好了，只启动和测
#
# 产品打包后 productName 是 Slack，进程名也就是 Slack，所以下面按 owner=Slack 过滤。
# 如果这台机器上装了正版 Slack，会撞名，脚本会先提示。

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
PROBE="$HERE/capture"
APP="${APP_PATH:-/Applications/Slack.app}"
DMG="${1:-}"

mkdir -p "$HERE/shots"

if [ ! -x "$PROBE" ]; then
  echo "找不到 $PROBE，先确认解压目录完整"
  exit 1
fi

# 只有确实要安装时才提示替换，已经装好的情况不该拦一道
if [ -n "$DMG" ] && [ -d "$APP" ]; then
  echo "警告：$APP 已存在，脚本会替换它。"
  printf "按回车继续，Ctrl-C 退出: "
  read -r _
fi

if [ -n "$DMG" ]; then
  if [ ! -f "$DMG" ]; then
    echo "找不到 $DMG"
    exit 1
  fi
  echo "== 挂载 $DMG"
  MNT=$(hdiutil attach "$DMG" -nobrowse -readonly | grep -o '/Volumes/.*' | head -1)
  if [ -z "$MNT" ]; then
    echo "挂载失败"
    exit 1
  fi

  SRC=$(find "$MNT" -maxdepth 1 -name '*.app' | head -1)
  if [ -z "$SRC" ]; then
    hdiutil detach "$MNT" -quiet
    echo "DMG 里没有 .app"
    exit 1
  fi

  echo "== 安装 $SRC -> $APP"
  rm -rf "$APP"
  if ! cp -R "$SRC" "$APP" 2>/dev/null; then
    echo "== /Applications 写不进去，改装到 ~/Applications"
    APP="$HOME/Applications/Slack.app"
    mkdir -p "$HOME/Applications"
    rm -rf "$APP"
    cp -R "$SRC" "$APP"
  fi
  hdiutil detach "$MNT" -quiet

  # 从浏览器或 Actions 下载的文件带隔离属性，不去掉会被 Gatekeeper 拦
  xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
fi

if [ ! -d "$APP" ]; then
  echo "未找到 $APP"
  echo "如果你的产品装在其他位置："
  echo "  mdfind \"kMDItemCFBundleIdentifier == 'com.tinyspeck.slackmacgap'\""
  echo "  APP_PATH=/找到的/Slack.app $0"
  exit 1
fi

echo "== 版本与签名"
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null
codesign -dv "$APP" 2>&1 | grep -E 'Identifier|TeamIdentifier|Authority' | head -3

echo "== 启动"
open "$APP"
sleep 6

echo
echo "== 窗口状态（sharing=0 表示声明不共享）"
"$PROBE" --list --owner=Slack

echo
echo "== 截图（含全部窗口，人工看窗口区域）"
"$PROBE" --engine=both --out="$HERE/shots/product.png"

echo
echo "完成。截图在 $HERE/shots/product.png"
echo "退出产品：osascript -e 'quit app \"Slack\"'"