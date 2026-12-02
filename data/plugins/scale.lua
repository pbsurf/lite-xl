-- mod-version:3
-- Commands, keys and status bar items for the two zooms, which core.scale does: the
-- UI's (SCALE: every size and font, ctrl+shift+=/-/0) and the editor font's (the code
-- and syntax fonts, ctrl+=/-/0). They multiply. The UI's default is config.scale (else
-- the environment's or the desktop's); neither is remembered between sessions.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local scale = require "core.scale"
local style = require "core.style"
local StatusView = require "core.statusview"

config.plugins.scale = common.merge({
  -- Allow using CTRL + MouseWheel for changing the editor font's size.
  use_mousewheel = true
}, config.plugins.scale)

local step = 0.05

-- The config specification used by gui generators
config.plugins.scale.config_spec = {
  name = "Scale",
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
  ["scale:reset"   ] = function() scale.set(scale.get_default()) end,
  ["scale:decrease"] = function() scale.set(scale.get() - step) end,
  ["scale:increase"] = function() scale.set(scale.get() + step) end,
  ["scale:reset-font"   ] = function() scale.set_font_zoom(1) end,
  ["scale:decrease-font"] = function() scale.set_font_zoom(scale.get_font_zoom() - step) end,
  ["scale:increase-font"] = function() scale.set_font_zoom(scale.get_font_zoom() + step) end,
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

-- the zooms as whole percentages: the UI's relative to its default
local function ui_percent()
  return math.floor(scale.get() / scale.get_default() * 100 + 0.5)
end
local function font_percent()
  return math.floor(scale.get_font_zoom() * 100 + 0.5)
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
