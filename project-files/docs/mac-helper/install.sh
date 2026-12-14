#!/bin/bash
# ===============================================================
# 音乐遥控 · Mac 端一键安装
#
# 用法（两种都行）：
#   1. 在「终端」里运行：   bash install.sh
#   2. 想双击安装：先在本文件夹的终端里运行一次
#        cp install.sh ~/Desktop/"安装音乐遥控.command"
#        chmod +x ~/Desktop/"安装音乐遥控.command"
#      之后双击桌面上那个文件就可以。
#
# 系统若提示「无法验证开发者」：对着文件右键 →「打开」。
#
# 加参数 --no-auto 可跳过开机自启：
#        bash install.sh --no-auto
# ===============================================================

HERE="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="音乐遥控"
DEST="$HOME/Applications/$APP_NAME.app"
SUPPORT="$HOME/Library/Application Support/MusicRemote"
LOG="$HOME/Library/Logs/MusicRemoteHelper.log"
PLIST_ID="com.musicremote.helper"

say() { echo "  $1"; }

fail() {
  echo ""
  echo "  ✗ $1"
  osascript -e "display dialog \"$1\" buttons {\"好\"} default button 1 with title \"$APP_NAME\" with icon caution" >/dev/null 2>&1 || true
  exit 1
}

echo ""
echo "  音乐遥控 · 安装到 Mac"
echo "  ------------------------------------"

# 1. python3 必需（macOS 自带的那份就够用）
if ! command -v python3 >/dev/null 2>&1; then
  fail "需要先安装 python3。请在「终端」执行 xcode-select --install，完成后重试。"
fi
say "✓ python3 已就绪"

if [ ! -f "$HERE/music_helper.py" ]; then
  fail "找不到 music_helper.py。请把整个文件夹保留完整，再运行安装。"
fi

# 2. 尽可能把覆盖面最广的小工具装上（没装 Homebrew 也不影响）
if command -v brew >/dev/null 2>&1; then
  if ! command -v nowplaying-cli >/dev/null 2>&1; then
    say "正在安装 nowplaying-cli（让网易云、网页视频也能遥控）……"
    brew install nowplaying-cli >/dev/null 2>&1 && say "✓ nowplaying-cli 已就绪" || say "· nowplaying-cli 未装上，稍后可手动：brew install nowplaying-cli"
  else
    say "✓ nowplaying-cli 已就绪"
  fi
  if ! command -v playerctl >/dev/null 2>&1; then
    say "正在安装 playerctl（让 Mygo、VLC 等也能遥控）……"
    brew install playerctl >/dev/null 2>&1 && say "✓ playerctl 已就绪" || say "· playerctl 未装上，稍后可手动：brew install playerctl"
  else
    say "✓ playerctl 已就绪"
  fi
else
  say "· 没检测到 Homebrew。想连网易云/网页视频的话，先装 Homebrew，"
  say "  再运行：brew install nowplaying-cli playerctl"
fi

# 3. 旧版如果还在跑，先停掉
pkill -f "music_helper.py --daemon" >/dev/null 2>&1 || true

# 4. 组装成一个真正的 Mac 应用
mkdir -p "$DEST/Contents/MacOS" "$DEST/Contents/Resources" "$SUPPORT"
cp "$HERE/music_helper.py" "$DEST/Contents/Resources/music_helper.py"

cat > "$DEST/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$APP_NAME</string>
  <key>CFBundleDisplayName</key><string>$APP_NAME</string>
  <key>CFBundleIdentifier</key><string>$PLIST_ID</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>launch</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
</dict>
</plist>
PLIST

