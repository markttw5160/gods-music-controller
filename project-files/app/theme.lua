-- 尺寸、字号、按钮与进度条的画法。所有长度只来自 S 和字体行高，按 8px 栅格。
local Night = require("app.night")

local M = {}

local S = {
xs = 8, sm = 16, md = 24, lg = 32, xl = 48,
margin = 24,
radius = 8, radius_lg = 12,
line = 2, line_thin = 1, line_bold = 3,
btn_h = 64,
bar_h = 34, -- 滑条可点高度：细轨居中，热区放大
gear = 28, -- 设置图标的视觉大小
gear_hit = 48, -- 热区，视觉小、手好点
battery = 30, -- 电量圆环外径（只画弧、无底轨，略大于齿轮才看得清比例）
hint_bar = 60, -- 无触摸机型底部按键提示栏高度
footer = 30, -- 设置页给水印留的一条
}
M.S = S

-- 深夜模式：off / on / auto（auto = 20:00–06:00）
local NIGHT_MODE = { off = true, on = true, auto = true }

-- 现在是否应该显示为深夜模式：只看存档 + 当前小时，不缓存结果
function M.night_now(ctx)
local mode = ctx.state and ctx.state.night_mode or "off"
if not NIGHT_MODE[mode] then mode = "off" end
if mode == "off" then return false end
if mode == "on" then return true end
-- auto：晚上 8 点到早上 6 点
local t = ctx.clock:now()
if not t or not t.valid then return false end
local hour = t.hour or 0
return hour >= 20 or hour < 6
end

-- 深色画布：开启时用反色画布画一帧
function M.night_frame(ctx, g, fn)
if M.night_now(ctx) then return Night.frame(g, fn) end
return fn(g)
end

-- 封面 / 二维码这类内容：深夜模式下保持原样
function M.keep(g, fn)
return Night.keep(g, fn)
end

-- 当前这一帧是不是反色帧（供 keep 里的底色判断用）
function M.night_on(g)
return Night.on()
end

-- 启动时切方向失败的原因（index.lua 写入，设置页读取后提示）
M.ori_failed = nil

-- 任意字号（8–96）：字体由设备用户在系统里选，应用只报字号。
local function font_px(ctx, px)
local ok, font = pcall(function() return ctx.fonts:size(px) end)
if ok and font then return font end
return ctx.fonts.medium
end
M.f = font_px

local PRELOAD = { 14, 16, 18, 20, 22, 24, 26, 30, 34, 38, 80, 88, 96 }

function M.preload(ctx)
for _, px in ipairs(PRELOAD) do font_px(ctx, px) end
end

-- 一行放不下就沿阶梯降字号（含 38/34：歌名调大后不会一下子跳到 30）
local STEPS = { 38, 34, 30, 26, 24, 22, 20, 18, 16, 14 }

function M.fit(ctx, text, px, max_w)
local font = font_px(ctx, px)
if not font.px or not text or text == "" then return font end
if font:measure(text) <= max_w then return font end
for _, size in ipairs(STEPS) do
if size < px then
font = font_px(ctx, size)
if font:measure(text) <= max_w then return font end
end
end
return font
end

function M.hit(r, x, y)
return r and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

function M.fraction(r, x)
if not r or r.w <= 0 then return 0 end
local f = (x - r.x) / r.w
if f < 0 then return 0 end
if f > 1 then return 1 end
return f
end

function M.clamp(v, lo, hi)
if v < lo then return lo end
if v > hi then return hi end
return v
end

-- 按钮：filled 黑底白字；focused 是按键焦点，外面再套一圈。
function M.button(ctx, g, r, label, opts)
opts = opts or {}
local font = opts.font or font_px(ctx, 24)
if opts.filled then
g:rect(r.x, r.y, r.w, r.h, { fill = true, radius = S.radius_lg })
else
g:rect(r.x, r.y, r.w, r.h, { radius = S.radius_lg, line_width = S.line })
end
if opts.focused then
g:rect(r.x - 5, r.y - 5, r.w + 10, r.h + 10,
{ radius = S.radius_lg + 4, line_width = S.line_bold })
end
if label and label ~= "" then
g:text(r.x + r.w // 2, r.y + r.h // 2, label, {
font = font, color = opts.filled and 0 or 15,
align = "center", valign = "middle",
})
end
end

-- 图标按钮：画一张黑白图标素材（播放 / 上一首 / 下一首）
function M.icon(ctx, g, r, key, opts)
opts = opts or {}
if opts.filled then
g:rect(r.x, r.y, r.w, r.h, { fill = true, radius = S.radius_lg })
else
g:rect(r.x, r.y, r.w, r.h, { radius = S.radius_lg, line_width = S.line })
end
if opts.focused then
g:rect(r.x - 5, r.y - 5, r.w + 10, r.h + 10,
{ radius = S.radius_lg + 4, line_width = S.line_bold })
end
local img = ctx.package:image(key)
if not img then return end
local size = opts.icon or 36
g:image(img, r.x + (r.w - size) // 2, r.y + (r.h - size) // 2, {
w = size, h = size, color = opts.filled and 0 or 15,
})
end

