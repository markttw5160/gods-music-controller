#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
音乐遥控 · Mac 端小助手
========================

墨水屏上的「音乐遥控」靠这个小程序控制 Mac 上的播放器。
歌名、歌手、专辑、封面、播放位置和音量都从 Mac 上实时读出来，
所以墨水屏上看到的和电脑上是同一份。

音量用的是 **Mac 的系统输出音量**，所以换任何播放器都照样能调。

平时不用手动跑它：用「安装音乐遥控.command」装一次，以后双击图标即可。

直接运行时（调试用）：

    python3 music_helper.py                 # 前台，按 Ctrl+C 退出
    python3 music_helper.py --daemon        # 后台常驻（安装的 app 就是这么起的）
    python3 music_helper.py --port 9000

支持的播放器（自动挑正在放歌的那一个）：

    Mac 系统「正在播放」   nowplaying-cli，能控网易云、QQ 音乐、网页视频等
    Apple Music           AppleScript，读专辑封面原图
    Spotify               AppleScript + 官方 oEmbed 取封面
    Mygo / VLC 等         playerctl（MPRIS），先 brew install playerctl

推荐先装这两个小工具，覆盖面最广：

    brew install nowplaying-cli playerctl
"""

import argparse
import json
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

APP_DIR = os.path.expanduser("~/Library/Application Support/MusicRemote")
ADDR_FILE = os.path.join(APP_DIR, "address.txt")
LOG_FILE = os.path.expanduser("~/Library/Logs/MusicRemoteHelper.log")
TMP_COVER = "/tmp/music_remote_cover.bin"
SEP = "\x1f"          # 字段分隔符：歌名里不会出现


# ---------------------------------------------------------------- 小工具

def run(cmd, timeout=8, shell=False):
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=timeout,
                           shell=shell, text=True)
        return p.returncode == 0, (p.stdout or "").strip() or (p.stderr or "").strip()
    except FileNotFoundError:
        return False, "not_found"
    except subprocess.TimeoutExpired:
        return False, "timeout"
    except Exception as e:                       # noqa: BLE001
        return False, str(e)


def have(command):
    return run(["which", command])[0]


def osa(script, timeout=8):
    """跑一段 AppleScript，返回 (成功, 文本)。"""
    return run(["osascript", "-e", script], timeout=timeout)


def num(text, default=0.0):
    try:
        return float(str(text).replace(",", ".").strip())
    except (TypeError, ValueError):
        return default


def note(title, text):
    """弹一条系统通知，没有图形环境时忽略。"""
    safe_t = title.replace('"', " ")
    safe_x = text.replace('"', " ")
    osa('display notification "%s" with title "%s"' % (safe_x, safe_t), timeout=5)


def ensure_dirs():
    try:
        os.makedirs(APP_DIR, exist_ok=True)
    except OSError:
        pass


def write_address(addr):
    ensure_dirs()
    try:
        with open(ADDR_FILE, "w", encoding="utf-8") as fh:
            fh.write(addr + "\n")
    except OSError:
        pass


# ---------------------------------------------------------------- 系统音量
# 用系统的输出音量，而不是某个播放器自己的音量：
# 这样换播放器、甚至放网页视频，遥控器上的音量条一样管用。

def sys_volume():
    ok, out = osa("output volume of (get volume settings)")
    if not ok:
        return 0
    return int(max(0, min(100, num(out))))


def set_sys_volume(level):
    level = int(max(0, min(100, level)))
    osa("set volume output volume %d" % level)
    if level > 0:
        osa("set volume without output muted")   # 调音量时顺手取消静音
    return level


# ---------------------------------------------------------------- 播放器后端

class Backend:
    name = "none"

    def state(self):
        return None

    def cmd(self, body):
        pass

    def cover_bytes(self, want):
        return None


class MusicApp(Backend):
    """Apple Music（系统自带的「音乐」）：AppleScript 直接给状态和封面原图。"""

    name = "Music"

    def state(self):
        ok, running = osa('application "Music" is running')
        if not ok or running.strip().lower() != "true":
            return None
        ok, out = osa('''
tell application "Music"
  set d to (character id 31)
  if player state is stopped then return "stopped" & d & d & d & d & "0"
  set t to name of current track
  set a to artist of current track
  set al to album of current track
  set du to duration of current track
  set po to player position
  set st to (player state as text)
  return st & d & t & d & a & d & al & d & du & d & po
end tell
''')
        if not ok:
            return None
        parts = out.split(SEP)
        if len(parts) < 6:
            return None
        st = parts[0].strip()
        if st == "stopped":
            return {"title": "", "artist": "", "album": "", "duration": 0,
                    "position": 0, "playing": False, "cover": None}
        return {"title": parts[1], "artist": parts[2], "album": parts[3],
                "duration": num(parts[4]), "position": num(parts[5]),
                "playing": st.startswith("playing"),
                "cover": "%s|%s" % (parts[1], parts[3])}

    def cmd(self, body):
        c = body.get("cmd")
        if c == "toggle":
            osa('tell application "Music" to playpause')
        elif c == "play":
            osa('tell application "Music" to play')
        elif c == "pause":
            osa('tell application "Music" to pause')
        elif c == "stop":
            osa('tell application "Music" to stop')
        elif c == "next":
            osa('tell application "Music" to next track')
        elif c == "prev":
            osa('tell application "Music" to previous track')
        elif c == "seek":
            if "position" in body:
                target = max(0.0, num(body["position"]))
            elif "delta" in body:
                ok, out = osa('tell application "Music" to get player position')
                target = max(0.0, num(out) + num(body["delta"]))
            else:
                return
            osa('tell application "Music" to set player position to %.2f' % target)

    def cover_bytes(self, want):
        # 把当前曲目的封面原图写进临时文件，再整块读回来
        try:
            os.path.exists(TMP_COVER) and os.remove(TMP_COVER)
        except OSError:
            pass
        ok, path = osa('''
tell application "Music"
  try
    set art to data of artwork 1 of current track
  on error
    return ""
  end try
  set f to POSIX file "%s"
  set nf to (open for access f with write permission)
  set eof nf to 0
  write art to nf
  close access nf
  return "%s"
end tell
''' % (TMP_COVER, TMP_COVER))
        if not ok or not path:
            return None
        try:
            with open(TMP_COVER, "rb") as fh:
                blob = fh.read()
            os.remove(TMP_COVER)
        except OSError:
            return None
        return shrink(blob)


class Spotify(Backend):
    """Spotify：AppleScript 控制，封面用曲目链接走官方 oEmbed。"""

    name = "Spotify"

    def state(self):
        ok, running = osa('application "Spotify" is running')
        if not ok or running.strip().lower() != "true":
            return None
        ok, out = osa('''
tell application "Spotify"
  set d to (character id 31)
  set t to name of current track
  set a to artist of current track
  set al to album of current track
  set du to (duration of current track) / 1000
  set po to player position
  set st to (player state as text)
  set u to ""
  try
    set u to spotify url of current track
  end try
  return st & d & t & d & a & d & al & d & du & d & po & d & u
end tell
''')
        if not ok:
            return None
        parts = out.split(SEP)
        if len(parts) < 7:
            return None
        st = parts[0].strip()
        url = parts[6].strip()
        return {"title": parts[1], "artist": parts[2], "album": parts[3],
                "duration": num(parts[4]), "position": num(parts[5]),
                "playing": st.startswith("playing"), "cover": url or None}

    def cmd(self, body):
        c = body.get("cmd")
        if c == "toggle":
            osa('tell application "Spotify" to playpause')
        elif c == "play":
            osa('tell application "Spotify" to play')
        elif c == "pause":
            osa('tell application "Spotify" to pause')
        elif c == "stop":
            osa('tell application "Spotify" to pause')
        elif c == "next":
            osa('tell application "Spotify" to next track')
        elif c == "prev":
            osa('tell application "Spotify" to previous track')
        elif c == "seek":
            if "position" in body:
                target = max(0.0, num(body["position"]))
            elif "delta" in body:
                ok, out = osa('tell application "Spotify" to get player position')
                target = max(0.0, num(out) + num(body["delta"]))
            else:
                return
            osa('tell application "Spotify" to set player position to %.2f' % target)

    def cover_bytes(self, want):
        # want 是 spotify:track:xxx 这样的曲目链接
        if not want:
            return None
        if want.startswith("spotify:"):
            bits = want.split(":")
            if len(bits) != 3:
                return None
            page = "https://open.spotify.com/%s/%s" % (bits[1], bits[2])
        elif want.startswith("http"):
            page = want
        else:
            return None
        try:
            q = urllib.parse.quote(page, safe="")
            with urllib.request.urlopen(
                    "https://open.spotify.com/oembed?url=" + q, timeout=6) as r:
                meta = json.load(r)
            img = meta.get("thumbnail_url")
            if not img:
                return None
            with urllib.request.urlopen(img, timeout=8) as r:
                return shrink(r.read())
        except Exception:                        # noqa: BLE001
            return None


class Playerctl(Backend):
    """playerctl：Mygo、VLC 等一切走 MPRIS 的播放器。"""

    name = "playerctl"

    def _meta(self, fmt):
        ok, out = run(["playerctl", "metadata", "--format", fmt])
        return out if ok else ""

    def state(self):
        ok, status = run(["playerctl", "status"])
        if not ok:
            return None
        ok, pos = run(["playerctl", "position"])
        length = self._meta("{{mpris:length}}")
        art = self._meta("{{mpris:artUrl}}").strip()
        return {
            "title": self._meta("{{title}}"),
            "artist": self._meta("{{artist}}"),
            "album": self._meta("{{album}}"),
            "duration": num(length) / 1_000_000 if length else 0,
            "position": num(pos) if ok else 0,
            "playing": status.strip() == "Playing",
            "cover": art or None,
        }

    def cmd(self, body):
        c = body.get("cmd")
        if c == "toggle":
            run(["playerctl", "play-pause"])
        elif c == "play":
            run(["playerctl", "play"])
        elif c == "pause":
            run(["playerctl", "pause"])
        elif c == "stop":
            run(["playerctl", "stop"])
        elif c == "next":
            run(["playerctl", "next"])
        elif c == "prev":
            run(["playerctl", "previous"])
        elif c == "seek":
            if "position" in body:
                run(["playerctl", "position", "%.2f" % max(0.0, num(body["position"]))])
            elif "delta" in body:
                run(["playerctl", "position", "%.2f+" % num(body["delta"])])

    def cover_bytes(self, want):
        art = (want or "").strip()
        if not art:
            return None
        if art.startswith("file://"):
            path = urllib.parse.unquote(art[7:])
            try:
                with open(path, "rb") as fh:
                    return shrink(fh.read())
            except OSError:
                return None
        if art.startswith("http"):
            try:
                with urllib.request.urlopen(art, timeout=8) as r:
                    return shrink(r.read())
            except Exception:                    # noqa: BLE001
                return None
        return None


class NowPlaying(Backend):
    """Mac 系统自带的「正在播放」（控制中心 / 锁屏上那个）。

    macOS 不提供公开接口，靠开源小工具 nowplaying-cli 读。它能看到所有
    向系统上报播放状态的应用：Apple Music、Spotify、网易云、QQ 音乐、
    浏览器里放的视频……所以用它是最接近「直接控制系统播放器」的办法。

    装：brew install nowplaying-cli
    """

    name = "系统"

    def _get(self, keys):
        ok, out = run(["nowplaying-cli", "get"] + keys)
        if not ok:
            return None
        lines = out.split("\n")
        if len(lines) < len(keys):
            lines += [""] * (len(keys) - len(lines))
        return dict(zip(keys, lines))

    def state(self):
        if not have("nowplaying-cli"):
            return None
        d = self._get(["title", "artist", "album", "duration",
                       "elapsedTime", "playbackRate"])
        if not d:
            return None
        rate = num(d.get("playbackRate"), 0)
        title = d.get("title", "").strip()
        if title == "null":
            title = ""
        if not title and rate == 0:
            return None                       # 系统里没有东西在放
        artist = d.get("artist", "").strip()
        if artist == "null":
            artist = ""
        album = d.get("album", "").strip()
        if album == "null":
            album = ""
        return {"title": title, "artist": artist, "album": album,
                "duration": num(d.get("duration")),
                "position": num(d.get("elapsedTime")),
                "playing": rate > 0,
                "cover": "sys|%s|%s" % (artist, title)}

    def cmd(self, body):
        c = body.get("cmd")
        if c == "toggle":
            run(["nowplaying-cli", "togglePlayPause"])
        elif c == "play":
            run(["nowplaying-cli", "play"])
        elif c == "pause":
            run(["nowplaying-cli", "pause"])
        elif c == "stop":
            run(["nowplaying-cli", "pause"])
        elif c == "next":
            run(["nowplaying-cli", "next"])
        elif c == "prev":
            run(["nowplaying-cli", "previous"])
        elif c == "seek":
            if "position" in body:
                run(["nowplaying-cli", "setElapsedTime", "%.2f" % max(0.0, num(body["position"]))])
            elif "delta" in body:
                cur = num((self._get(["elapsedTime"]) or {}).get("elapsedTime"))
                run(["nowplaying-cli", "setElapsedTime", "%.2f" % max(0.0, cur + num(body["delta"]))])

    def cover_bytes(self, want):
        # 系统正在播放的封面：nowplaying-cli 能把 artworkData 原样吐出来
        if not want or not want.startswith("sys|"):
            return None
        try:
            p = subprocess.run(["nowplaying-cli", "get-raw", "artworkData"],
                               capture_output=True, timeout=8)
            blob = p.stdout or b""
        except Exception:                        # noqa: BLE001
            return None
        if not looks_like_image(blob):
            return None
        return shrink(blob)


def looks_like_image(blob):
    """确认拿到的是图片字节（JPEG / PNG / GIF / BMP），否则不给设备发垃圾数据。"""
    if not blob or len(blob) < 12:
        return False
    if blob[:3] == b"\xff\xd8\xff":
        return True
    if blob[:8] == b"\x89PNG\r\n\x1a\n":
        return True
    if blob[:4] in (b"GIF8", b"BM\x00\x00"):
        return True
    if blob[:4] == b"RIFF" and blob[8:12] == b"WEBP":
        return True
    return False


COVER_PX = 360          # 封面生成尺寸：设备最大画到约 345px，给到 360 就不用放大
COVER_QUALITY = 70      # sips 的质量参数（0-100），在清晰度和体积间取平衡


def shrink(blob):
    """把封面统一缩到 COVER_PX 见方以内，保证设备拿到的图不会被放大。"""
    if not blob or not looks_like_image(blob):
        return None
    if not have("sips"):
        return blob
    src = "/tmp/mr_in_%d" % threading.get_ident()
    dst = "/tmp/mr_out_%d" % threading.get_ident()
    try:
        with open(src, "wb") as fh:
            fh.write(blob)
        ok, _ = run(["sips", "-Z", str(COVER_PX), "-s", "formatOptions",
                     str(COVER_QUALITY), "-s", "format", "jpeg", src, "--out", dst])
        if ok:
            with open(dst, "rb") as fh:
                out = fh.read()
            if out:
                return out
    except OSError:
        pass
    finally:
        # 临时文件用完就删，不在 /tmp 里攒
        for p in (src, dst):
            try:
                if os.path.exists(p):
                    os.remove(p)
            except OSError:
                pass
    return blob


# ---------------------------------------------------------------- 状态与分发

BACKEND = None
LOCK = threading.Lock()
COVER_LOCK = threading.Lock()      # 预生成与实时取图不能同时写同一个临时文件
COVER_CACHE = {"key": None, "blob": None}
LOG_LOCK = threading.Lock()


def current_cover():
    """当前歌曲封面字节；没有就 None（设备画占位图）。"""
    with LOCK:
        b = BACKEND
    if b is None:
        b = pick()
        with LOCK:
            BACKEND = b
    if b is None:
        return None
    try:
        st = b.state() or {}
    except Exception:                            # noqa: BLE001
        return None
    want = st.get("cover")
    if not want:
        return None
    if COVER_CACHE["key"] == want and COVER_CACHE["blob"]:
        return COVER_CACHE["blob"]          # 预生成过：0 ms 命中
    with COVER_LOCK:
        # 等锁的期间预生成可能已经把它做好了，再查一次
        if COVER_CACHE["key"] == want and COVER_CACHE["blob"]:
            return COVER_CACHE["blob"]
        try:
            blob = b.cover_bytes(want)
        except Exception:                        # noqa: BLE001
            blob = None
        if blob:
            COVER_CACHE["key"] = want
            COVER_CACHE["blob"] = blob
            return blob
    return None


def prewarm_cover_loop():
    """后台预告封面：切歌后立刻生成好，设备来取时直接命中缓存。

    设备只在切歌后立刻取一次，如果那时还没备好就得等下载+缩放，
    所以这里每 1.5 秒看一眼当前曲目，换了就提前做。
    """
    last_want = None
    while True:
        try:
            with LOCK:
                b = BACKEND
            if b is None:
                # 启动时播放器还没开：先自己找一个，找到后就开始提前备图
                found = pick()
                if found is not None:
                    with LOCK:
                        BACKEND = found
                    b = found
            if b is not None:
                st = b.state() or {}
                want = st.get("cover")
                if want and want != last_want:
                    last_want = want
                    with COVER_LOCK:
                        if COVER_CACHE["key"] != want:
                            blob = b.cover_bytes(want)
                            if blob:
                                COVER_CACHE["key"] = want
                                COVER_CACHE["blob"] = blob
                elif not want:
                    last_want = None
        except Exception:                        # noqa: BLE001
            pass
        time.sleep(1.5)


EMPTY = {"title": "", "artist": "", "album": "", "duration": 0, "position": 0,
         "playing": False, "cover": None}


def candidates():
    """按顺序尝试：先系统「正在播放」，再各家播放器自己的接口。"""
    out = []
    if have("nowplaying-cli"):
        out.append(NowPlaying())          # 覆盖所有向系统上报的应用
    if have("osascript"):
        out.append(MusicApp())
        out.append(Spotify())
    if have("playerctl"):
        out.append(Playerctl())
    return out


def pick():
    """挑一个真的在放歌的播放器。"""
    for b in candidates():
        try:
            st = b.state()
        except Exception:                        # noqa: BLE001
            st = None
        if st and (st.get("title") or st.get("playing")):
            return b
    return None


def current_state(host=""):
    global BACKEND
    with LOCK:
        b = BACKEND
    if b is None:
        b = pick()
        with LOCK:
            BACKEND = b
    st = None
    if b is not None:
        try:
            st = b.state()
        except Exception:                        # noqa: BLE001
            st = None
    if st is None:
        with LOCK:
            BACKEND = None
        b2 = pick()
        with LOCK:
            BACKEND = b2
        if b2 is None:
            return shape({}, "", host)
        try:
            st = b2.state() or {}
        except Exception as e:                   # noqa: BLE001
            return {"ok": False, "error": str(e), "empty": True}
        b = b2
    return shape(st, b.name, host)


def shape(st, player, host):
    """把内部状态转成设备端依赖的契约字段。

    字段（不可改名）：title artist album playing state position duration
    progressPercent cover hasCover volume empty sync syncDrift
    """
    title = (st.get("title") or "").strip()
    artist = (st.get("artist") or "").strip()
    album = (st.get("album") or "").strip()
    duration = max(0.0, num(st.get("duration")))
    position = max(0.0, num(st.get("position")))
    if duration and position > duration:
        position = duration
    playing = bool(st.get("playing"))
    empty = (not title) and (not playing)
    state = "idle" if empty else ("playing" if playing else "paused")

    has_cover = bool(st.get("cover"))
    cover = ""
    if has_cover and host:
        # 绝对 URL，带 ?v= 版本号：切歌就变，设备靠它判断要不要重取
        ver = urllib.parse.quote(str(st.get("cover"))[:120], safe="")
        cover = "http://%s/cover?v=%s" % (host, ver)
    else:
        # 没拿到 Host 头就宁可不给地址：给一个设备请求不了的相对路径
        # （如 "sys|歌手|歌名"）只会让设备白白重试。
        cover = ""

    sync = "ok"
    drift = 0.0
    # 播放中位置不应该落在总时长之外，否则算一次修正
    if playing and duration and position > duration + 1:
        sync = "corrected"
        drift = position - duration
        position = duration

    return {
        "ok": True,
        "player": player,
        "title": title,
        "artist": artist,
        "album": album,
        # 兼容别名
        "name": title,
        "song": title,
        "singer": artist,
        "playing": playing,
        "state": state,
        "position": round(position, 2),
        "duration": round(duration, 2),
        "progressPercent": round(position / duration * 100, 1) if duration else 0,
        "cover": cover,
        "hasCover": has_cover,
        "volume": sys_volume(),
        "empty": empty,
        "sync": sync,
        "syncDrift": round(drift, 2),
    }


def get_cover(want):
    """兼容旧调用：取当前封面字节。"""
    return current_cover()


def host_of(handler):
    """设备访问时用的主机名（带端口），用它拼出品绝对封面 URL。"""
    raw = handler.headers.get("Host") or ""
    if raw:
        return raw
    return "%s:%d" % (lan_ip(), handler.server.server_address[1])


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        line = "  %s\n" % (fmt % args)
        sys.stderr.write(line)
        try:
            LOG_LOCK.acquire()
            with open(LOG_FILE, "a", encoding="utf-8") as fh:
                fh.write(time.strftime("%H:%M:%S ") + line)
        except OSError:
            pass
        finally:
            LOG_LOCK.release()

    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):                            # noqa: N802
        path = urllib.parse.urlparse(self.path)
        if path.path == "/api/state":
            self._send(200, json.dumps(current_state(host_of(self)), ensure_ascii=False))
        elif path.path in ("/api/cover", "/cover"):
            # 两种路径都支持：设备用的是 state.cover 里那个绝对 URL（/cover?v=...），
            # 以前的实现只处理 /api/cover，于是 /cover 直接 404——
            # 这就是「日志里没有封面请求 / 拿到 404」的根因之一。
            # v 参数内容忽略：总是返回当前歌曲封面
            blob = current_cover()
            if blob:
                ctype = "image/png" if blob[:8] == b"\x89PNG\r\n\x1a\n" else "image/jpeg"
                self._send(200, blob, ctype)
            else:
                self._send(404, b"")
        elif path.path in ("/", "/health"):
            st = current_state(host_of(self))
            self._send(200, json.dumps(
                {"ok": True, "helper": "music-remote", "player": st.get("player")},
                ensure_ascii=False))
        else:
            self._send(404, b"")

    def do_POST(self):                           # noqa: N802
        if urllib.parse.urlparse(self.path).path != "/api/cmd":
            self._send(404, b"")
            return
        try:
            n = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(n) or b"{}"
            body = json.loads(raw)
        except Exception:                        # noqa: BLE001
            self._send(400, json.dumps({"ok": False, "error": "bad_request"}))
            return
        cmd = (body or {}).get("cmd")

        # 音量：对手表发绝对值的 value，也兼容旧的 level / delta
        if cmd == "volume":
            if "value" in body:
                set_sys_volume(num(body["value"]))
            elif "level" in body:
                set_sys_volume(num(body["level"]))
            elif "delta" in body:
                set_sys_volume(sys_volume() + num(body["delta"]))
            self._send(200, json.dumps(current_state(host_of(self)), ensure_ascii=False))
            return

        if cmd == "mute":
            osa("set volume output muted not (output muted of (get volume settings))")
            self._send(200, json.dumps(current_state(host_of(self)), ensure_ascii=False))
            return

        with LOCK:
            b = BACKEND
        if b is None:
            b = pick()
            with LOCK:
                BACKEND = b
        if b is not None:
            try:
                b.cmd(body)
            except Exception as e:               # noqa: BLE001
                self._send(200, json.dumps({"ok": False, "error": str(e),
                                            "cmd": cmd}, ensure_ascii=False))
                return
            time.sleep(0.25)                     # 等播放器把状态更新过来
        out = current_state(host_of(self))
        out["cmd"] = cmd
        self._send(200, json.dumps(out, ensure_ascii=False))


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.168.1.100", 9))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def main():
    ap = argparse.ArgumentParser(description="墨水屏音乐遥控的 Mac 端小助手")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--daemon", action="store_true",
                    help="后台常驻，地址写进文件、不刷屏（安装的 app 用这个）")
    args = ap.parse_args()

    if args.daemon:
        sys.stdout = open(os.devnull, "w")
        sys.stderr = open(LOG_FILE, "a")

    b = pick()
    addr = "%s:%d" % (lan_ip(), args.port)
    write_address(addr)

    if not args.daemon:
        print("")
        print("  音乐遥控 · Mac 端小助手")
        print("  " + "-" * 38)
        if b:
            print("  找到播放器：%s" % b.name)
        else:
            print("  还没找到播放器。打开 Music / Spotify，")
            print("  或装一次 playerctl（brew install playerctl）后打开 Mygo。")
        print("")
        print("  在墨水屏的「设置 → 电脑地址」里填：")
        print("      %s" % addr)
        print("")
        print("  电脑和设备要在同一个 Wi-Fi。按 Ctrl+C 退出。")
        print("")

    srv = ThreadingHTTPServer((args.host, args.port), Handler)
    # 不论当前有没有找到播放器都开后台预生成：找到之后自然开始提前备图
    threading.Thread(target=prewarm_cover_loop, daemon=True).start()
    if args.daemon:
        note("音乐遥控已在运行", "播放器：%s · 设备填 %s" % (b.name if b else "未找到", addr))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        if not args.daemon:
            print("\n  已退出。")
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
