-- 入口：播放页 / 设置页 / 二维码页的切换，驱动轮询、时钟校准与按分钟刷新。
local Api = require("app.api")
local T = require("app.theme")
local Clock = require("app.clock")
local Main = require("app.main")
local Settings = require("app.settings")
local Qr = require("app.qr")

local screens = { main = Main, settings = Settings, qr = Qr }
local current = "main"
local wide_next = true
local minute_timer = nil
local last_night = nil -- 上一帧的深夜模式状态，用于定时切换时重画

-- 息屏保护：应用在前台时不因空闲自动关机。
-- keep_awake 一次最长 4 小时，而且是从调用时刻重新开始算，所以要定期续；
-- 这里满 3 小时续一次，留 1 小时余量。
local KEEP_AWAKE_MS = 4 * 60 * 60 * 1000
local KEEP_RENEW_MS = 3 * 60 * 60 * 1000
local awake_acc = 0

-- on_tick 的自我节奏：以前是固定 250ms，每秒醒 4 次，就算什么都不用干也在耗电。
-- 现在按「真正需要多久看一眼」来定：
-- TICK_IDLE_MS 无歌/暂停、不用画，只需看着轮询时刻和息屏续期；
-- TICK_PLAY_MS 在播放，要跟进度和黑胶转动；
-- TICK_FAST_MS 黑胶每 2 秒转一格，用 1 秒粒度把拍子对上。
local TICK_IDLE_MS = 3000
local TICK_PLAY_MS = 1000
local TICK_FAST_MS = 1000
local tick_ms = 0 -- 当前已设置给 set_tick 的周期，避免重复下发

-- 按当前状态选一个最懒的节拍：不需要动的时侯少醒几次，就是省电
local function want_tick_ms(ctx)
if current ~= "main" then return TICK_IDLE_MS end
-- 黑胶在转：每 2 秒要转一格，节拍得比它密才能及时画出来
if Main.wants_spin and Main.wants_spin(ctx) then return TICK_FAST_MS end
local st = Api.state()
if st and not st.empty and st.playing then return TICK_PLAY_MS end
return TICK_IDLE_MS
end

local function sync_tick(ctx)
local want = want_tick_ms(ctx)
if want == tick_ms then return end
tick_ms = want
ctx:set_tick(want)
end

local function go(ctx, name, params)
if screens[current].leave then screens[current].leave(ctx) end
current = name
screens[current].enter(ctx, go, params)
wide_next = true
-- 换页只用普通重画：系统会定期自动全刷，自己强调整屏反而多花一次上屏时间
sync_tick(ctx)
ctx:invalidate()
end

local function keep_awake(ctx, ms)
-- 2.18 之前没有这个能力，没有时安静地跳过
if not (ctx.device and ctx.device.keep_awake) then return end
ctx.device:keep_awake(ms)
end

-- 大号时间每分钟变化一次：对准下一个整分唤醒，醒来重取 now() 再对一次。
-- 不用 set_tick 每秒刷，省电；时间被重设后最多一分钟就恢复。
local function schedule_minute(ctx)
if minute_timer then minute_timer:cancel() end
local t = ctx.clock:now()
local wait = t.valid and (60 - t.second) * 1000 or 60000
minute_timer = ctx:after(wait, function(c)
-- 定时深夜模式：到点（20:00 / 06:00）自动切开，所以每分钟对一次
local now_night = T.night_now(c)
if last_night ~= nil and now_night ~= last_night then
last_night = now_night
c:invalidate("full")
else
last_night = now_night
c:invalidate()
end
schedule_minute(c)
end)
end

function on_load(ctx)
ctx.budget:extend()
T.preload(ctx)
-- 方向只保留 竖屏 / 横屏；旧存档里可能还存着已取消的 "default"，这里收正
local ori = ctx.state.orientation
if ori ~= "portrait" and ori ~= "landscape" then ori = "portrait" end
ctx.state.orientation = ori
local ok, err = ctx.screen:set_orientation(ori)
if ok == nil or ok == false then T.ori_failed = tostring(err or "unsupported") end
Api.set_host(ctx.state.host)
Api.on_change = function(c, mode) ctx:invalidate(mode) end
Api.on_state = function(c, st)
Clock.sync(c, st)
-- 开播/暂停时立刻换节拍：播放才需要一秒一看
sync_tick(c)
end
screens.main.enter(ctx, go)
Api.poll(ctx)
ctx:set_tick(TICK_IDLE_MS)
tick_ms = TICK_IDLE_MS
-- 定时深夜模式要靠时间推进，启动时先记下当前状态
last_night = T.night_now(ctx)
-- 一打开就锁住息屏，之后在 on_tick 里续期
keep_awake(ctx, KEEP_AWAKE_MS)
awake_acc = 0
schedule_minute(ctx)
end

function on_draw(ctx, g)
if wide_next then
wide_next = false
ctx.budget:extend()
end
screens[current].draw(ctx, g)
T.key_hints(ctx, g)
end

function on_input(ctx, ev)
return screens[current].input(ctx, ev) == true
end

function on_tick(ctx, dt_ms)
Api.tick(ctx, current == "main")
-- 电量缓存的计时基准跟着 tick 走（不读墙钟，避免校时/时区干扰）
Main.advance_clock(dt_ms)
-- 黑胶样式：攒够一拍才画一次，不在每个 tick 都刷屏
if current == "main" and Main.tick(ctx, dt_ms) then ctx:invalidate() end
-- 息屏保护续期：只在快到期时才再调一次，不必每个 tick 都发
awake_acc = awake_acc + (dt_ms or 0)
if awake_acc >= KEEP_RENEW_MS then
awake_acc = 0
keep_awake(ctx, KEEP_AWAKE_MS)
end
-- 醒来顺便看一眼该用多快的节拍：暂停、无歌、不在播放页时自动变慢
sync_tick(ctx)
end

function on_pause(ctx) Api.on_pause() end

function on_resume(ctx)
Api.on_resume(ctx)
-- 从后台回来重新锁一次息屏（后台期间原来的续期可能已过期）
keep_awake(ctx, KEEP_AWAKE_MS)
awake_acc = 0
end

function on_leave(ctx)
if minute_timer then minute_timer:cancel() minute_timer = nil end
if screens[current].leave then screens[current].leave(ctx) end
end
