-- 二维码页：两个入口共用同一张企业微信二维码，只是标题和说明不同。
-- 不联网，二维码来自本地素材；返回键与「返回设置」都回设置页。
local T = require("app.theme")

local M = {}
local S = T.S
local go_next
local kind = "getApp" -- getApp / feedback
local focus = 2 -- 1 = 二维码（不可点，只为按键循环）2 = 返回

local QR_KEY = "feedback_qr"
local QR_NATIVE_W, QR_NATIVE_H = 337, 327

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
L.back = { x = left, y = limit - S.sm - 56, w = inner, h = 56 }
L.back_s = { x = left, y = limit - S.sm - 52, w = inner, h = 52 }

if portrait then
L.title = { x = left, y = top, w = inner, h = f24.line_height }
L.desc = { x = left, y = top + f24.line_height + S.sm, w = inner, h = f18.line_height * 2 }
-- 二维码原尺寸 337 宽，四周留静默区；放得下就用原尺寸
local qy = L.desc.y + L.desc.h + S.md
local room = (limit - S.sm - 56) - f14.line_height - S.md - qy
local side = math.min(QR_NATIVE_W, inner, room)
if side < 120 then side = math.max(120, math.min(QR_NATIVE_W, inner)) end
L.qr = { x = left + (inner - side) // 2, y = qy, w = side, h = math.floor(side * QR_NATIVE_H / QR_NATIVE_W) }
L.tip = { x = left, y = L.qr.y + L.qr.h + S.sm, w = inner, h = f14.line_height }
L.back = L.back_s
else
-- 横屏：左二维码、右标题与说明，不拉伸
local qroom = limit - S.md - top
local side = math.min(QR_NATIVE_W, qroom * QR_NATIVE_W // QR_NATIVE_H)
L.qr = { x = left, y = top, w = side, h = math.floor(side * QR_NATIVE_H / QR_NATIVE_W) }
local tx = left + side + S.lg
local tw = right - tx
L.title = { x = tx, y = top, w = tw, h = f24.line_height }
L.desc = { x = tx, y = top + f24.line_height + S.sm, w = tw, h = f18.line_height * 2 }
L.tip = { x = tx, y = L.desc.y + L.desc.h + S.sm, w = tw, h = f14.line_height }
L.back = { x = tx, y = L.back.y, w = tw, h = 56 }
end
return L
end

local function ring(g, r)
g:rect(r.x - 4, r.y - 4, r.w + 8, r.h + 8,
{ radius = S.radius_lg + 3, line_width = S.line_bold })
end

function M.draw(ctx, g)
-- 深夜模式：整页反色，二维码内部保持原样
T.night_frame(ctx, g, function(cg)
M.paint(ctx, cg)
end)
end

function M.paint(ctx, g)
g:clear(0)
local L = layout(ctx)
local f14, f18, f24 = T.f(ctx, 14), T.f(ctx, 18), T.f(ctx, 24)
local focused = ctx.input.keys.ok and focus == 2

local title = ctx.i18n:t(kind == "getApp" and "qr.get.title" or "qr.fb.title")
local desc = ctx.i18n:t(kind == "getApp" and "qr.get.desc" or "qr.fb.desc")

g:text(L.title.x, L.title.y + L.title.h // 2, title,
{ font = T.fit(ctx, title, 24, L.title.w), valign = "middle" })
g:text_box(L.desc.x, L.desc.y, L.desc.w, L.desc.h, desc, {
font = f18, color = 8, wrap = "char",
})

-- 二维码：纯黑白、不缩放（原尺寸）或整比例缩小，四周留静默区
-- 深夜模式下整页会反色，但二维码必须保持白底黑码才能扫，所以用 keep 原样画。
local img = ctx.package:image(QR_KEY)
if img then
local iw, ih = img.width or QR_NATIVE_W, img.height or QR_NATIVE_H
T.keep(g, function()
if L.qr.w == iw and L.qr.h == ih then
g:image(img, L.qr.x, L.qr.y)
else
g:image(img, L.qr.x, L.qr.y, { w = L.qr.w, h = L.qr.h })
end
end)
else
g:rect(L.qr.x, L.qr.y, L.qr.w, L.qr.h, { line_width = S.line_thin })
g:text(L.qr.x + L.qr.w // 2, L.qr.y + L.qr.h // 2, ctx.i18n:t("qr.missing"),
{ font = f18, align = "center", valign = "middle", color = 8 })
end

if L.tip then
g:text(L.tip.x + L.tip.w // 2, L.tip.y + L.tip.h // 2, ctx.i18n:t("qr.tip"), {
font = T.fit(ctx, ctx.i18n:t("qr.tip"), 14, L.tip.w),
align = "center", valign = "middle", color = 8,
})
end

T.button(ctx, g, L.back, ctx.i18n:t("qr.back"), { font = f24, focused = focused })
if focused then ring(g, L.back) end
end

function M.input(ctx, ev)
local L = layout(ctx)
if ev.type == "pointer" then
if ev.phase == "up" and ev.gesture == "tap" then
if T.hit(L.back, ev.x, ev.y) then go_next(ctx, "settings") end
ctx:invalidate()
end
return true
end
if ev.type ~= "key" then return false end
if ev.key == "back" then
if ev.phase == "up" then go_next(ctx, "settings") end -- 回设置页，不是播放页
return true
end
if ev.phase ~= "up" then return true end
if ev.key == "up" or ev.key == "down" then
focus = 2 -- 这一页只有「返回设置」一个可操作项
elseif ev.key == "ok" then
go_next(ctx, "settings")
end
ctx:invalidate()
return true
end

function M.enter(ctx, go, params)
go_next = go
focus = 2
kind = (params and params.kind) or "getApp"
end

function M.leave(ctx) end

return M
