-- 播放页：大封面、歌名歌手、进度条、音量条和三个主控按钮。
-- 不放地址、端口和操作提示；音量直接在这里调。
local Api = require("app.api")
local T = require("app.theme")
local Clock = require("app.clock")

local M = {}
local S = T.S
local LIGHT = T.LIGHT -- 淡一档的墨量，黑白屏上仍能看见

local go_next
local drag = nil -- 进度条拖动中：{ value = 0..1 }
local vol_drag = false -- 音量条拖动中

-- 滑条盒：进度条与音量条同高，逐档收紧时统一变矮
local function bar_box(gap, btn)
  local h = S.bar_h
  if gap == S.xs then h = 24 end
  return { h = h }
end

-- 「音量」标签占的宽度：按实测文字宽度 + 一个间距，不写死
local function vol_label_w(ctx)
  local f = T.f(ctx, F_LABEL)
  local ok, w = pcall(function() return f:measure(ctx.i18n:t("main.volume")) end)
  return (ok and w or 36) + S.sm
end

-- 音量数字占的宽度：按「100」预留，数字从 9 变到 100 时滑轨不跳
local function vol_num_w(ctx)
  local f = T.f(ctx, F_LABEL)
  local ok, w = pcall(function() return f:measure("100") end)
  return (ok and w or 36) + S.sm
end

-- 进度显示的前置补偿（毫秒）。
-- 墨水屏从“决定画”到“真正上屏”约 0.7 秒，这期间播放位置已经往前走了，
-- 所以直接画“此刻位置”到屏幕上时就显得慢半拍。这里把这段时间补上，
-- 让屏幕显示出这一帧真正上屏时的位置。
local DISPLAY_LEAD_MS = 800

-- 黑胶唱片的转动：攒够一段时间才重画一次，不在每个 tick 都刷屏
local SPIN_DEG_PER_MS = 12 / 1000 -- 每秒 12 度，一整圈 30 秒
local SPIN_STEP_MS = 2000 -- 每 2 秒刷一次，一次转 24 度
local spin_deg = 0
local spin_acc = 0
local clock_ready = false -- 大号时间的字形已光栅化过

-- 时间号数：宿主字号上限 96。苹果风的关键是「大而细」——
-- 不用粗体，靠字号和收紧的间距撑起分量，冒号换成两个圆点。
local F_CLOCK_P = { 96, 88, 80 }
local F_CLOCK_L = { 96, 88, 80 }
local F_TITLE, F_ARTIST, F_LABEL, F_DATE = 38, 22, 18, 20

