-- 和电脑端 Music Remote Helper 通信。
-- 契约（不可改）：GET /api/state、GET /api/cover?v=<版本>、POST /api/cmd。
-- 命令体：next / prev / play / pause / toggle / stop / mute
-- {"cmd":"seek","position":<整数秒>} {"cmd":"volume","level":0-100}
-- 请求调度只有一条规则：同一时刻只有一个在途请求。由 pump() 按优先级挑下一件事：
-- 用户的命令 → 紧急封面 → 到期的 state 轮询 → 普通封面。
-- 任何一次请求结束（成功、失败、超时）都会清掉在途标志并再调一次 pump，
-- 所以不会有「标志卡死、之后再也不发请求」的状态。
local M = {}

-- ---- 参数 ----------------------------------------------------------------
local T_STATE = 2000 -- state / 命令的期限
local T_COVER = 5000 -- 封面下载期限（任务书要求 5 秒）
local MIN_CMD_GAP = 300 -- 两条命令之间的最小间隔
local PROGRESS_RESEND = 1000 -- 播放中每秒重画一次进度：刷屏一帧 0.65 秒，正好跟得上
-- 状态轮询：只负责「发现变化」（切歌、暂停、音量），真正显示的内容靠命令回包与本地插值。
-- 切歌要快，所以播放中保持 1 秒；暂停/空状态放慢省电。
local POLL_PLAYING = 1000
local POLL_PAUSED = 4000
local POLL_EMPTY = 8000
local COVER_MAX_PX = 360 -- 封面解码上限
local COVER_CACHE_N = 3 -- 内存里留最近 3 张
-- 失败退避：1s → 2s → 5s → 10s → 30s，之后每 30s 一次，永不放弃
local COVER_BACKOFF = { 1000, 2000, 5000, 10000, 30000 }

-- ---- 对外可见的状态 ------------------------------------------------------
M.host = nil
M.status = "unset" -- unset 没填地址 / ok 已连上 / down 连不上
M.err = nil -- no_address / io_error / timeout / http_xxx
M.notice = nil -- { key = 词条, expire = 到期毫秒 }
M.seek_unsupported = false -- 该播放器不支持跳转，不再重试
M.on_change = nil -- 需要重画时由入口接管
M.on_state = nil -- 收到新 state 时由入口接管（时钟校准）

local st = nil -- 归一化后的最新状态
local base_pos, base_ms = nil, 0
local inflight = nil -- nil | "state" | "cmd" | "cover"
local cmds = {} -- 待发命令（命令体）
local cmd_last = -1e9
local poll_at = 0 -- 下次允许轮询的时刻
local pump -- 前向声明：上面几个发送函数都要回调它
local cover_job = nil -- 正在下载封面的请求 { job, url }，state 到期时可以让路
local cover_preempt -- 同上，先占位，send_cover 定义后再填
-- 每首歌的封面已经让过几次路。让过两次就必须让它下完，
-- 否则每秒一次的 state 轮询会把它反复抢掉，封面永远取不到。
local cover_yielded = {}
local poll_gap = POLL_PLAYING
local down_backoff = 1000 -- 连不上时的退避
local paused_by_ui = false
local last_progress = 0
local verify = nil -- { target = 秒, at = 毫秒 }：跳转后的自检
local test_done = nil -- 「测试连接」的完成回调

-- 封面：只有一份真相（state 里的 cover URL），图和解码结果都按 URL 记
local cv = {
url = nil, -- 当前这首要显示哪张（可能是还没取到）
img = nil, -- 已经解好、与 url 匹配的图
cache = {}, -- url -> 图像
order = {}, -- 最近的 url，最多 COVER_CACHE_N 条
tries = {}, -- url -> { n = 失败次数, at = 下次允许时刻, hard = 不再重试 }
urgent = nil, -- 「测试连接」要求立刻取的 URL
diag = { url = nil, result = nil, bytes = 0, skip = nil, cap = nil },
}

local pump -- 前向声明

local function now_ms(c) return c.clock:millis() end

local function redraw(c)
if M.on_change then M.on_change(c) end
end

-- 封面这类大面积图像变化后要求整屏重画，避免局部刷留下残影
local function redraw_full(c)
if M.on_change then M.on_change(c, "full") end
end

local function set_notice(c, key, ms)
M.notice = { key = key, expire = now_ms(c) + (ms or 3000) }
end

function M.notice_key(c)
if M.notice and now_ms(c) < M.notice.expire then return M.notice.key end
return nil
end

local function base_url() return "http://" .. M.host end

------------------------------------------------------------------ 封面缓存

