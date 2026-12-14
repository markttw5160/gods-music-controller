-- 大号时间与日期：以 Mac 端时间为准（设备自身时钟不可靠）。
-- 做法是记一个「本地时刻 → Mac 时刻」的秒差，两次轮询之间由本地时钟自己走。
-- 时间按用户的 12/24 小时制显示，日期按系统的 date_order / date_sep 排列。
local M = {}

local offset = nil -- 秒；显示时间 = 本地时间 + offset
local last_text = nil

-- 星期词条：写成字面量，打包时能直接查到每一份语言文件都有
local WEEKDAY = {
[0] = "weekday.0", "weekday.1", "weekday.2", "weekday.3",
"weekday.4", "weekday.5", "weekday.6",
}

local function local_sec_of_day(t)
return t.hour * 3600 + t.minute * 60 + t.second
end

-- 把秒差折到 ±12 小时，跨午夜时不会算成差一天
local function wrap(d)
while d > 43200 do d = d - 86400 end
while d < -43200 do d = d + 86400 end
return d
end

-- "HH:MM" 或 "HH:MM:SS" → 当天秒数；解析不了返回 nil
local function parse_hhmm(text)
if type(text) ~= "string" then return nil end
local h, mi, s = text:match("^(%d%d?):(%d%d):?(%d?%d?)$")
if not h then return nil end
h, mi = tonumber(h), tonumber(mi)
s = tonumber(s) or 0
if not h or not mi or h > 23 or mi > 59 then return nil end
return h * 3600 + mi * 60 + s
end

-- 收到 /api/state 时调用，用 Mac 的时间校准
function M.sync(ctx, st)
if type(st) ~= "table" then return end
local t = ctx.clock:now()
if not t.valid then return end
local server = parse_hhmm(st.serverTimeText)
if not server then return end
local diff = wrap(server - local_sec_of_day(t))
if offset == nil then
offset = diff
elseif math.abs(diff - offset) > 60 then
offset = diff -- 差超过 60 秒才直接跳
end
-- 差在 60 秒以内就不动，继续按本地走时，避免时间被来回拧
end

-- 当前时间文本 "HH:MM"。小时也补两位，配合等宽数字，分钟的个位跳动时整行不左右晃。
-- 时间不可读时沿用上一次的文本，不清零、不停摆。
function M.text(ctx)
local t = ctx.clock:now()
if not t.valid then return last_text or "--:--" end
local secs = local_sec_of_day(t) + (offset or 0)
secs = secs % 86400
if secs < 0 then secs = secs + 86400 end
local h = secs // 3600
local mi = (secs % 3600) // 60
if t.hour12 then
h = h % 12
if h == 0 then h = 12 end
end
last_text = string.format("%02d:%02d", h, mi)
return last_text
end

-- 日期 + 星期（"11/18 周三"）。日期顺序与分隔符听系统的，不按语言猜。
function M.date(ctx)
local t = ctx.clock:now()
if not t.valid then return "" end
local parts = {
y = tostring(t.year),
m = string.format("%02d", t.month),
d = string.format("%02d", t.day),
}
local o = t.date_order or "ymd"
local sep = t.date_sep or "/"
local date = parts[o:sub(1, 1)] .. sep .. parts[o:sub(2, 2)] .. sep .. parts[o:sub(3, 3)]
local wd = WEEKDAY[t.weekday or 0] and ctx.i18n:t(WEEKDAY[t.weekday or 0]) or ""
if wd == "" then return date end
return date .. " " .. wd
end

return M