-- 进度条：细轨道 + 圆形滑块，和手机播放器的手感一致
function M.track(g, r, frac)
frac = M.clamp(frac or 0, 0, 1)
local cy = r.y + r.h // 2
local track_h = 6
g:rect(r.x, cy - track_h // 2, r.w, track_h, { radius = track_h // 2, line_width = S.line_thin })
local filled = math.floor(r.w * frac)
if filled > 0 then
g:rect(r.x, cy - track_h // 2, filled, track_h, { fill = true, radius = track_h // 2 })
end
-- 滑块：白心黑圈，落在哪都看得见
local knob = 15
local kx = M.clamp(r.x + filled - knob // 2, r.x - knob // 2 + 1, r.x + r.w - knob // 2 - 1)
g:circle(kx + knob // 2, cy, knob // 2, { fill = true, color = 0 })
g:circle(kx + knob // 2, cy, knob // 2, { line_width = S.line })
end

-- 浅灰：开放机型只有黑白两级，墨量 7 会被画成纸色（看不见），
-- 所以「淡」只能用 8（墨量最低的一级）。
local LIGHT = 8
M.LIGHT = LIGHT

-- 没有触摸的机型在底边画按键提示栏，左右边缘画上下侧键。
local function key_tab(g, x, screen_h, font, a, b)
local y, w, h = screen_h - 42, 148, 42
g:rect(x, y, w, h, { radius = 8, line_width = 2 })
g:rect(x, screen_h - 8, w, 8, { fill = true, color = 0 })
g:rect(x, screen_h - 10, 2, 10, { fill = true })
g:rect(x + w - 2, screen_h - 10, 2, 10, { fill = true })
g:rect(x + w // 2, y + 12, 1, 18, { fill = true })
g:text(x + w // 4, y + 21, a, { font = font, align = "center", valign = "middle" })
g:text(x + w * 3 // 4, y + 21, b, { font = font, align = "center", valign = "middle" })
end

local function edge_hint(g, x, text, font)
g:text_box(x, 175, 24, 140, text, {
font = font, align = "center", valign = "middle",
wrap = "char", overflow = "visible",
})
end

function M.key_hints(ctx, g)
if ctx.input.pointer then return end
local k = ctx.input.keys
local NAME = {
back = ctx.i18n:t("keys.back"), ok = ctx.i18n:t("keys.ok"),
left = ctx.i18n:t("keys.left"), right = ctx.i18n:t("keys.right"),
up = ctx.i18n:t("keys.up"), down = ctx.i18n:t("keys.down"),
}
local font = font_px(ctx, 24)
local w, h = ctx.screen.width, ctx.screen.height
-- 只画这台机型真的有的键：先 back，再 OK / 左右，最后上下
local first = k.back and NAME.back or ""
local second = k.ok and NAME.ok or ""
if second == "" then second = k.left and NAME.left or "" end
if first ~= "" or second ~= "" then
if second ~= "" and first ~= "" then
key_tab(g, 40, h, font, first, second)
elseif first ~= "" then
g:rect(40, h - 42, 148, 42, { radius = 8, line_width = 2 })
g:rect(40, h - 8, 148, 8, { fill = true, color = 0 })
g:text(40 + 74, h - 21, first, { font = font, align = "center", valign = "middle" })
end
end
if k.left and k.right and k.ok then
key_tab(g, w - 188, h, font, NAME.left, NAME.right)
end
if k.up then edge_hint(g, 0, NAME.up, font) end
if k.down then edge_hint(g, w - 24, NAME.down, font) end
end

-- 屏幕最底一行小字水印（设置页与播放页都画）
function M.watermark(ctx, g, y_bottom)
local w = ctx.screen.width
local o = ctx.screen.occlusion
local font = font_px(ctx, 14)
local text = ctx.i18n:t("app.watermark")
if text == "" then return end
local y = (y_bottom or (ctx.screen.height - o.bottom)) - S.footer // 2
g:text((o.left + w - o.right) // 2, y, text,
{ font = font, align = "center", valign = "middle" })
end

-- 正文可以排到哪一行：避开底部水印（无触摸机型再避开按键提示栏）
function M.content_bottom(ctx)
local h = ctx.screen.height
local bottom = h - ctx.screen.occlusion.bottom - S.footer
if not ctx.input.pointer then bottom = math.min(bottom, h - S.hint_bar - S.footer) end
return bottom
end

return M