local function release(img)
if img then pcall(function() img:release() end) end
end

local function cache_put(url, img)
local old = cv.cache[url]
if old and old ~= img then release(old) end
if not old then
cv.order[#cv.order + 1] = url
-- 运行时图像同时最多 8 张，超出后 decode 直接失败。
-- 所以淘汰时必须真的 release，否则切到第 9 首就再也取不到图。
while #cv.order > COVER_CACHE_N do
local gone = table.remove(cv.order, 1)
local g = cv.cache[gone]
cv.cache[gone] = nil
if g and cv.url ~= gone then release(g) end
end
end
cv.cache[url] = img
end

local function cache_clear()
for _, g in pairs(cv.cache) do release(g) end
cv.cache, cv.order = {}, {}
end

-- 当前这首的封面地址。优先用 state 里的 cover 字段；
-- 它是空串、相对路径或旧版服务端的 "sys|歌手|歌名" 这类占位符时，
-- 退回电脑端一直提供的 /api/cover（任务书里两种路径都支持，且 v 参数内容被忽略）。
-- 退避地址带上曲目标识当 v，切歌后地址就变了，不会把上一首的图当成本首的。
local function fallback_url()
if not M.host then return nil end
local tag = (st.title or "") .. "|" .. (st.artist or "")
local enc = tag:gsub("[^%w]", function(ch)
return string.format("%%%02X", ch:byte())
end)
return "http://" .. M.host .. "/api/cover?v=" .. enc
end

local function cover_url()
if not st or st.empty then return nil end
local u = st.cover
if type(u) == "string" and u:sub(1, 4) == "http" then return u end
if st.hasCover or (type(u) == "string" and u ~= "") then return fallback_url() end
return nil
end

-- 现在该不该去取；返回 nil 表示该取，返回字符串表示卡在哪一步（写进诊断）
local function cover_wait(c, url)
if not url then return "no_url" end
if cv.cache[url] then return "cached" end
local t = cv.tries[url]
if t then
if t.hard then return "no_decode" end
if t.at and now_ms(c) < t.at then return "backoff" end
end
return nil
end

local function cover_fail(c, url, why)
local t = cv.tries[url]
if not t then t = { n = 0 } cv.tries[url] = t end
t.n = t.n + 1
local i = t.n
if i > #COVER_BACKOFF then i = #COVER_BACKOFF end
t.at = now_ms(c) + COVER_BACKOFF[i]
cv.diag.url = url
cv.diag.result = why
cv.diag.bytes = 0
-- 失败只影响这一首，下一轮轮询按退避自动重试，不影响其他界面
redraw(c)
end

------------------------------------------------------------------ 状态归一化

local function normalize(res)
local playing = res.playing
if playing == nil then playing = (res.state == "playing") end
local state_str = res.state
if not state_str then state_str = playing and "playing" or "paused" end
local empty = (res.empty == true) or (state_str == "idle")
if empty then playing = false end
local cover = res.cover
if type(cover) ~= "string" then cover = nil end
return {
title = res.title or res.name or res.song or "",
artist = res.artist or res.singer or "",
album = res.album or "",
playing = playing and true or false,
state = state_str,
position = tonumber(res.position) or 0,
duration = tonumber(res.duration) or 0,
volume = tonumber(res.volume),
progressPercent = tonumber(res.progressPercent),
cover = cover,
-- 只要给了地址就当有封面，不单靠 hasCover 过严地关掉自己
hasCover = (res.hasCover == true) or (cover ~= nil and cover ~= ""),
empty = empty,
sync = res.sync,
syncDrift = tonumber(res.syncDrift) or 0,
serverTime = tonumber(res.serverTime),
serverTimeText = res.serverTimeText,
serverDateText = res.serverDateText,
serverWeekday = res.serverWeekday,
}
end

local function poll_gap_of(s)
if not s then return POLL_EMPTY end
if s.empty then return POLL_EMPTY end
if s.playing then return POLL_PLAYING end
return POLL_PAUSED
end

local function apply_state(c, res)
st = normalize(res)
base_pos = st.position
base_ms = now_ms(c)
M.status = "ok"
M.err = nil
down_backoff = 1000
poll_gap = poll_gap_of(st)
poll_at = now_ms(c) + poll_gap

cv.diag.cap = (c.capabilities and c.capabilities.image_decode) and true or false

-- 换歌 / 空状态：封面只认当前这首，不张冠李戴
if st.empty then
cv.url, cv.img = nil, nil
cache_clear()
cv.tries = {}
else
local u = cover_url()
if not u then
cv.url, cv.img = nil, nil
elseif cv.url ~= u then
cv.url = u
cv.img = cv.cache[u] -- 缓存命中就立刻换，否则先清旧图
cv.tries[u] = nil -- 新的一首：清掉退避，马上取
elseif cv.cache[u] then
cv.img = cv.cache[u]
end
end

-- 跳转自检：等了 1.5 秒再看真实位置对不对得上
if verify and not verify.done and now_ms(c) >= verify.at then
verify.done = true
local delta = math.abs((st.position or 0) - verify.target)
if delta > 5 then
M.seek_unsupported = true -- 该播放器不支持跳转，别再重试
set_notice(c, "main.seekUnsupported", 5000)
end
end

redraw(c)
if M.on_state then M.on_state(c, st) end
end

------------------------------------------------------------------ 各个请求

local function state_failed(c, why)
M.status = "down"
M.err = why or "io_error"
poll_at = now_ms(c) + down_backoff
down_backoff = math.min(down_backoff * 2, 60000) -- 连不上时最长 60 秒试一次，不必每秒白耗 WiFi
redraw(c)
end

local function send_state(c)
inflight = "state"
poll_at = now_ms(c) + poll_gap
local t0 = now_ms(c)
local job = c.net:request({ url = base_url() .. "/api/state", timeout_ms = T_STATE },
function(c2, res)
inflight = nil
local ok = false
if res.ok and res.status == 200 and res.body and res.body ~= "" then
local good, data = pcall(function() return c2.json:decode(res.body) end)
if not good or type(data) ~= "table" then
state_failed(c2, "bad_json")
else
for k, v in pairs(data) do
if v == c2.json.null then data[k] = nil end
end
if data.ok == false then
state_failed(c2, tostring(data.error or "helper_error"))
else
apply_state(c2, data)
ok = true
end
end
else
state_failed(c2, res.err or ("http_" .. tostring(res.status)))
end
-- 「测试连接」的回调：成功时报耗时，失败时报原因
if test_done then
local done = test_done
test_done = nil
if ok then done(true, now_ms(c2) - t0) else done(false, M.err) end
end
pump(c2)
end)
if not job then
inflight = nil
state_failed(c, "busy")
if test_done then local done = test_done test_done = nil done(false, "busy") end
end
end

local function send_cmd(c, body)
inflight = "cmd"
cmd_last = now_ms(c)
local job = c.net:request({
url = base_url() .. "/api/cmd",
method = "POST",
headers = { ["content-type"] = "application/json" },
body = c.json:encode(body),
timeout_ms = T_STATE,
}, function(c2, res)
inflight = nil
if res.ok and res.status == 200 and res.body and res.body ~= "" then
-- 响应本身就是一份最新 state，直接用它刷新界面，不等下一轮轮询
local good, data = pcall(function() return c2.json:decode(res.body) end)
if good and type(data) == "table" then
for k, v in pairs(data) do
if v == c2.json.null then data[k] = nil end
end
apply_state(c2, data)
end
else
M.status = "down"
M.err = res.err or ("http_" .. tostring(res.status))
set_notice(c2, "main.macDown", 4000)
redraw(c2)
end
pump(c2)
end)
if not job then
-- 没发出去（宿主暂时占用）：放回队首，下一拍再试，命令不丢
inflight = nil
table.insert(cmds, 1, body)
end
end

------------------------------------------------------------------ 封面请求

local function on_cover(c, url, res)
local d = cv.diag
d.url = url
if not res.ok then
cover_fail(c, url, res.err or "io_error")
return
end
if res.status ~= 200 then
if res.status == 404 then
-- 这一首暂时没有图：按最长的退避重试，不影响其他曲目
cv.tries[url] = { n = #COVER_BACKOFF, at = now_ms(c) + COVER_BACKOFF[#COVER_BACKOFF] }
d.result, d.bytes = "http_404", 0
redraw(c)
else
cover_fail(c, url, "http_" .. tostring(res.status))
end
return
end
local body = res.body
if not body or body == "" then
cover_fail(c, url, "empty_body")
return
end
if res.err == "limit_exceeded" then
-- 正文被截断，解出来一定是坏图
cover_fail(c, url, "too_large")
return
end

-- 没有解码能力：请求照样发出并记下结果（设置页据此说清原因，电脑端日志也能看到确实请求了）；
-- 这台设备画不出照片，所以按 30 秒的退避慢慢重试，不频繁打电脑。
if not (c.capabilities and c.capabilities.image_decode) or not c.image then
d.bytes, d.cap = #body, false
cover_fail(c, url, "no_decode")
return
end

local function decode()
local ok, img, err = pcall(function()
return c.image:decode(body, { max_w = COVER_MAX_PX, max_h = COVER_MAX_PX })
end)
if not ok then return nil, tostring(img) end
return img, err
end

local img, err = decode()
if not img and (err == "limit_exceeded" or err == "out_of_memory") then
-- 运行时图像名额满了：把不是当前这首的图真释放后再试一次
for u, g in pairs(cv.cache) do
if u ~= cv.url then
release(g)
cv.cache[u] = nil
end
end
cv.order = {}
img, err = decode()
end

if not img then
cover_fail(c, url, err or "decode_error")
return
end

cache_put(url, img)
if cv.url == url then cv.img = img end
cv.tries[url] = nil
d.result, d.bytes = "ok", #body
redraw_full(c)
end

local function send_cover(c, url)
inflight = "cover"
cv.diag.url = url
cv.diag.skip = nil
local mine = { url = url }
cover_job = mine
local job = c.net:request({ url = url, timeout_ms = T_COVER }, function(c2, res)
-- 被 state 抢走而取消的请求不算失败，也不计入重试次数
if cover_job ~= mine then return end
cover_job = nil
inflight = nil
cover_yielded[url] = nil
on_cover(c2, url, res)
pump(c2)
end)
if cover_job ~= mine then
-- 发出过程中就被抢了：直接取消
if job and job.cancel then pcall(function() job:cancel() end) end
return
end
if not job then
cover_job = nil
inflight = nil
cover_fail(c, url, "busy")
return
end
mine.job = job
end

-- state 到期时把正在跑的封面请求让出来：一次只能一个请求，
-- 封面下载如果很慢，切歌的新 state 就会卡在它后面，看起来就是「切了歌要等好几秒」。
-- 取消后这首的封面下一轮 pump 会重新取，不会丢；但同一首最多让两次，避免永远取不到。
cover_preempt = function(c)
if inflight ~= "cover" or not cover_job then return end
local mine = cover_job
local n = cover_yielded[mine.url] or 0
if n >= 2 then return end
cover_yielded[mine.url] = n + 1
cover_job = nil
inflight = nil
if mine.job and mine.job.cancel then pcall(function() mine.job:cancel() end) end
end

------------------------------------------------------------------ 调度

pump = function(c)
if not M.host then return end
local now = now_ms(c)

-- 已有请求在跑：正常等它完，但有两件急事可以抢占——
-- 用户刚下的命令，以及到期的 state 轮询（切歌就靠它发现）。
-- 以前这里直接 return，封面一下载就好几秒，期间切歌完全没反应。
if inflight then
-- 命令优先，其次 state；封面自己不让路（否则永远下不完）
if inflight == "cover" then
if #cmds > 0 and now - cmd_last >= MIN_CMD_GAP then
cover_preempt(c)
elseif now >= poll_at then
cover_preempt(c)
end
end
if inflight then return end
end

-- 1) 用户的命令优先：同一时刻只发一条，间隔 ≥300ms（不满足就等下一拍）
if #cmds > 0 then
if now - cmd_last >= MIN_CMD_GAP then
send_cmd(c, table.remove(cmds, 1))
end
return
end

-- 2)「测试连接」要求立刻取的封面
if cv.urgent then
local u = cv.urgent
cv.urgent = nil
if not cv.cache[u] then
send_cover(c, u)
return
end
end

