#!/bin/bash
# 暂停小助手（墨水屏会显示「未连接」）。用法：bash stop.sh
pkill -f "music_helper.py --daemon" >/dev/null 2>&1 || true
echo ""
echo "  已停止小助手。要再用，点一次「启动台 → 音乐遥控」。"
echo ""
