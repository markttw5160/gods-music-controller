#!/bin/bash
# 卸载音乐遥控的 Mac 端小助手。用法：bash uninstall.sh
set -e

APP_NAME="音乐遥控"
DEST="$HOME/Applications/$APP_NAME.app"
SUPPORT="$HOME/Library/Application Support/MusicRemote"
PLIST_ID="com.musicremote.helper"
AGENT="$HOME/Library/LaunchAgents/$PLIST_ID.plist"

ok() { echo "  ✓ $1"; }

echo ""
echo "  卸载音乐遥控 · Mac 端小助手"
echo "  ------------------------------------"

pkill -f "music_helper.py --daemon" >/dev/null 2>&1 || true

if [ -f "$AGENT" ]; then
  launchctl unload "$AGENT" >/dev/null 2>&1 || true
  rm -f "$AGENT"
  ok "已取消开机自启"
fi

if [ -d "$DEST" ]; then
  rm -rf "$DEST"
  ok "已删除「$APP_NAME」"
fi

if [ -d "$SUPPORT" ]; then
  rm -rf "$SUPPORT"
  ok "已删除配置"
fi

echo "  ✓ 完成（墨水屏上的应用还在，只是会显示「未连接」）"
osascript -e 'display dialog "已卸载。墨水屏上的应用还在，只是会显示「未连接」。" buttons {"好"} default button 1 with title "音乐遥控" with icon note' >/dev/null 2>&1 || true
echo ""