-- 3) 到期的 state 轮询（用户最关心的信息，优先于普通封面）
if now >= poll_at then
send_state(c)
return
end

-- 4) 封面：每次 pump 都重新判断该不该取，失败按退避重试，永不放弃
local url = cover_url()
local why = cover_wait(c, url)
cv.diag.skip = why
if url and not why then send_cover(c, url) end
end

------------------------------------------------------------------ 对外接口

function M.set_host(host)
if host == M.host then return end
M.host = host
st = nil
cv.url, cv.img, cv.urgent = nil, nil, nil
cv.tries = {}
cache_clear()
cv.diag = { url = nil, result = nil, bytes = 0, skip = nil, cap = nil }
base_pos = nil
inflight = nil
cmds = {}
M.err = nil
M.seek_unsupported = false
down_backoff = 1000
cover_yielded = {}
cover_job = nil
poll_gap = POLL_PLAYING
poll_at = 0
M.status = host and "down" or "unset"
end

function M.state() return st end

function M.is_empty() return (not st) or st.empty end

function M.duration()
if not st then return nil end
local d = st.duration
if not d or d <= 0 then return nil end
return d
end

function M.volume()
if not st then return nil end
return st.volume
end

-- 两次轮询之间用本地时钟插值，收到新 state 时以服务端为准。
-- lead_ms：把显示位置往前推这么多毫秒，用来抵消墨水屏上屏延迟，
-- 让屏幕上看到的时间等于这一帧真正上屏时的播放位置。
function M.position(c, lead_ms)
if not st then return nil end
local p = base_pos or 0
if st.playing and not st.empty then
local advance = (now_ms(c) - base_ms) & 0x7FFFFFFF
advance = advance + (lead_ms or 0)
p = p + advance / 1000
end
local d = M.duration()
if d and p > d then p = d end
if p < 0 then p = 0 end
return p
end

