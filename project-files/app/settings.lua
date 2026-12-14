-- 设置页：地址与端口、测试连接、屏幕方向、封面样式、音量、两个二维码入口、关于。
-- 播放页不放任何配置，全都收在这里。
local Api = require("app.api")
local T = require("app.theme")

local M = {}
local S = T.S
-- 应用版本号：与 manifest.json 的 version 保持一致。
-- 改版本时记得同步改这里——设备上没地方能直接读到 manifest，
-- 所以界面上这个号是判断「设备上是不是新版」的唯一依据。
local APP_VERSION = "0.2.34"
local go_next
local focus = "host" -- 当前焦点行的标识（字符串，新增/隐藏行时不会错位）
local test_result = nil
local first_paint = false -- 设置页第一次绘制时放宽预算
local ori_error = nil -- 切方向失败时的原因（设备或预览不支持时提示一下）

-- 当前这一屏上有哪些行，顺序即上下键的顺序
local function row_ids(L)
local ids = { "host" }
for _, item in ipairs(SLOTS) do ids[#ids + 1] = "slot_" .. item.id end
ids[#ids + 1] = "test"
ids[#ids + 1] = "ori"
ids[#ids + 1] = "style"
ids[#ids + 1] = "night"
ids[#ids + 1] = "qrGet"
ids[#ids + 1] = "qrFb"
ids[#ids + 1] = "back"
return ids
end

local function index_of(ids, key)
for i, v in ipairs(ids) do if v == key then return i end end
return nil
end

-- 封面诊断码 → 词条。诊断行常驻，用户不用点「测试连接」也能一眼看出卡在哪。
local DIAG_KEY = {
no_address = "diag.noAddress",
no_state = "diag.noState",
no_music = "diag.noMusic",
no_url = "diag.noUrl",
ok_cached = "diag.okCached",
http_404 = "diag.http404",
timeout = "diag.timeout",
io_error = "diag.ioError",
no_network = "diag.noNetwork",
decode_error = "diag.decode",
invalid_argument = "diag.decode",
too_large = "diag.tooLarge",
limit_exceeded = "diag.tooLarge",
empty_body = "diag.empty",
no_decode = "diag.noDecode",
bad_json = "diag.badState",
helper_error = "diag.badState",
}

-- 把诊断码翻成一句人话；返回 nil 表示没有可说的（正常且已有图时不占地方）
local function diag_line(ctx)
local rep = Api.cover_report()
local code = rep.code or ""
local head, arg = code:match("^([%w_]+)|(.*)$")
local key, val = head or code, arg
if key == "ok" then
local kb = tonumber(val) or 0
return ctx.i18n:t("diag.ok", { kb = kb })
end
if key == "wait" then return ctx.i18n:t("diag.wait") end
local k = DIAG_KEY[key]
if k then return ctx.i18n:t(k) end
return code ~= "" and ctx.i18n:t("diag.other", { code = code }) or nil
end

local ORI = {
{ id = "portrait", key = "settings.oriPortrait" },
{ id = "landscape", key = "settings.oriLandscape" },
}

local STYLE = {
{ id = "album", key = "settings.styleAlbum" },
{ id = "vinyl", key = "settings.styleVinyl" },
}

-- 深夜模式：关闭 / 开启 / 定时（20:00–06:00）
local NIGHT = {
{ id = "off", key = "settings.nightOff" },
{ id = "on", key = "settings.nightOn" },
{ id = "auto", key = "settings.nightAuto" },
}

-- 两个快捷端口：点一下直接切到对应地址；长按改里面的地址与端口
local SLOTS = {
{ id = "host", key = "settings.slot.host" },
{ id = "phone", key = "settings.slot.phone" },
}
-- 每个快键自己存的地址；没存过时给一个合理默认
local SLOT_DEFAULT = {
host = "192.168.1.100:8765",
phone = "192.168.1.100:8766",
}

-- 编辑框标题的词条（不拼接键名，免得词条检查报失踪）
local SLOT_TITLE = {
host = "settings.slot.hostTitle",
phone = "settings.slot.phoneTitle",
}

local function slot_host(ctx, id)
local v = ctx.state.slot_host and ctx.state.slot_host[id]
if type(v) == "string" and v ~= "" then return v end
return SLOT_DEFAULT[id] or ""
end

-- 这个快键是不是还没存过自己的地址（没设过就不能拿占位地址去连）
local function slot_unset(ctx, id)
local v = ctx.state.slot_host and ctx.state.slot_host[id]
return not (type(v) == "string" and v ~= "")
end

local function slot_rects(L)
if not L.slot then return {} end
local out = {}
local w = (L.slot.w - S.xs) // 2
for i = 1, 2 do
out[i] = { x = L.slot.x + (i - 1) * (w + S.xs), y = L.slot.y, w = w, h = L.slot.h }
end
out[2].w = L.slot.x + L.slot.w - out[2].x
return out
end

-- 块与块之间的间距从宽到紧逐档试，保证小屏或大字体下也不越界
local GAPS = { S.sm, S.xs, 6 }

local function stack(heights, y0, gap)
local out, y = {}, y0
for i, h in ipairs(heights) do
out[i] = { y = y, h = h }
y = y + h + gap
end
return out, y - gap
end

local function layout(ctx)
local w, h = ctx.screen.width, ctx.screen.height
local o = ctx.screen.occlusion
local left = o.left + S.margin
local right = w - o.right - S.margin
local top = o.top + S.margin
local inner = right - left
local portrait = h >= w
local limit = h - o.bottom
if not ctx.input.pointer then limit = limit - S.hint_bar end

local f14, f18, f20, f24 = T.f(ctx, 14), T.f(ctx, 18), T.f(ctx, 20), T.f(ctx, 24)
local L = { left = left, right = right, top = top, inner = inner,
portrait = portrait, limit = limit, w = w, h = h }

L.header = { x = left, y = top, w = inner, h = f20.line_height }
local header_bottom = top + f20.line_height + S.sm

L.back = { x = left, y = limit - S.footer - S.sm - 56, w = inner, h = 56 }
local about_h = f18.line_height
local diag_h = f14.line_height
-- 「同一 WiFi」提示：两行小字。系统字体下中文一行约 20 字，
-- 26 个字左右要分两行才放得开，不会缩到看不清。
local wifi_lines = 2
local wifi_h = f14.line_height * wifi_lines + S.xs

local addr_h = S.sm + f18.line_height + S.xs + f24.line_height + S.sm
local row_h = 56
local label_gap = 6
local seg_block = f18.line_height + label_gap + row_h -- 标签 + 分段控件
local pair_block = seg_block   -- 方向 + 样式并排占一行
local night_block = seg_block  -- 深夜模式单独占一行

local pair_gap = S.md
-- 地址卡片与右侧两个快键分享同一行：左边保留手动输入，右边放“电脑”“手机”
-- 快键占 2/5，至少 150px；地址框至少 180px，狭小时按比例分
local function addr_split(total)
local slot_w = math.max(150, total * 2 // 5)
local addr_w = total - slot_w - S.xs
if addr_w < 180 then
slot_w = math.max(120, total * 2 // 5)
addr_w = total - slot_w - S.xs
end
if addr_w < 120 then addr_w = math.max(120, total // 2) slot_w = total - addr_w - S.xs end
return addr_w, slot_w
end

if portrait then
-- 竖屏：一块一块往下排，剩余高度均分到各块之间
local addr_w = addr_split(inner)
local heights = { addr_h, wifi_h, row_h, pair_block, night_block, row_h * 2 + S.xs }
local about_y = L.back.y - S.md - about_h
local diag_y = about_y - diag_h - S.xs
local gap = GAPS[1]
for _, g in ipairs(GAPS) do
local _, bottom = stack(heights, header_bottom, g)
gap = g
if bottom <= diag_y - S.sm then break end
end
local places, bottom = stack(heights, header_bottom, gap)
local leftover = diag_y - S.sm - bottom
if leftover > 0 then
local extra = leftover // #places
for i = 1, #places do places[i].y = places[i].y + extra * (i - 1) end
end

L.address = { x = left, y = places[1].y, w = addr_w, h = places[1].h }
L.slot = { x = left + addr_w + S.xs, y = places[1].y,
w = inner - addr_w - S.xs, h = places[1].h }
L.test = { x = left, y = places[3].y, w = inner, h = places[3].h }
-- 提示小字紧跟地址卡片，放在「测试连接」上面：用户填地址时最该看到它
L.wifi = { x = left, y = places[2].y, w = inner, h = places[2].h }

local half = (inner - pair_gap) // 2
local sy = places[4].y
L.ori_label = { x = left, y = sy, w = half, h = f18.line_height }
L.ori = { x = left, y = sy + f18.line_height + label_gap, w = half, h = row_h }
L.style_label = { x = left + half + pair_gap, y = sy, w = half, h = f18.line_height }
L.style = { x = left + half + pair_gap, y = sy + f18.line_height + label_gap,
  w = inner - half - pair_gap, h = row_h }

-- 深夜模式：整行三段
local ny = places[5].y
L.night_label = { x = left, y = ny, w = inner, h = f18.line_height }
L.night = { x = left, y = ny + f18.line_height + label_gap, w = inner, h = row_h }

L.qr_get = { x = left, y = places[6].y, w = inner, h = row_h }
L.qr_fb = { x = left, y = places[6].y + row_h + S.xs, w = inner, h = row_h }

L.diag = { x = left, y = diag_y, w = inner, h = diag_h }
L.about = { x = left, y = about_y, w = inner, h = about_h }
else
-- 横屏：左栏配置，右栏二维码、诊断与关于，返回按钮贴在右栏底部
local colw = (inner - S.lg) // 2
local rx = left + colw + S.lg
local chalf = (colw - pair_gap) // 2

local heights = { addr_h, wifi_h, row_h, pair_block, night_block }
-- 左栏不能压到最底的水印那一行
local col_limit = limit - S.footer - S.xs
local gap = GAPS[#GAPS]
for _, g in ipairs(GAPS) do
  local _, bottom = stack(heights, header_bottom, g)
  gap = g
  if bottom <= col_limit then break end
end
local places = stack(heights, header_bottom, gap)

L.address = { x = left, y = places[1].y, w = colw, h = places[1].h }
L.test = { x = left, y = places[3].y, w = colw, h = places[3].h }
-- 同一 WiFi 提示放在地址卡片下方
L.wifi = { x = left, y = places[2].y, w = colw, h = places[2].h }

local sy = places[4].y
L.ori_label = { x = left, y = sy, w = chalf, h = f18.line_height }
L.ori = { x = left, y = sy + f18.line_height + label_gap, w = chalf, h = row_h }
L.style_label = { x = left + chalf + pair_gap, y = sy, w = chalf,
  h = f18.line_height }
L.style = { x = left + chalf + pair_gap, y = sy + f18.line_height + label_gap,
  w = colw - chalf - pair_gap, h = row_h }

-- 深夜模式在左栏最下面一行
if places[5] then
  local ny = places[5].y
  L.night_label = { x = left, y = ny, w = colw, h = f18.line_height }
  L.night = { x = left, y = ny + f18.line_height + label_gap, w = colw, h = row_h }
end

 -- 右栏从上到下：快捷端口（电脑 / 手机）→ 获取应用 → 应用反馈
 -- 两个快捷端口不再挤在地址卡片旁边
 L.slot = { x = rx, y = header_bottom, w = colw, h = row_h }
 local qr_y = header_bottom + row_h + S.lg
 L.qr_get = { x = rx, y = qr_y, w = colw, h = row_h }
 L.qr_fb = { x = rx, y = qr_y + row_h + S.xs, w = colw, h = row_h }

L.about = { x = rx, y = L.back.y - S.md - about_h, w = colw, h = about_h }
L.diag = { x = rx, y = L.about.y - diag_h - S.xs, w = colw, h = diag_h }
L.back.x = rx
L.back.w = colw
end

-- 地址卡片内两行
L.address_label = { x = L.address.x + S.sm, y = L.address.y + S.sm, h = f18.line_height }
L.address_value = { x = L.address.x + S.sm,
y = L.address.y + S.sm + f18.line_height + S.xs, h = f24.line_height }
return L
end

local function ring_on(ctx, key)
return ctx.input.keys.ok and focus == key
end

local function ring(g, r)
g:rect(r.x - 4, r.y - 4, r.w + 8, r.h + 8,
{ radius = S.radius_lg + 3, line_width = S.line_bold })
end

-- 分段控件的每一格
local function seg_rects(box, n)
local out = {}
local cw = box.w // n
for i = 1, n do
out[i] = { x = box.x + (i - 1) * cw, y = box.y, w = cw, h = box.h }
end
out[n].w = box.x + box.w - out[n].x
return out
end

local function draw_seg(ctx, g, box, items, cur)
local rects = seg_rects(box, #items)
g:rect(box.x, box.y, box.w, box.h, { radius = S.radius_lg, line_width = S.line })
for i, item in ipairs(items) do
local cell = rects[i]
local on = (cur == item.id)
if on then
g:rect(cell.x + S.xs // 2, cell.y + S.xs // 2, cell.w - S.xs, cell.h - S.xs,
{ fill = true, radius = S.radius })
end
local label = ctx.i18n:t(item.key)
g:text(cell.x + cell.w // 2, cell.y + cell.h // 2, label, {
font = T.fit(ctx, label, 18, cell.w - S.sm),
align = "center", valign = "middle", color = on and 0 or 15,
})
end
return rects
end

function M.draw(ctx, g)
-- 深夜模式：整页反色（二维码页的码、播放页的封面另行保持原样）
T.night_frame(ctx, g, function(cg)
M.paint(ctx, cg)
end)
end

function M.paint(ctx, g)
g:clear(0)
local L = layout(ctx)
local f14, f18, f20, f24 = T.f(ctx, 14), T.f(ctx, 18), T.f(ctx, 20), T.f(ctx, 24)

local header_text = ctx.i18n:t("settings.title")
g:text(L.header.x, L.header.y + L.header.h // 2, header_text,
{ font = T.fit(ctx, header_text, 20, L.header.w), valign = "middle" })
g:rect(L.left, L.header.y + L.header.h + S.xs, L.header.w, S.line_thin,
{ fill = true, color = T.LIGHT })

-- 地址与端口
local r = L.address
g:rect(r.x, r.y, r.w, r.h, { radius = S.radius, line_width = S.line })
if ring_on(ctx, "host") then ring(g, r) end
g:text(L.address_label.x, L.address_label.y + L.address_label.h // 2,
ctx.i18n:t("settings.host"), { font = f18, valign = "middle", color = T.LIGHT })
local shown = Api.host or ctx.i18n:t("settings.empty")
g:text(L.address_value.x, L.address_value.y + L.address_value.h // 2, shown,
{ font = T.fit(ctx, shown, 24, r.w - S.sm * 2), valign = "middle" })

-- 右侧两个快捷端口：点一下切过去，长按改它自己的地址
local srs = slot_rects(L)
for i, item in ipairs(SLOTS) do
local cell = srs[i]
if cell then
g:rect(cell.x, cell.y, cell.w, cell.h, { radius = S.radius, line_width = S.line })
if ring_on(ctx, "slot_" .. item.id) then ring(g, cell) end
local name = ctx.i18n:t(item.key)
local unset = slot_unset(ctx, item.id)
-- 当前生效的就是它时，整个按钮反白，一眼能看出现在连的是哪个
local active = (not unset) and (Api.host or "") == slot_host(ctx, item.id)
if active then
g:rect(cell.x + S.xs // 2, cell.y + S.xs // 2,
cell.w - S.xs, cell.h - S.xs, { fill = true, radius = S.radius })
end
g:text(cell.x + cell.w // 2, cell.y + cell.h // 2, name, {
font = T.fit(ctx, name, 20, cell.w - S.sm),
align = "center", valign = "middle", color = active and 0 or 15,
})
-- 还没设过地址的快键，在名字下面用很小的字提示一下
if unset then
g:text(cell.x + cell.w // 2, cell.y + cell.h - S.xs - f14.line_height // 2,
ctx.i18n:t("settings.slot.set"),
{ font = f14, align = "center", valign = "middle", color = T.LIGHT })
end
end
end

-- 同一 WiFi 提示：两行小字，浅墨，紧跟在地址卡片下面
if L.wifi and L.wifi.h > 0 then
local t1 = ctx.i18n:t("settings.wifiHint1")
local t2 = ctx.i18n:t("settings.wifiHint2")
local top = L.wifi.y
g:text(L.wifi.x, top + f14.line_height // 2, t1,
{ font = T.fit(ctx, t1, 14, L.wifi.w), valign = "middle", color = T.LIGHT })
g:text(L.wifi.x, top + f14.line_height + f14.line_height // 2, t2,
{ font = T.fit(ctx, t2, 14, L.wifi.w), valign = "middle", color = T.LIGHT })
end

-- 测试连接
local label = test_result and test_result.text or ctx.i18n:t("settings.test")
T.button(ctx, g, L.test, label, {
font = T.fit(ctx, label, 20, L.test.w - S.lg), focused = ring_on(ctx, "test"),
})

-- 屏幕方向
g:text(L.ori_label.x, L.ori_label.y + L.ori_label.h // 2,
ctx.i18n:t("settings.orientation"), { font = f18, valign = "middle", color = T.LIGHT })
local cur = ctx.state.orientation or "portrait"
draw_seg(ctx, g, L.ori, ORI, cur)
if ring_on(ctx, "ori") then ring(g, L.ori) end
-- 方向切换失败时就在下面说一句，而不是默默没反应
if ori_error then
g:text(L.ori.x, L.ori.y + L.ori.h + S.xs,
T.fit(ctx, ctx.i18n:t("settings.oriFailed"), 14, L.ori.w),
{ font = f14, color = T.LIGHT })
end

-- 封面样式
g:text(L.style_label.x, L.style_label.y + L.style_label.h // 2,
ctx.i18n:t("settings.coverStyle"), { font = f18, valign = "middle", color = T.LIGHT })
local cur_style = ctx.state.cover_style or "album"
draw_seg(ctx, g, L.style, STYLE, cur_style)
if ring_on(ctx, "style") then ring(g, L.style) end

-- 深夜模式
if L.night then
g:text(L.night_label.x, L.night_label.y + L.night_label.h // 2,
ctx.i18n:t("settings.night"), { font = f18, valign = "middle", color = T.LIGHT })
local cur_night = ctx.state.night_mode or "off"
draw_seg(ctx, g, L.night, NIGHT, cur_night)
if ring_on(ctx, "night") then ring(g, L.night) end
end

-- 两个二维码入口
T.button(ctx, g, L.qr_get, ctx.i18n:t("settings.qrGet"),
{ font = T.fit(ctx, ctx.i18n:t("settings.qrGet"), 20, L.qr_get.w - S.lg),
focused = ring_on(ctx, "qrGet") })
T.button(ctx, g, L.qr_fb, ctx.i18n:t("settings.qrFeedback"),
{ font = T.fit(ctx, ctx.i18n:t("settings.qrFeedback"), 20, L.qr_fb.w - S.lg),
focused = ring_on(ctx, "qrFb") })

-- 自检结果和封面诊断共用这一行：点过「测试连接」就显示自检结论，
-- 平时常驻显示封面现在走到哪一步，用户自己就能看出卡在哪。
local dg = L.diag
if dg then
local line = (test_result and test_result.detail) or diag_line(ctx)
if line and line ~= "" then
g:text(dg.x, dg.y + dg.h // 2, line,
{ font = T.fit(ctx, line, 14, dg.w), valign = "middle", color = T.LIGHT })
end
end

-- 关于
local ab = L.about
g:text(ab.x, ab.y + f18.line_height // 2,
ctx.i18n:t("settings.about", { v = APP_VERSION }),
{ font = f18, valign = "middle" })

T.button(ctx, g, L.back, ctx.i18n:t("settings.back"),
{ font = f24, focused = ring_on(ctx, "back") })

T.watermark(ctx, g, L.limit)
end

-- 行为 --------------------------------------------------------------------

local function edit_host(ctx)
ctx.input:text({
title = ctx.i18n:t("settings.hostTitle"),
text = Api.host or "",
max_bytes = 64,
}, function(c, text)
if text == nil then
c:invalidate()
return
end
text = text:gsub("^%s+", ""):gsub("%s+$", "")
text = text:gsub("^https?://", ""):gsub("/+$", "")
if text == "" then text = nil end
c.state.host = text
Api.set_host(text)
test_result = nil
c:invalidate()
Api.poll(c)
end)
end

local function edit_slot(ctx, id)
-- 改的是这个快键自己的地址，不改当前生效的那个。
-- 还没设过时，初值用当前手上这个真实地址，而不是一个凭空造的默认值，
-- 否则你直接点确认就会把一个不存在的地址存进去。
local init = slot_host(ctx, id)
if slot_unset(ctx, id) then init = Api.host or "" end
ctx.input:text({
title = ctx.i18n:t(SLOT_TITLE[id]),
text = init,
max_bytes = 64,
}, function(c, text)
if text == nil then
c:invalidate()
return
end
text = text:gsub("^%s+", ""):gsub("%s+$", "")
text = text:gsub("^https?://", ""):gsub("/+$", "")
c.state.slot_host = c.state.slot_host or {}
-- 清空就表示这个快键不要了，不去填默认地址
if text == "" then c.state.slot_host[id] = nil else c.state.slot_host[id] = text end
test_result = nil
c:invalidate()
end)
end

-- 点一下快键：已经存过地址就直接切过去；从没设过的先让你填，
-- 不拿占位地址去连（以前会自动跳到 192.168.1.100，必然 io_error）
local function use_slot(ctx, id)
if slot_unset(ctx, id) then
edit_slot(ctx, id)
return
end
local target = slot_host(ctx, id)
if target == "" then return end
ctx.state.host = target
Api.set_host(target)
test_result = nil
ctx:invalidate()
Api.poll(ctx)
end

-- 把底层错误码翻成人能看懂的一句话（io_error 这种词本身不提示任何行动）
local function friendly(ctx, code)
local c = tostring(code or "")
if c == "io_error" then return ctx.i18n:t("err.io") end
if c == "timeout" then return ctx.i18n:t("err.timeout") end
if c == "busy" then return ctx.i18n:t("err.busy") end
if c == "bad_json" then return ctx.i18n:t("err.badJson") end
if c == "helper_error" then return ctx.i18n:t("err.helper") end
if c:sub(1, 5) == "http_" then
return ctx.i18n:t("err.http") .. " " .. c:sub(6)
end
return ctx.i18n:t("err.http")
end

local function run_test(ctx)
if not Api.host then
test_result = { ok = false, text = ctx.i18n:t("settings.testNoHost") }
ctx:invalidate()
return
end
test_result = { ok = false, text = ctx.i18n:t("settings.testing") }
ctx:invalidate()
Api.test(ctx, function(ok, info)
if ok then
test_result = { ok = true, text = ctx.i18n:t("settings.testOk", { ms = info }) }
-- 连上后紧接着把当前这首的封面拉一次（绕开退避与缓存），再报结果
Api.force_cover(ctx)
else
local why
if info == "no_address" then why = ctx.i18n:t("settings.testNoHost")
else why = friendly(ctx, info) end
test_result = { ok = false, text = why }
end
ctx:invalidate()
end)
end

local function set_orientation(ctx, id)
-- set_orientation 当前回调返回后才生效，目标与当前相同时返回 true 不重绘；
-- 设备不支持或宿主拒绝时返回 nil, 错误串。以前直接丢弃返回值，
-- 真机上点「横屏」没反应且不给任何提示，看起来就像按钮坏了。
local ok, err = ctx.screen:set_orientation(id)
if ok == nil or ok == false then
-- 切不过去：不动存档，保持原方向，并把原因告诉用户
ori_error = tostring(err or "unsupported")
ctx:invalidate()
return
end
ori_error = nil
ctx.state.orientation = id
ctx:invalidate()
end

-- 封面样式：只改存档，播放页下一帧就按新样式画
local function set_style(ctx, id)
ctx.state.cover_style = id
ctx:invalidate()
end

-- 深夜模式：整页黑白翻转，差异大，这里主动全刷一次清掉旧残影
local function set_night(ctx, id)
ctx.state.night_mode = id
ctx:invalidate("full")
end

local function cur_index(items, cur)
for i, item in ipairs(items) do if item.id == cur then return i end end
return 1
end

local function activate(ctx, id, L)
if id == "host" then edit_host(ctx)
elseif id == "slot_host" then use_slot(ctx, "host")
elseif id == "slot_phone" then use_slot(ctx, "phone")
elseif id == "test" then run_test(ctx)
elseif id == "ori" then
-- 方向项：确认时切到下一个
local cur = ctx.state.orientation or "portrait"
set_orientation(ctx, ORI[(cur_index(ORI, cur) % #ORI) + 1].id)
elseif id == "style" then
-- 封面样式项：确认时在图片 / 黑胶之间切
local cur = ctx.state.cover_style or "album"
set_style(ctx, STYLE[(cur_index(STYLE, cur) % #STYLE) + 1].id)
elseif id == "night" then
-- 深夜模式项：确认时在 关 / 开 / 定时 之间循环
local cur = ctx.state.night_mode or "off"
set_night(ctx, NIGHT[(cur_index(NIGHT, cur) % #NIGHT) + 1].id)
elseif id == "qrGet" then go_next(ctx, "qr", { kind = "getApp" })
elseif id == "qrFb" then go_next(ctx, "qr", { kind = "feedback" })
elseif id == "back" then go_next(ctx, "main") end
end

local function on_pointer(ctx, ev, L)
local srs = slot_rects(L)
-- 长按快捷端口：改它自己存的地址与端口。
-- 按契约只在抬起时看 gesture == "long"：这是宿住判定好的结果，
-- 在 hold 里提前开对话框反而会被后续 long 手势盖过。
if ev.phase ~= "up" then return true end
if ev.gesture == "long" then
for i, item in ipairs(SLOTS) do
local cell = srs[i]
if cell and T.hit(cell, ev.x, ev.y) then
edit_slot(ctx, item.id)
return true
end
end
return true
end
if ev.gesture ~= "tap" then return true end
local x, y = ev.x, ev.y
-- 快键优先：点在按钮上就切过去，不再落到下面的地址输入框
for i, item in ipairs(SLOTS) do
local cell = srs[i]
if cell and T.hit(cell, x, y) then
use_slot(ctx, item.id)
ctx:invalidate()
return true
end
end
if T.hit(L.address, x, y) then
activate(ctx, "host", L)
elseif T.hit(L.test, x, y) then
activate(ctx, "test", L)
elseif T.hit(L.ori, x, y) then
-- 方向段：点哪格切哪格
for i, cell in ipairs(seg_rects(L.ori, #ORI)) do
if T.hit(cell, x, y) then set_orientation(ctx, ORI[i].id) break end
end
elseif T.hit(L.style, x, y) then
for i, cell in ipairs(seg_rects(L.style, #STYLE)) do
if T.hit(cell, x, y) then set_style(ctx, STYLE[i].id) break end
end
elseif T.hit(L.night, x, y) then
-- 深夜模式段：点哪格选哪格
for i, cell in ipairs(seg_rects(L.night, #NIGHT)) do
if T.hit(cell, x, y) then set_night(ctx, NIGHT[i].id) break end
end
elseif T.hit(L.qr_get, x, y) then
activate(ctx, "qrGet", L)
elseif T.hit(L.qr_fb, x, y) then
activate(ctx, "qrFb", L)
elseif T.hit(L.back, x, y) then
activate(ctx, "back", L)
end
ctx:invalidate()
return true
end

function M.input(ctx, ev)
local L = layout(ctx)
if ev.type == "pointer" then return on_pointer(ctx, ev, L) end
if ev.type ~= "key" then return false end
if ev.key == "back" then
if ev.phase == "up" then go_next(ctx, "main") end
return true
end
if ev.phase ~= "up" then return true end
local ids = row_ids(L)
if ev.key == "up" then
local i = index_of(ids, focus) or 1
focus = ids[(i - 2) % #ids + 1]
elseif ev.key == "down" then
local i = index_of(ids, focus) or 1
focus = ids[i % #ids + 1]
elseif ev.key == "left" or ev.key == "right" then
local d = (ev.key == "right") and 1 or -1
if focus == "ori" then
local cur = ctx.state.orientation or "portrait"
set_orientation(ctx, ORI[((cur_index(ORI, cur) - 1 + d) % #ORI) + 1].id)
elseif focus == "style" then
local cur = ctx.state.cover_style or "album"
set_style(ctx, STYLE[((cur_index(STYLE, cur) - 1 + d) % #STYLE) + 1].id)
elseif focus == "night" then
local cur = ctx.state.night_mode or "off"
set_night(ctx, NIGHT[((cur_index(NIGHT, cur) - 1 + d) % #NIGHT) + 1].id)
end
elseif ev.key == "ok" then
activate(ctx, focus, L)
end
ctx:invalidate()
return true
end

function M.enter(ctx, go)
go_next = go
focus = "host"
test_result = nil
-- 启动时若没切到存档里的方向，进设置页就能看到原因
ori_error = T.ori_failed
end

function M.leave(ctx) end

return M
