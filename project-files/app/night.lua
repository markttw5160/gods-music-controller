-- 深夜模式（应用自己的，不依赖系统反色）。
--
-- 做法：M.frame(g, fn) 把画布换成这层「反色画布」，页面里的绘制代码一行都不用改，
-- 颜色在这里被取反：纸色 0 ↔ 墨色 15；淡墨 8（可见的最浅一级）↔ 7。
-- 连没写 color 的调用（默认墨色）也会被正确处理。
--
-- 例外：封面、二维码要「保持原样」，用 M.keep(g, fn) 包一下：
-- 这段内容按原色画，图像垫一层纸色底，透明处不会变成深夜模式的深色底。
--
-- 注意：画布是 userdata，只能通过方法调用；这里造一个普通表做代理，
-- 因为页面里都是 g:rect(...) 这种冒号调用，所以每个方法第一个参数是 self。
local M = {}

local active = false      -- 是否在反色帧里
local keep_depth = 0      -- keep 嵌套层数：> 0 时这段不反色

local function inv(c)
  if c == nil then return nil end
  if c < 0 or c > 15 then return c end
  return 15 - c
end

-- 当前是否需要反色（只在绘制期间有意义）
function M.on()
  return active
end

-- 宿主能否这么做：画布必须有 clear 方法
function M.supported(g)
  if g == nil then return false end
  local ok = pcall(function() return g.clear ~= nil end)
  return ok
end

-- 用反色画布画一帧：fn 收到的画布会把颜色取反
function M.frame(g, fn)
  if not M.supported(g) then return fn(g) end
  local prev_active, prev_keep = active, keep_depth
  active, keep_depth = true, 0
  local ok, err = pcall(function() fn(M.wrap(g)) end)
  active, keep_depth = prev_active, prev_keep
  if not ok then error(err, 0) end
end

-- 原样绘制一段内容（不参与反色）。fn 收到的是 frame 里的代理画布。
function M.keep(g, fn)
  if not active then return fn(g) end
  keep_depth = keep_depth + 1
  local ok, err = pcall(fn, g)
  keep_depth = keep_depth - 1
  if not ok then error(err, 0) end
end

-- 包装后的画布：代理绘制方法，把颜色取反
function M.wrap(g)
  local w = {}

  local function on()
    return active and keep_depth == 0
  end

  -- 颜色选项：取反 color 与 background；没写 color 的按默认墨色算
  local function opts(o, default_color)
    if not on() then return o end
    local n = {}
    if type(o) == "table" then
      for k, v in pairs(o) do n[k] = v end
    end
    if n.color == nil then
      -- 没写颜色 = 默认墨色 15，反色后必须是 0（纸色）
      n.color = inv(default_color)
    else
      n.color = inv(n.color)
    end
    if n.background ~= nil then n.background = inv(n.background) end
    return n
  end

  w.clear = function(_, c)
    if not on() then return g:clear(c) end
    if c == nil then return g:clear(15) end
    return g:clear(inv(c))
  end

  -- 图形与文字：默认墨色，反色后是纸色
  w.rect = function(_, x, y, ww, hh, o) return g:rect(x, y, ww, hh, opts(o, 15)) end
  w.circle = function(_, x, y, r, o) return g:circle(x, y, r, opts(o, 15)) end
  w.line = function(_, x1, y1, x2, y2, o)
    return g:line(x1, y1, x2, y2, opts(o, 15))
  end
  w.text = function(_, x, y, s, o) return g:text(x, y, s, opts(o, 15)) end
  w.text_box = function(_, x, y, ww, hh, s, o)
    return g:text_box(x, y, ww, hh, s, opts(o, 15))
  end
  w.arc = function(_, cx, cy, r, a1, a2, o)
    return g:arc(cx, cy, r, a1, a2, opts(o, 15))
  end
  w.polyline = function(_, pts, o) return g:polyline(pts, opts(o, 15)) end
  w.polygon = function(_, pts, o) return g:polygon(pts, opts(o, 15)) end
  w.pattern = function(_, x, y, ww, hh, o)
    if not g.pattern then return nil end
    return g:pattern(x, y, ww, hh, opts(o, 15))
  end

  -- 图像
  w.image = function(_, img, x, y, o)
    local n = {}
    if type(o) == "table" then
      for k, v in pairs(o) do n[k] = v end
    end
    if on() then
      -- 普通图标：跟着整帧反色
      n.invert = not n.invert
    else
      -- 封面 / 二维码：保持原样，并垫纸色底（透明处不露深色底）
      if n.background == nil then n.background = 0 end
      n.invert = nil
    end
    return g:image(img, x, y, n)
  end

  w.size = function() return g:size() end

  return w
end

return M