cat > "$DEST/Contents/MacOS/launch" <<'LAUNCH'
#!/bin/bash
# 双击「音乐遥控」时跑这个：后台起小助手，然后弹窗把地址告诉用户。
RES="$(cd "$(dirname "$0")/../Resources" && pwd)"
PY="$(command -v python3 || echo /usr/bin/python3)"
LOG="$HOME/Library/Logs/MusicRemoteHelper.log"
ADDRFILE="$HOME/Library/Application Support/MusicRemote/address.txt"
mkdir -p "$(dirname "$LOG")" "$(dirname "$ADDRFILE")"

if pgrep -f "music_helper.py --daemon" >/dev/null 2>&1; then
  ADDR="$(cat "$ADDRFILE" 2>/dev/null)"
  printf '%s' "$ADDR" | pbcopy
  osascript -e "display dialog \"音乐遥控已经在运行。\n\n墨水屏上「设置 → 电脑地址」填：\n$ADDR\n\n（地址已复制到剪贴板）\" buttons {\"好\"} default button 1 with title \"音乐遥控\" with icon note" >/dev/null 2>&1
  exit 0
fi

rm -f "$ADDRFILE"
nohup "$PY" "$RES/music_helper.py" --daemon >>"$LOG" 2>&1 &

ADDR=""
for i in $(seq 1 40); do
  sleep 0.1
  ADDR="$(cat "$ADDRFILE" 2>/dev/null)"
  [ -n "$ADDR" ] && break
done

if [ -z "$ADDR" ]; then
  osascript -e 'display dialog "小助手没能启动。\n\n日志：~/Library/Logs/MusicRemoteHelper.log" buttons {"好"} default button 1 with title "音乐遥控" with icon caution' >/dev/null 2>&1
  exit 1
fi

printf '%s' "$ADDR" | pbcopy
PORT="${ADDR##*:}"
PLAYER="$(curl -s --max-time 2 "http://127.0.0.1:$PORT/health" | sed -n 's/.*"player": *"\([^"]*\)".*/\1/p')"
[ -z "$PLAYER" ] && PLAYER="暂未检测到正在放歌的播放器"
case "$PLAYER" in
  系统) PLAYER="Mac 系统正在播放";;
  none) PLAYER="暂未检测到正在放歌的播放器";;
esac

osascript <<DLG >/dev/null 2>&1
display dialog "音乐遥控已启动，会在后台一直运行。

当前播放器：$PLAYER

墨水屏上「设置 → 电脑地址」填：

$ADDR

（这串地址已经复制到剪贴板）" buttons {"知道了"} default button 1 with title "音乐遥控" with icon note
DLG
LAUNCH

chmod +x "$DEST/Contents/MacOS/launch"
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
say "✓ 已安装到「应用程序」"

# 4. 开机自启（默认开；加 --no-auto 跳过）
if [ "$1" = "--no-auto" ]; then
  say "· 已跳过开机自启"
else
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$HOME/Library/LaunchAgents/$PLIST_ID.plist" <<AGENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$PLIST_ID</string>
  <key>ProgramArguments</key>
  <array><string>$DEST/Contents/MacOS/launch</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><false/>
</dict>
</plist>
AGENT
  launchctl unload "$HOME/Library/LaunchAgents/$PLIST_ID.plist" 2>/dev/null || true
  launchctl load "$HOME/Library/LaunchAgents/$PLIST_ID.plist" 2>/dev/null || true
  say "✓ 已设为开机自动启动"
fi

# 5. 立刻启动一次，弹窗把地址告诉用户
say "正在启动……"
open "$DEST"
sleep 3

ADDR="$(cat "$SUPPORT/address.txt" 2>/dev/null)"
echo ""
if [ -n "$ADDR" ]; then
  echo "  ✓ 完成。墨水屏「设置 → 电脑地址」填：$ADDR"
else
  echo "  ! 已安装，但还没拿到地址。再点一次「启动台 → 音乐遥控」。"
fi
echo ""
echo "  以后启动：启动台 / 应用程序里的「$APP_NAME」"
echo "  关闭：     bash stop.sh"
echo "  卸载：     bash uninstall.sh"
echo ""