local function fmt_time(sec)
if not sec then return "0:00" end
if sec < 0 then sec = 0 end
sec = math.floor(sec + 0.5)
return string.format("%d:%02d", sec // 60, sec % 60)
end

-- 大号时间：用系统字体排版，方正清楚，数字不晃动
local F_CLOCK_P = { 96, 88, 80 }
local F_CLOCK_L = { 96, 88, 80 }

-- 放不下就沿候选档降字号；宽度一律用 font:measure 量
local function pick_clock(ctx, sizes, text, max_w)
for _, px in ipairs(sizes) do
local f = T.f(ctx, px)
if f:measure(text, { tabular = true }) <= max_w then return f end
end
return T.f(ctx, sizes[#sizes])
end

-- 时间文本：等宽数字（tabular），分钟跳动时整行不会左右抖
local function draw_clock(g, r, text, f)
g:text(r.x, r.y + r.h // 2, text, {
font = f,
align = r.align or "left",
valign = "middle",
bold = true,
tabular = true,
})
end

-- 三个主控按钮：居中一排，宽窄按可用宽度收
local function button_row(L, x, w, y, h)
local gap = S.lg
local bw = math.min(84, (w - gap * 2) // 3)
local total = bw * 3 + gap * 2
local bx = x + (w - total) // 2
L.prev = { x = bx, y = y, w = bw, h = h }
L.play = { x = bx + bw + gap, y = y, w = bw, h = h }
L.next = { x = bx + (bw + gap) * 2, y = y, w = bw, h = h }
end

-- 状态提示只在异常时出现，并进日期那一行，不额外占一行
local function badge_text(ctx)
if Api.status == "unset" then return ctx.i18n:t("main.badge.unset") end
if Api.status ~= "ok" then return ctx.i18n:t("main.badge.down") end
local k = Api.notice_key(ctx)
if k then return ctx.i18n:t(k) end
return nil
end

-- 竖屏 / 横屏各一套，切换时必须重新排版，不横向拉伸
local function layout(ctx)
local w, h = ctx.screen.width, ctx.screen.height
local o = ctx.screen.occlusion
local left = o.left + S.margin
local right = w - o.right - S.margin
local portrait = h >= w
local top = o.top + S.sm
-- 水印占的那一条的上边：无触摸机型要避开底部按键提示栏
local wm_bottom = h - o.bottom
if not ctx.input.pointer then wm_bottom = wm_bottom - S.hint_bar end
-- 正文与按钮能排到哪：再让出水印那一条
local bottom = wm_bottom - S.xs - S.footer
local inner = right - left

local f18, ft, fa, fdate = T.f(ctx, F_LABEL), T.f(ctx, F_TITLE),
T.f(ctx, F_ARTIST), T.f(ctx, F_DATE)
local vb = bar_box(S.md, 84)   -- 滑条高度（后面按选定的间距档重算）
local time_text = Clock.text(ctx)
local date_text = Clock.date(ctx)
local badge = badge_text(ctx)
if badge and badge ~= "" then date_text = date_text .. " · " .. badge end

local L = { left = left, right = right, top = top, bottom = bottom,
inner = inner, portrait = portrait, w = w, h = h, wm_bottom = wm_bottom,
time_text = time_text, date_text = date_text, fdate = fdate }

-- 大号时间：竖屏居中，横屏靠左与日期同一行
local fclock
if portrait then
fclock = pick_clock(ctx, F_CLOCK_P, time_text, inner - (S.gear_hit + S.sm + S.battery + 2 + S.sm))
else
local dw = fdate:measure(date_text)
fclock = pick_clock(ctx, F_CLOCK_L, time_text, inner - dw - (S.gear_hit + S.sm + S.battery + 2 + S.sm))
end
local ch = fclock.line_height
local y0 = top + S.xs

-- ==== 右上角工具区：电量圆环 + 设置图标 ==================================
-- 【设计标注·布局】
-- 这两件东西成一列放在右上角，共用同一条竖直中轴，从左到右是：
--   电量圆环 ○  设置图标 ☰
-- 为什么放这里：右上角是屏幕天然的「状态区」，用户不会去那里找主体内容；
-- 而且它和设置图标同高，不额外占行，所以横竖屏的图案是同一套，位置体感一致。
-- 为什么要先算 zone_left：横屏时日期靠右对齐，如果不把这块区域报出来，
--   日期就会直接叠到电量圆环上（以前只避开了齿轮，现在多了一个环）。
-- 尺寸（单位 px）：
--   齿轮视觉 28、热区 48；电量圆环外径 24（小一号，不抢视线）。
--   两者间隔 16，圆环与文字区再隔 8。
local gy = y0 + (ch - S.gear) // 2
L.gear = { x = right - S.gear, y = gy, w = S.gear, h = S.gear }
L.gear_hit = { x = right - S.gear_hit, y = y0 + (ch - S.gear_hit) // 2,
w = S.gear_hit, h = S.gear_hit }
-- 电量圆环：与齿轮同一条水平中线（竖直居中于大时间那一行）
L.battery = { cx = L.gear.x - S.sm - S.battery // 2,
cy = y0 + ch // 2, d = S.battery }
-- 工具区左边界：电量圆环的左外沿（再往外留 2px 给充电时的小外圈）
local zone_left = L.gear.x - S.sm - S.battery - 2
L.zone_left = zone_left
-- 文字（日期）能用到的最右边：工具区再往左让出一个间距
local text_right = zone_left - S.sm -- ==== 右上角工具区结束 ====

local dh = (date_text ~= "") and fdate.line_height or 0
local y

if portrait then
-- 竖屏：时钟在「左边距 → 工具区」这段里居中
L.clock = { x = (left + text_right) // 2, y = y0, h = ch, f = fclock, align = "center" }
y = y0 + ch
if dh > 0 then
L.date = { x = left + inner // 2, y = y + S.xs, h = dh, f = fdate,
align = "center" }
L.date_max_w = text_right - left
 y = y + S.xs + dh
end
else
-- 横屏与日期同一行：时钟靠左，日期靠右对齐到 text_right（不压工具区）
L.clock = { x = left, y = y0, h = ch, f = fclock, align = "left" }
if dh > 0 then
L.date = { x = text_right,
y = y0 + (ch - dh) // 2, h = dh, f = fdate, align = "right" }
-- 日期右对齐，最左边不能撞到时钟
L.date_max_w = text_right - left
- fclock:measure(time_text, { tabular = true }) - S.md
end
y = y0 + ch
end

if Api.is_empty() then
-- 没在播放：只留大时间 + 日期 + 一行「未在播放」
local room = bottom - y
L.empty_line = { x = left, y = y + (room - ft.line_height) // 2,
w = inner, h = ft.line_height }
L.cover = { x = left + inner // 2, y = L.empty_line.y, w = 0, h = 0 }
return L
end

if portrait then
-- 先算封面以下固定内容的高度，剩下的在时钟与封面之间分配；
-- 逐档收紧（间距 → 按钮高度 → 封面下限），保证任何字体下都不越界、不截断。
local VARS = {
{ gap = S.md, btn = 84, cover_min = 300 },
{ gap = S.sm, btn = 78, cover_min = 300 },
{ gap = S.sm, btn = 74, cover_min = 280 },
{ gap = S.xs, btn = 70, cover_min = 240 },
{ gap = S.xs, btn = 66, cover_min = 200 },
}
local avail = bottom - y
local plan = VARS[#VARS]
local fixed, cover
for _, v in ipairs(VARS) do
local g1 = v.gap
local vbh = bar_box(g1, v.btn).h
-- 进度条 + 时间行 + 音量行（标签与轨道同一行）
local rest = g1 + ft.line_height + S.xs + fa.line_height + S.xs
+ vbh + S.xs + f18.line_height + g1
+ vbh + g1 + v.btn
local room = avail - (S.xs + rest)
if room >= v.cover_min then
plan, fixed, cover = v, rest, math.min(room, 340)
vb = bar_box(g1, v.btn)
break
end
end
if not cover then
local v = VARS[#VARS]
local vbh = bar_box(v.gap, v.btn).h
vb = bar_box(v.gap, v.btn)
fixed = v.gap + ft.line_height + S.xs + fa.line_height + S.xs
+ vbh + S.xs + f18.line_height + v.gap
+ vbh + v.gap + v.btn
cover = math.max(0, avail - (S.xs + fixed))
plan = v
end

-- 余下的空白上下均分，整块居中
local leftover = avail - (S.xs + fixed + cover)
if leftover > 0 then y = y + leftover // 2 end
y = y + S.xs

local side = cover
L.cover = { x = left + (inner - side) // 2, y = y, w = side, h = side }
y = y + side + plan.gap

L.title = { x = left, y = y, w = inner, cx = left + inner // 2 }
y = y + ft.line_height + S.xs
L.artist = { x = left, y = y, w = inner, cx = left + inner // 2 }
y = y + fa.line_height + S.xs

L.bar = { x = left, y = y, w = inner, h = vb.h }
y = y + vb.h + S.xs
L.time_row = { x = left, y = y, w = inner, h = f18.line_height }
y = y + f18.line_height + plan.gap

-- 音量行：左侧「音量」标签，右侧滑轨，最右边留给百分比数字
local vw = vol_label_w(ctx)
local nw = vol_num_w(ctx)
L.vol_label = { x = left, y = y + (vb.h - f18.line_height) // 2,
w = vw, h = f18.line_height }
L.volbar = { x = left + vw, y = y, w = inner - vw - nw, h = vb.h }
L.vol_num = { x = left + inner - nw, y = L.vol_label.y, w = nw, h = f18.line_height }
y = y + vb.h + plan.gap

button_row(L, left, inner, y, plan.btn)
else
-- 横屏：左侧大封面，右栏「歌名 → 歌手 → 进度 → 三个按钮」，两者居中对齐
local room = bottom - y - S.sm
local GAPS = {
{ gap = S.md, btn = 84 },
{ gap = S.sm, btn = 78 },
{ gap = S.xs, btn = 72 },
}
local pick = GAPS[#GAPS]
local need
for _, v in ipairs(GAPS) do
local vbh = bar_box(v.gap, v.btn).h
local n = ft.line_height + S.xs + fa.line_height + v.gap
+ vbh + S.xs + f18.line_height + v.gap
+ vbh + v.gap + v.btn
if n <= room then pick, need = v, n vb = bar_box(v.gap, v.btn) break end
end
if not need then
local v = GAPS[#GAPS]
local vbh = bar_box(v.gap, v.btn).h
vb = bar_box(v.gap, v.btn)
need = ft.line_height + S.xs + fa.line_height + v.gap
+ vbh + S.xs + f18.line_height + v.gap
+ vbh + v.gap + v.btn
end

local side = math.min(room, 280)
if side < 0 then side = 0 end
L.cover = { x = left, y = y + (room - side) // 2, w = side, h = side }

local rx = left + side + S.lg
local rw = right - rx
local by = L.cover.y + (side - need) // 2
if by < y then by = y end

L.title = { x = rx, y = by, w = rw }
L.artist = { x = rx, y = by + ft.line_height + S.xs, w = rw }
local py = L.artist.y + fa.line_height + pick.gap
L.bar = { x = rx, y = py, w = rw, h = vb.h }
L.time_row = { x = rx, y = py + vb.h + S.xs, w = rw, h = f18.line_height }
-- 音量行在进度条下面、按钮上面
local vy = L.time_row.y + f18.line_height + pick.gap
local vw = vol_label_w(ctx)
local nw = vol_num_w(ctx)
L.vol_label = { x = rx, y = vy + (vb.h - f18.line_height) // 2,
w = vw, h = f18.line_height }
L.volbar = { x = rx + vw, y = vy, w = rw - vw - nw, h = vb.h }
L.vol_num = { x = rx + rw - nw, y = L.vol_label.y, w = nw, h = f18.line_height }
button_row(L, rx, rw, vy + vb.h + pick.gap, pick.btn)
end
return L
end

local function draw_gear(ctx, g, L)
local img = ctx.package:image("ic_gear")
if img then
g:image(img, L.gear.x, L.gear.y, { w = S.gear, h = S.gear, color = LIGHT })
else
g:rect(L.gear.x, L.gear.y + S.gear // 2 - 1, S.gear, 2, { fill = true, color = LIGHT })
end
end

-- 电量快照缓存 -----------------------------------------------------------------
-- 电量接口本身不贵，但没必要每帧都问一次；而且插座/充电状态跳动会让画面无谓重画。
-- 每 BATTERY_CACHE_MS 重新读一次，和「分钟级变化」这个真实频率匹配。
local BATTERY_CACHE_MS = 30000
local battery_cache = nil -- { pct = 0..100 或 nil, charging = bool, rc = 毫秒时间戳 }
local battery_now_ms = 0     -- 由 on_tick 推进，不读墙钟，避免时区/校时干扰

-- 取电量：无法读取时 pct 为 nil（此时不画圆环，屏幕保持干净）。
-- percent 约定：0–100 的整数，读不到是 -1。
local function battery_read(ctx)
if battery_cache and (battery_now_ms - battery_cache.rc) < BATTERY_CACHE_MS then
return battery_cache
end
local b = ctx.device and ctx.device.battery and ctx.device:battery() or nil
local pct
if b and type(b.percent) == "number" and b.percent >= 0 then
pct = math.floor(b.percent + 0.5)
if pct < 0 then pct = 0 elseif pct > 100 then pct = 100 end
end
battery_cache = { pct = pct, charging = (b and b.charging) == true, rc = battery_now_ms }
return battery_cache
end

-- ==== 电量圆环：设计标注 ====================================================
-- 【参照】模仿 AI 客户端那种「额度小圆环」。它的本质是：
--   只有一段弧，没有底轨。弧有多长就是还剩多少，弧的「不完整」本身就是读数。
--   所以不能画满圈底轨 —— 一圈完整的底环会让它看起来永远是一个「O」（已经踩过）：
--   底轨一存在，不管电量多少，眼睛里先看到的都是一个封闭的圈，弧长就看不出来了。
--
-- 【表现】不写数字，只画一段从 12 点顺时针的弧：
--   25% 是右上一小段 · 50% 是右半边 · 75% 是缺一个口的圆 · 接近满格几乎闭环。
--   你不需要精确到百分比，扫一眼就知道多满 —— 这正是额度环好用的地方。
--
-- 【三个试错记录，别再改回去】
-- 1. 浅灰底轨 + 深色进度 —— 不行：黑白只有两级，8 号和 15 号墨上屏是同一个黑，
--    整圈一个颜色，完全读不出电量。
-- 2. 虚线表示剩余 —— 不行：半径才 13px，虚线段渲染成一圈缺口，像破损的圈。
-- 3. 细底轨 + 粗进度（1px vs 4px、2px vs 4px 都试过）—— 不行：底轨一存在，
--    视觉上先读到一个完整的 O，弧长被埋在环里，电量比例依旧看不出来。
--    逐像素模拟确认：去掉底轨、只留弧，比例才一眼可读。
--
-- 【尺寸】外径 S.battery = 30px（比齿轮 28 略大，因为只剩下半个环，小了更看不清）；
--   弧宽 4px。为什么弧宽取 4：2px 在弧的末端容易断成一截一截，4px 才连成一个
--   干净的弓形带；而且 4px 占 30px 直径的比例，与 AI 额度环的观感接近。
--
-- 【细节】
--   · 电量 < 20%：内孔点一个小实心圆，提醒充电（弧已经很短，不点一下容易错过）。
--   · 充电中：外面再套一道 1px 细圈（r + 3），代表「正在补电」。
--   · 读不到电量（percent = -1）：整个圆环不画，不留空坑。
local BATTERY_ARC_W = 4 -- 弧宽
local BATTERY_LOW = 20  -- 低于这个百分比就点中心圆提醒充电

local function draw_battery(ctx, g, L)
local b = L.battery
if not b or not b.d or b.d <= 0 then return end
local info = battery_read(ctx)
-- 读不到电量：不画，右侧只剩齿轮
if not info.pct then return end

local r = b.d // 2
-- 圆心取整：arc 内部按像素中心计算，半个像素的偏差会让弧的末端起毛刺
local cx, cy = math.floor(b.cx), math.floor(b.cy)
local pct = info.pct

-- 角度都取整：arc 只接整数度数，传小数会返回 invalid_argument 而整段不画
local START = -90            -- 12 点位置（0 度在正右、顺时针为正）
local used_end = math.floor(START + 360 * pct / 100)

-- 弧：从 12 点顺时针。只有这一段，没有底轨。
-- 100% 时整圈圆描：arc 首尾相差 360 度是「不绘制」，会把满格画成空的。
-- 太短（不足 12 度）时不画：那么短的弧只会成一个点，靠中心圆点提示即可。
if pct >= 100 then
g:circle(cx, cy, r, { line_width = BATTERY_ARC_W })
elseif used_end - START >= 12 then
g:arc(cx, cy, r, START, used_end, { line_width = BATTERY_ARC_W })
end

-- 电量低：内孔点一个小实心圆
if pct < BATTERY_LOW then
g:circle(cx, cy, 3, { fill = true })
end

-- 充电中：外面再套一道 1px 细圈（r + 3，与弧之间留 1px 空隙）
if info.charging then
g:circle(cx, cy, r + 3, { line_width = 1 })
end
end
-- ==== 电量圆环：设计标注结束 ================================================

local function draw_cover_album(ctx, g, box)
local img = Api.cover()
if img then
local iw, ih = img.width or box.w, img.height or box.h
-- 短边铺满方框，居中裁切；图比框大时是缩小，所以清晰
local scale = math.max(box.w / iw, box.h / ih)
local sw = math.min(iw, math.floor(box.w / scale + 0.5))
local sh = math.min(ih, math.floor(box.h / scale + 0.5))
-- 封面不跟随深夜模式：原样显示（整块由 draw_cover 统一 keep 住，这里直接画）
g:image(img, box.x, box.y, {
w = box.w, h = box.h,
src = { x = (iw - sw) // 2, y = (ih - sh) // 2, w = sw, h = sh },
})
else
local note = ctx.package:image("note")
if note then
local n = math.floor(box.w * 0.34)
g:image(note, box.x + (box.w - n) // 2, box.y + (box.h - n) // 2, { w = n, h = n })
end
end
g:rect(box.x, box.y, box.w, box.h, { line_width = S.line_thin, color = LIGHT })
end

-- 黑胶：盘面 + 刻纹 + 圆形封面当唱片贴纸 + 中孔，边缘一个小圆点让转动看得见
-- white = true 时画白色盘面（只在深夜模式下可选，白天固定黑色）
local function draw_cover_vinyl(ctx, g, box, white)
local cx, cy = box.x + box.w // 2, box.y + box.h // 2
local r = box.w // 2
local lr = math.floor(r * 0.56) -- 中芯贴纸（封面）半径
-- 盘面：黑胶是墨色、白胶是纸色；细节用相反的颜色，黑白两种都看得清
local disc = white and 0 or 15
local line = white and 15 or 0

g:circle(cx, cy, r, { fill = true, color = disc })

-- 刻纹：从中芯到盘边等距排一圈圈细线，黑白屏上才分得出层次
local inner, outer = lr + S.sm, r - S.sm
if outer > inner then
local n = math.min(6, math.max(2, (outer - inner) // 18))
local step = (outer - inner) // n
for i = 1, n do
g:circle(cx, cy, inner + step * (i - 1), { line_width = S.line_thin, color = line })
end
end

-- 圆形封面（唱片的中芯贴纸），有旋转能力就让贴纸跟着转
local img = Api.cover()
if img then
local opts = { w = lr * 2, h = lr * 2, radius = lr }
if ctx.capabilities.image_transform then opts.rotate = spin_deg end
-- 封面保持原样（整块由 draw_cover 统一 keep 住，这里直接画）
g:image(img, cx - lr, cy - lr, opts)
else
g:circle(cx, cy, lr, { fill = true, color = line })
local note = ctx.package:image("note")
if note then
local n = math.floor(lr * 0.9)
g:image(note, cx - n // 2, cy - n // 2, { w = n, h = n })
end
end

-- 中孔
local hr = math.max(4, math.floor(r * 0.06))
g:circle(cx, cy, hr, { fill = true, color = line })
g:circle(cx, cy, hr, { line_width = S.line_thin, color = disc })

-- 盘边的小圆点：贴纸转不动时，靠它在盘边上看出转速
local rad = math.rad(spin_deg - 90)
local mr = r - S.md // 2
local mx = cx + math.floor(math.cos(rad) * mr + 0.5)
local my = cy + math.floor(math.sin(rad) * mr + 0.5)
g:circle(mx, my, math.max(4, r // 22), { fill = true, color = line })
end

local function draw_cover(ctx, g, L)
local box = L.cover
if box.w <= 0 then return end
-- 封面整块保持原样：不随深夜模式反转。
-- 黑胶在深夜模式下一律用白色盘面（纸色盘 + 墨色刻纹），
-- 本身就是浅色，不需要垫底；白天仍是黑色盘面，与以前一致。
local white_disc = T.night_on(g)
T.keep(g, function(bg)
if (ctx.state.cover_style or "album") == "vinyl" then
draw_cover_vinyl(ctx, bg, box, white_disc)
else
draw_cover_album(ctx, bg, box)
end
end)
end

-- 唱片是否正在转：黑胶样式 + 有歌 + 在播放
local function wants_spin(ctx)
if (ctx.state.cover_style or "album") ~= "vinyl" then return false end
local st = Api.state()
if not st or st.empty or not st.playing then return false end
return true
end

-- 电量变了就重画：每挡 5%，一挡一两分钟才走到一格，不会频频刷屏
local function battery_tick(ctx)
local before = battery_cache and battery_cache.pct
local info = battery_read(ctx)
if not before or not info.pct then return false end
return math.abs(info.pct - before) >= 5
end

-- 由入口在 on_tick 里调用；返回 true 表示这一拍该重画了
M.wants_spin = wants_spin

-- 电量缓存的时间基准：用 tick 累加的毫秒，不读墙钟。
-- 入口每拍都会调用 M.tick，所以放这里推进就够。
function M.advance_clock(dt_ms)
battery_now_ms = battery_now_ms + (dt_ms or 0)
end

function M.tick(ctx, dt_ms)
-- 电量每 30 秒才重新读一次；整挡变了才请重画，不会因为电量读数微动而刷屏
if battery_tick(ctx) then return true end
if not wants_spin(ctx) then
spin_acc = 0
return false
end
spin_acc = spin_acc + (dt_ms or 0)
if spin_acc < SPIN_STEP_MS then return false end
-- rotate 只接整数（非整数会返回 invalid_argument 而整张图不画），这里取整
spin_deg = math.floor((spin_deg + spin_acc * SPIN_DEG_PER_MS) % 360)
spin_acc = 0
return true
end

function M.draw(ctx, g)
-- 深夜模式：整页交给反色画布，封面内部用 T.keep 保持原样
T.night_frame(ctx, g, function(cg)
M.paint(ctx, cg)
end)
end

function M.paint(ctx, g)
g:clear(0)
local L = layout(ctx)
local f18, ft, fa = T.f(ctx, F_LABEL), T.f(ctx, F_TITLE), T.f(ctx, F_ARTIST)
local st = Api.state()

-- 大号时间：系统字体，等宽数字 + 加粗，方正清楚，分钟跳动时不左右晃
if not clock_ready then
clock_ready = true
ctx.budget:extend()
end
draw_clock(g, L.clock, L.time_text, L.clock.f)
-- 日期与星期（连不上 / 提示只在异常时跟在后面，超宽时降字号）
if L.date then
local text = L.date_text
local f = T.fit(ctx, text, F_DATE, math.max(40, L.date_max_w or L.inner))
g:text(L.date.x, L.date.y + L.date.h // 2, text, {
font = f, align = L.date.align, valign = "middle", color = LIGHT,
})
end
draw_gear(ctx, g, L)
draw_battery(ctx, g, L)

if Api.is_empty() then
local line = L.empty_line
g:text(line.x + line.w // 2, line.y + line.h // 2, ctx.i18n:t("main.notPlaying"),
{ font = ft, align = "center", valign = "middle" })
T.watermark(ctx, g, L.wm_bottom)
return
end

draw_cover(ctx, g, L)

-- 歌名（最大）+ 歌手（次之、淡一档）
local title = (st.title ~= "" and st.title) or ctx.i18n:t("main.noTitle")
local artist = st.artist or ""
local ftitle = T.fit(ctx, title, F_TITLE, L.title.w)
if L.title.cx then
g:text(L.title.cx, L.title.y + ftitle.line_height // 2, title,
{ font = ftitle, align = "center", valign = "middle" })
if artist ~= "" then
local fartist = T.fit(ctx, artist, F_ARTIST, L.artist.w)
g:text(L.artist.cx, L.artist.y + fartist.line_height // 2, artist,
{ font = fartist, align = "center", valign = "middle", color = LIGHT })
end
else
g:text(L.title.x, L.title.y + ftitle.line_height // 2, title,
{ font = ftitle, valign = "middle" })
if artist ~= "" then
local fartist = T.fit(ctx, artist, F_ARTIST, L.artist.w)
g:text(L.artist.x, L.artist.y + fartist.line_height // 2, artist,
{ font = fartist, valign = "middle", color = LIGHT })
end
end

-- 进度条 + 两端短时间（拖动时只改本地显示）
do
local dur = Api.duration()
local pos, frac
if drag then
frac = drag.value
pos = dur and drag.value * dur or nil
else
-- 加上上屏延迟补偿：屏幕显示的应该是“这一帧真上屏时”的位置
pos = Api.position(ctx, DISPLAY_LEAD_MS)
frac = (pos and dur and dur > 0) and (pos / dur) or 0
if frac > 1 then frac = 1 end
end
g:text(L.time_row.x, L.time_row.y + L.time_row.h // 2, fmt_time(pos),
{ font = f18, valign = "middle" })
g:text(L.time_row.x + L.time_row.w, L.time_row.y + L.time_row.h // 2, fmt_time(dur),
{ font = f18, align = "right", valign = "middle", color = LIGHT })
T.track(g, L.bar, frac)
end

-- 音量：左侧标签，右侧滑轨，轨道后端写百分比
if L.volbar then
g:text(L.vol_label.x, L.vol_label.y + L.vol_label.h // 2,
ctx.i18n:t("main.volume"), { font = f18, valign = "middle" })
local v = Api.volume()
local frac = (v and v / 100) or 0
if frac < 0 then frac = 0 end
if frac > 1 then frac = 1 end
T.track(g, L.volbar, frac)
if v then
g:text(L.vol_num.x + L.vol_num.w, L.vol_num.y + L.vol_num.h // 2,
string.format("%d%%", math.floor(v + 0.5)),
{ font = f18, align = "right", valign = "middle", color = LIGHT })
end
end

-- 三个主控按钮
local playing = st and st.playing and not st.empty
T.icon(ctx, g, L.prev, "ic_prev", { icon = 34 })
T.icon(ctx, g, L.play, playing and "ic_pause" or "ic_play", { icon = 36, filled = true })
T.icon(ctx, g, L.next, "ic_next", { icon = 34 })

T.watermark(ctx, g, L.wm_bottom)
end

-- 操作 --------------------------------------------------------------------

local function go_settings(ctx)
if go_next then go_next(ctx, "settings") end
end

local function press(ctx, id)
if id == "prev" then Api.cmd(ctx, "prev")
elseif id == "next" then Api.cmd(ctx, "next")
elseif id == "play" then Api.cmd(ctx, "toggle") end
ctx:invalidate()
end

-- 松手才发跳转命令：拖动过程中只改本地显示
local function commit_drag(ctx)
if not drag then return end
local value = drag.value
drag = nil
local dur = Api.duration()
if dur and dur > 0 then Api.seek_to(ctx, value * dur) end
ctx:invalidate()
end

local function on_pointer(ctx, ev, L)
local x, y = ev.x, ev.y
local empty = Api.is_empty()

if ev.phase == "down" then
if not empty and L.volbar and T.hit(L.volbar, x, y) then
vol_drag = true
Api.set_volume(ctx, T.fraction(L.volbar, x) * 100)
ctx:invalidate()
return true
end
if not empty and T.hit(L.bar, x, y) then
drag = { value = T.fraction(L.bar, x) }
ctx:invalidate()
end
return true
end

if ev.phase == "move" then
if vol_drag and L.volbar then
-- 拖音量时连续发：每条都是一次绝对值设置，电脑端不会叠加
Api.set_volume(ctx, T.fraction(L.volbar, x) * 100)
ctx:invalidate()
return true
end
if drag then
drag.value = T.fraction(L.bar, x)
ctx:invalidate()
end
return true
end

if ev.phase == "cancel" then
drag = nil
vol_drag = false
ctx:invalidate()
return true
end

if ev.phase ~= "up" then return true end

if vol_drag then
vol_drag = false
if L.volbar then Api.set_volume(ctx, T.fraction(L.volbar, x) * 100) end
return true
end

if drag then
drag.value = T.fraction(L.bar, x)
commit_drag(ctx)
return true
end

if ev.gesture == "tap" then
if T.hit(L.gear_hit, x, y) then
go_settings(ctx)
return true
end
if T.hit(L.prev, x, y) then press(ctx, "prev")
elseif T.hit(L.play, x, y) then press(ctx, "play")
elseif T.hit(L.next, x, y) then press(ctx, "next")
elseif not empty and L.volbar and T.hit(L.volbar, x, y) then
Api.set_volume(ctx, T.fraction(L.volbar, x) * 100)
elseif not empty and T.hit(L.bar, x, y) then
local dur = Api.duration()
if dur and dur > 0 then Api.seek_to(ctx, T.fraction(L.bar, x) * dur) end
elseif T.hit(L.cover, x, y) then press(ctx, "play")
end
end
ctx:invalidate()
return true
end

function M.input(ctx, ev)
local L = layout(ctx)
if ev.type == "pointer" then return on_pointer(ctx, ev, L) end
if ev.type ~= "key" then return false end
if ev.key == "back" then
if drag then drag = nil ctx:invalidate() return true end
return false
end
if ev.phase ~= "up" then return true end
-- 上下键调音量（每次 5），左右键切歌，OK 播放/暂停；只有上下键的机型也能调音量
if ev.key == "left" then press(ctx, "prev")
elseif ev.key == "right" then press(ctx, "next")
elseif ev.key == "ok" then press(ctx, "play")
elseif ev.key == "up" then
local v = (Api.volume() or 0) + 5
if v > 100 then v = 100 end
Api.set_volume(ctx, v)
elseif ev.key == "down" then
local v = (Api.volume() or 0) - 5
if v < 0 then v = 0 end
Api.set_volume(ctx, v)
end
ctx:invalidate()
return true
end

function M.enter(ctx, go)
go_next = go
drag = nil
vol_drag = false
end

function M.leave(ctx) drag = nil vol_drag = false end

return M
