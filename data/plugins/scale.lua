-- mod-version:3 --priority:0
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local CommandView = require "core.commandview"
local StatusView = require "core.statusview"

-- Two zooms: the UI's (SCALE: every size and font, ctrl+shift+=/-/0) and the
-- editor font's (the code font and the syntax fonts, ctrl+=/-/0). They multiply.
config.plugins.scale = common.merge({
  -- Default scale applied at startup.
  default_scale = "autodetect",
  -- Allow using CTRL + MouseWheel for changing the editor font's size.
  use_mousewheel = true
}, config.plugins.scale)

local scale_steps = 0.05

local current_scale = SCALE
local default_scale = SCALE

-- the editor font's zoom, a factor of the sizes the fonts were given
local font_zoom = 1

-- Keeps the views' scroll positions, as fractions, across fn() (which resizes text)
local function keeping_scroll(fn)
  local v_scrolls = {}
  local h_scrolls = {}
  for _, view in ipairs(core.root_view.root_node:get_children()) do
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

local function apply_scale(scale)
  local s = scale / current_scale

  SCALE = scale
  -- every font, at its unscaled size times this
  renderer.set_font_scale(scale)

  style.padding.x               = style.padding.x               * s
  style.padding.y               = style.padding.y               * s
  if style.gutter_gap then style.gutter_gap = style.gutter_gap * s end
  style.divider_size            = style.divider_size            * s
  style.scrollbar_size          = style.scrollbar_size          * s
  style.expanded_scrollbar_size = style.expanded_scrollbar_size * s
  style.caret_width             = style.caret_width             * s
  style.tab_width               = style.tab_width               * s

  current_scale = scale
end

local function set_scale(scale)
  scale = common.clamp(scale, 0.2, 6)
  keeping_scroll(function() apply_scale(scale) end)
end

-- each editor font's size without zoom (weak keys: fonts may be replaced, and one
-- first seen zoomed is taken to be at the current zoom). Sizes are set from these
-- rather than multiplied by each step's ratio, so rounding errors don't add up.
local base_sizes = setmetatable({}, { __mode = "k" })

local function set_font_zoom(zoom)
  zoom = common.clamp(zoom, 0.2, 6)
  keeping_scroll(function()
    local fonts = { style.code_font }
    for _, font in pairs(style.syntax_fonts) do table.insert(fonts, font) end
    for _, font in ipairs(fonts) do
      local base = base_sizes[font]
      if not base then
        base = font:get_size() / font_zoom
        base_sizes[font] = base
      end
      font:set_size(base * zoom)
    end
    font_zoom = zoom
  end)
end

local function get_scale()
  return current_scale
end

-- the configured default, as applied at startup; else the autodetected one
local function get_reset_scale()
  local scale = config.plugins.scale.default_scale
  return type(scale) == "number" and scale or default_scale
end

local function res_scale()
  set_scale(get_reset_scale())
end

local function inc_scale()
  set_scale(current_scale + scale_steps)
end

local function dec_scale()
  set_scale(current_scale - scale_steps)
end

local function get_font_zoom()
  return font_zoom
end

if default_scale ~= config.plugins.scale.default_scale then
  if type(config.plugins.scale.default_scale) == "number" then
    set_scale(config.plugins.scale.default_scale)
  end
end

-- The config specification used by gui generators
config.plugins.scale.config_spec = {
  name = "Scale",
  {
    label = "Default Scale",
    description = "The scaling factor applied to lite-xl.",
    path = "default_scale",
    type = "selection",
    default = "autodetect",
    values = {
      {"Autodetect", "autodetect"},
      {"80%", 0.80},
      {"90%", 0.90},
      {"100%", 1.00},
      {"110%", 1.10},
      {"120%", 1.20},
      {"125%", 1.25},
      {"130%", 1.30},
      {"140%", 1.40},
      {"150%", 1.50},
      {"175%", 1.75},
      {"200%", 2.00},
      {"250%", 2.50},
      {"300%", 3.00}
    },
    on_apply = function(value)
      if type(value) == "string" then value = default_scale end
      if value ~= current_scale then
        set_scale(value)
      end
    end
  },
  {
    label = "Use MouseWheel",
    description = "Allow using CTRL + MouseWheel for changing the editor font's size.",
    path = "use_mousewheel",
    type = "toggle",
    default = true,
    on_apply = function(enabled)
      if enabled then
        keymap.add {
          ["ctrl+wheelup"] = "scale:increase-font",
          ["ctrl+wheeldown"] = "scale:decrease-font"
        }
      else
        keymap.unbind("ctrl+wheelup", "scale:increase-font")
        keymap.unbind("ctrl+wheeldown", "scale:decrease-font")
      end
    end
  }
}


command.add(nil, {
  ["scale:reset"   ] = function() res_scale() end,
  ["scale:decrease"] = function() dec_scale() end,
  ["scale:increase"] = function() inc_scale() end,
  ["scale:reset-font"   ] = function() set_font_zoom(1) end,
  ["scale:decrease-font"] = function() set_font_zoom(font_zoom - scale_steps) end,
  ["scale:increase-font"] = function() set_font_zoom(font_zoom + scale_steps) end,
})

command.keywords["scale:reset"] = "ui interface zoom default"
command.keywords["scale:decrease"] = "ui interface zoom out smaller"
command.keywords["scale:increase"] = "ui interface zoom in bigger larger"
command.keywords["scale:reset-font"] = "editor code font size zoom default"
command.keywords["scale:decrease-font"] = "editor code font size zoom out smaller"
command.keywords["scale:increase-font"] = "editor code font size zoom in bigger larger"

keymap.add {
  ["ctrl+0"] = "scale:reset-font",
  ["ctrl+-"] = "scale:decrease-font",
  ["ctrl+="] = "scale:increase-font",
  ["ctrl+shift+0"] = "scale:reset",
  ["ctrl+shift+-"] = "scale:decrease",
  ["ctrl+shift+="] = "scale:increase",
}

if config.plugins.scale.use_mousewheel then
  keymap.add {
    ["ctrl+wheelup"] = "scale:increase-font",
    ["ctrl+wheeldown"] = "scale:decrease-font"
  }
end

-- the zooms as whole percentages: the UI's relative to the default scale
local function ui_percent()
  return math.floor(current_scale / get_reset_scale() * 100 + 0.5)
end
local function font_percent()
  return math.floor(font_zoom * 100 + 0.5)
end

-- each zoom, shown only while it isn't the default
core.status_view:add_item({
  name = "scale:zoom-font",
  alignment = StatusView.Item.RIGHT,
  predicate = function() return font_percent() ~= 100 end,
  get_item = function() return { style.text, font_percent() .. "%" } end,
  tooltip = "Editor font zoom (click to reset)",
  command = "scale:reset-font",
})
core.status_view:add_item({
  name = "scale:zoom",
  alignment = StatusView.Item.RIGHT,
  predicate = function() return ui_percent() ~= 100 end,
  get_item = function() return { style.text, "UI " .. ui_percent() .. "%" } end,
  tooltip = "UI zoom (click to reset)",
  command = "scale:reset",
})

return {
  ["set"] = set_scale,
  ["get"] = get_scale,
  ["increase"] = inc_scale,
  ["decrease"] = dec_scale,
  ["reset"] = res_scale,
  ["set_font_zoom"] = set_font_zoom,
  ["get_font_zoom"] = get_font_zoom,
}