-- 只画与当前曲目匹配的图，不张冠李戴
function M.cover()
if not st or st.empty then return nil end
if cv.url ~= cover_url() then return nil end
return cv.img
end

function M.cover_pending()
if not st or st.empty then return false end
if not cover_url() then return false end
return cv.img == nil
end

function M.cover_diag() return cv.diag end

------------------------------ 诊断（设置页显示，帮用户自己看出卡在哪一步）

local function diag_code()
if not st then return M.host and "no_state" or "no_address" end
if st.empty then return "no_music" end
local u = cover_url()
if not u then return "no_url" end
local d = cv.diag
-- 这一首已经有过结果：直接报它（ok / http_404 / timeout / no_decode ...）
if d.url == u and d.result then
if d.result == "ok" then
local k = (d.bytes or 0) // 1024
if k <= 0 then k = 1 end
return "ok|" .. k
end
return d.result
end
if cv.cache[u] then return "ok_cached" end
return "wait|" .. (d.skip or "pending")
end

function M.diag_text() return diag_code() end

-- 诊断用的两行信息：结果码 + 正在用的地址 + 有没有解码能力
function M.cover_report()
return {
code = diag_code(),
url = cv.diag.url or cover_url(),
cap = cv.diag.cap,
}
end

function M.force_cover(c, done)
local u = cover_url()
if not u then
if done then done(false, "no_url") end
return
end
cv.tries[u] = nil
if cv.cache[u] then
if done then done(true, u) end
return
end
cv.urgent = u
if done then done(true, u) end
pump(c)
end

