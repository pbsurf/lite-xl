-- The UI scale (SCALE) and the editor font zoom: changing them, and what follows.
--
-- SCALE comes first from start.lua (LITE_SCALE and the like, else the desktop's scale
-- setting, else 1), before any font is loaded; config.scale, from the user or project
-- module, replaces it before the plugins load, so that they see the final scale.
-- Font sizes are unscaled: the renderer draws every font at its size times SCALE
-- (renderer.set_font_scale), and the zoomable ones, the editor fonts (style.code_font,
-- style.syntax_fonts and copies of them), also times the font zoom.
-- Every number in style, and style.padding's x and y, is a size in pixels: they're
-- rescaled with SCALE, from their unscaled values, so that sizes the user module or a
-- plugin adds follow it too.
--
-- The commands, keys and status bar items are the scale plugin's.
local common = require "core.common"
local style = require "core.style"

local scale = {}

-- SCALE before the user module: what "no config.scale" means
local startup_scale = SCALE
-- the config.scale last applied (so that a reload applies only a change)
local applied_config_scale

-- functions called after a change of SCALE, with the new and the old one
local callbacks = {}

---Calls fn(new_scale, old_scale) after each change of SCALE. (A View gets its
---on_scale_change in its next update.)
---@param fn fun(new_scale: number, old_scale: number)
function scale.on_scale_change(fn)
  table.insert(callbacks, fn)
end

-- The sizes in style: the tables holding them and their keys
local function each_style_size(fn)
  for key, value in pairs(style) do
    if type(value) == "number" then fn(style, key) end
  end
  if type(style.padding) == "table" then
    for _, key in ipairs { "x", "y" } do
      if type(style.padding[key]) == "number" then fn(style.padding, key) end
    end
  end
end

-- per table of sizes, per key: { unscaled size, the pixel size last set }
local unscaled = setmetatable({}, { __mode = "k" })

local function rescale_style(new_scale, old_scale)
  each_style_size(function(t, key)
    unscaled[t] = unscaled[t] or {}
    local u = unscaled[t][key]
    -- new, or changed since (a reload of the user module): its unscaled size anew
    if not u or u[2] ~= t[key] then
      u = { t[key] / old_scale }
      unscaled[t][key] = u
    end
    t[key] = common.round(u[1] * new_scale)
    u[2] = t[key]
  end)
end

-- Keeps the views' scroll positions, as fractions, across fn() (which resizes text)
local function keeping_scroll(fn)
  local core = require "core"
  local views = core.root_view and core.root_view.root_node:get_children() or {}
  local v_scrolls, h_scrolls = {}, {}
  for _, view in ipairs(views) do
    local n = view:get_scrollable_size()
    if n ~= math.huge and n > view.size.y then
      v_scrolls[view] = view.scroll.y / (n - view.size.y)
    end
    local hn = view:get_h_scrollable_size()
    if hn ~= math.huge and hn > view.size.x then
      h_scrolls[view] = view.scroll.x / (hn - view.size.x)
    end
  end

  fn()

  for view, n in pairs(v_scrolls) do
    view.scroll.y = n * (view:get_scrollable_size() - view.size.y)
    view.scroll.to.y = view.scroll.y
  end
  for view, hn in pairs(h_scrolls) do
    view.scroll.x = hn * (view:get_h_scrollable_size() - view.size.x)
    view.scroll.to.x = view.scroll.x
  end
  core.redraw = true
end

---Sets SCALE: every font (the renderer's font scale) and size in style follow.
---@param new_scale number
function scale.set(new_scale)
  new_scale = common.clamp(new_scale, 0.2, 6)
  local old_scale = SCALE
  if new_scale == old_scale then return end
  keeping_scroll(function()
    SCALE = new_scale
    renderer.set_font_scale(new_scale)
    rescale_style(new_scale, old_scale)
  end)
  for _, fn in ipairs(callbacks) do fn(new_scale, old_scale) end
end

---@return number
function scale.get()
  return SCALE
end

---The scale a reset returns to: config.scale, else the one from the environment or
---the desktop.
---@return number
function scale.get_default()
  local config = require "core.config"
  return type(config.scale) == "number" and config.scale or startup_scale
end

---Makes the editor fonts zoomable: style.code_font and style.syntax_fonts (copies made
---of them afterwards are too). Fonts assigned to style.syntax_fonts later are made
---zoomable when assigned.
function scale.mark_editor_fonts()
  style.code_font:set_zoomable(true)
  for _, font in pairs(style.syntax_fonts) do font:set_zoomable(true) end
  local mt = getmetatable(style.syntax_fonts)
  if mt and not mt.__newindex then
    mt.__newindex = function(t, k, font)
      if font then font:set_zoomable(true) end
      rawset(t, k, font)
    end
  end
end

---Sets the editor font zoom: the zoomable fonts are drawn at their size times SCALE
---times it.
---@param zoom number
function scale.set_font_zoom(zoom)
  zoom = common.clamp(zoom, 0.2, 6)
  if zoom == renderer.get_font_zoom() then return end
  -- fonts that replaced the editor fonts since (a reload of the user module)
  scale.mark_editor_fonts()
  keeping_scroll(function() renderer.set_font_zoom(zoom) end)
end

---@return number
function scale.get_font_zoom()
  return renderer.get_font_zoom()
end

---After the user and project modules are loaded (at startup, before the plugins; and
---on a reload): applies config.scale if it's new, and marks the editor fonts.
function scale.apply_config()
  local config = require "core.config"
  if config.scale ~= applied_config_scale then
    applied_config_scale = config.scale
    scale.set(scale.get_default())
  end
  scale.mark_editor_fonts()
end

return scale