function M.test(c, done)
if not M.host then
if done then done(false, "no_address") end
return
end
test_done = done
poll_at = 0
pump(c)
end

function M.poll(c)
if not M.host then
M.status = "unset"
return
end
pump(c)
end

function M.poll_soon(c)
poll_at = 0
M.poll(c)
end

-- 命令入队：seek / volume 这类可合并的只留最后一条
local function enqueue(body)
local name = body.cmd
if name == "seek" or name == "volume" then
for i = #cmds, 1, -1 do
if cmds[i].cmd == name then table.remove(cmds, i) end
end
end
if #cmds < 8 then cmds[#cmds + 1] = body end
end

local function cmd(c, name, extra)
if not M.host then return false end
local body = { cmd = name }
if extra then
for k, v in pairs(extra) do body[k] = v end
end
enqueue(body)
pump(c)
return true
end

function M.cmd(c, name, extra) return cmd(c, name, extra) end

-- 绝对位置跳转（整数秒）
function M.seek_to(c, sec)
if not M.host then return false end
if M.seek_unsupported then
set_notice(c, "main.seekUnsupported", 3000)
return false
end
local target = math.floor(sec + 0.5)
if target < 0 then target = 0 end
local d = M.duration()
if d and target > d then target = math.floor(d) end
cmd(c, "seek", { position = target })
-- 1.5 秒后自检一次：位置没到位就是这台播放器不支持跳转
verify = { target = target, at = now_ms(c) + 1500, done = false }
return true
end

-- 绝对音量（0-100 整数）：电脑端认 level，同时也带上 value 兼容旧版本
function M.set_volume(c, value)
if not M.host then return false end
local v = math.floor(value + 0.5)
if v < 0 then v = 0 end
if v > 100 then v = 100 end
cmd(c, "volume", { level = v, value = v })
return true
end

function M.tick(c, show_progress)
if not M.host then return end
if not paused_by_ui then pump(c) end
local t = now_ms(c)
if show_progress and st and st.playing and not st.empty
and t - last_progress >= PROGRESS_RESEND then
last_progress = t
redraw(c)
end
end

function M.on_pause() paused_by_ui = true end

function M.on_resume(c)
paused_by_ui = false
poll_at = 0
pump(c) -- 回到前台立刻补一次
end

function M.clear_seek_flag() M.seek_unsupported = false end

return M
