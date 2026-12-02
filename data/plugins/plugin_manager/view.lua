-- The plugin manager's list (plugin-manager:show): the add-ons lpm knows and the plugins
-- core found, one row each, with what can be done to them in a menu (Enter, or a right
-- click). Typing filters the list: words match names and descriptions, and
--   type:plugin|color|library        status:installed|builtin|added|available|upgradable|here
--   source:<name>                     on:yes|no
-- keep rows with that (several values: any of them, as type:plugin,color; ! before the
-- value: not, as type:!color). status:here is everything not merely available.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local View = require "core.view"
local PluginManager = require "plugins.plugin_manager"

local PluginView = View:extend()

function PluginView:__tostring() return "PluginView" end

local STATUS_TEXT = {
  installed = "installed",
  available = "available",
  upgradable = "upgradable",
  orphan = "installed (no repository)",
  core = "built in",
  bundled = "built in",
  ["local"] = "added",
  incompatible = "incompatible",
}

function PluginView:new()
  PluginView.super.new(self)
  self.scrollable = true
  self.filter = ""
  self.rows = {}
  self.selected = 1
  self.generation = -1
  if not PluginManager.addons and not PluginManager.refreshing then
    core.add_thread(function() PluginManager.refresh() end)
  end
end

function PluginView:get_name() return "Plugins" end

-- A manifest's description as plain text: Markdown links as their text, and links to
-- screenshots and the like in parentheses (`*([screenshot](https://...))*`) left out.
local function plain(text)
  text = text:gsub("%s*%*?%(%[[^%]]*%]%b()%)%*?", "")
  text = text:gsub("!?%[([^%]]*)%]%b()", "%1")
  return text
end

-- The filter's tokens: { words = { ... }, keys = { type = { values..., negated = bool }, ... } }
local FILTER_KEYS = { type = true, status = true, source = true, on = true }
local function parse_filter(text)
  local filter = { words = {}, keys = {} }
  for token in text:lower():gmatch("%S+") do
    local key, value = token:match("^(%a+):(.*)$")
    if key and FILTER_KEYS[key] then
      local negated = value:sub(1, 1) == "!"
      if negated then value = value:sub(2) end
      local values = { negated = negated }
      for v in value:gmatch("[^,]+") do table.insert(values, v) end
      if #values > 0 then filter.keys[key] = values end
    else
      table.insert(filter.words, token)
    end
  end
  return filter
end

-- the statuses a row's status counts as, for status:
local STATUS_CLASSES = {
  installed = { installed = true, here = true },
  orphan = { installed = true, here = true },
  upgradable = { installed = true, upgradable = true, here = true },
  core = { builtin = true, here = true },
  bundled = { builtin = true, here = true },
  ["local"] = { added = true, here = true },
  available = { available = true },
}

local function on_value(row)
  if row.type ~= "plugin" or row.status == "available" then return nil end
  return core.plugin_enabled(row.id) and "yes" or "no"
end

-- source:<value> is a source's name exactly when one is called that, else part of one
local function matches(row, filter, sources)
  for _, word in ipairs(filter.words) do
    if not row.id:lower():find(word, 1, true) and not row.description:lower():find(word, 1, true) then
      return false
    end
  end
  for key, values in pairs(filter.keys) do
    local any = false
    for _, v in ipairs(values) do
      if key == "type" then any = any or row.type == v
      elseif key == "status" then any = any or (STATUS_CLASSES[row.status] or {})[v] == true
      elseif key == "source" then
        if sources[v] then any = any or row.source:lower() == v
        else any = any or row.source:lower():find(v, 1, true) ~= nil end
      elseif key == "on" then any = any or on_value(row) == v
      end
    end
    if any == values.negated then return false end
  end
  return true
end

-- The rows: lpm's add-ons, and plugins core found that lpm doesn't know (from an added
-- add-on directory, or copied in by hand), sorted by name. A plugin core found that lpm
-- has only as available (ours, from an add-on directory) is here: "added". Libraries
-- only with show_libraries, or when the filter asks for them (type:library).
function PluginView:rebuild()
  local rows, seen = {}, {}
  local filter = parse_filter(self.filter)
  local want_libraries = false
  for _, v in ipairs(filter.keys.type or {}) do
    if v == "library" and not filter.keys.type.negated then want_libraries = true end
  end
  local local_plugins = PluginManager.local_plugins()
  for id, addon in pairs(PluginManager.addons or {}) do
    if (want_libraries or PluginManager.shown_type(addon)) and addon.status ~= "incompatible" then
      seen[id] = true
      local here = addon.status == "available" and addon.type == "plugin" and local_plugins[id]
      local source
      if here then source = "local"
      elseif addon.status == "core" or addon.status == "bundled" then source = "built in"
      else source = PluginManager.source_name(addon.repository) end
      table.insert(rows, {
        id = id,
        type = addon.type or "plugin",
        status = here and "local" or addon.status,
        version = addon.version and tostring(addon.version) or "",
        description = plain(addon.description or ""),
        source = source,
        addon = addon,
      })
    end
  end
  for name, entry in pairs(local_plugins) do
    if not seen[name] then
      table.insert(rows, {
        id = name,
        type = "plugin",
        status = "local",
        version = "",
        description = entry.dir and common.home_encode(entry.dir) or "",
        source = "local",
      })
    end
  end
  local sources = {}
  for _, row in ipairs(rows) do sources[row.source:lower()] = true end
  local shown = {}
  for _, row in ipairs(rows) do
    if matches(row, filter, sources) then table.insert(shown, row) end
  end
  table.sort(shown, function(a, b) return a.id < b.id end)
  local selected_id = self.rows[self.selected] and self.rows[self.selected].id
  self.rows = shown
  self.selected = 1
  for i, row in ipairs(shown) do
    if row.id == selected_id then self.selected = i end
  end
  self.generation = PluginManager.generation
end

-- whether row is a plugin that's here (it can be turned on or off)
local function is_present_plugin(row)
  return row.type == "plugin" and row.status ~= "available"
end

-- "on", "off", "off (user module)", with " *" when that takes a restart
local function on_text(row)
  if not is_present_plugin(row) then return "" end
  local enabled, by = core.plugin_enabled(row.id)
  local loaded = package.loaded["plugins." .. row.id] ~= nil
  local text = enabled and "on" or (by == "config" and "off (user module)" or "off")
  if enabled ~= loaded and by ~= "config" then text = text .. " *" end
  return text
end

function PluginView:update()
  if self.generation ~= PluginManager.generation then self:rebuild() end
  PluginView.super.update(self)
end

function PluginView:get_line_height()
  return style.font:get_height() + style.padding.y
end

function PluginView:get_header_height()
  return self:get_line_height() * 3 + style.padding.y
end

function PluginView:get_scrollable_size()
  return self:get_header_height() + #self.rows * self:get_line_height() + style.padding.y
end

function PluginView:row_at(y)
  local _, oy = self:get_content_offset()
  local i = math.floor((y - oy - self:get_header_height()) / self:get_line_height()) + 1
  return self.rows[i] and i or nil
end

function PluginView:scroll_to_selected()
  local lh = self:get_line_height()
  local top = self:get_header_height() + (self.selected - 1) * lh
  if top < self.scroll.to.y + self:get_header_height() then
    self.scroll.to.y = math.max(0, top - self:get_header_height())
  elseif top + lh > self.scroll.to.y + self.size.y then
    self.scroll.to.y = top + lh - self.size.y
  end
end

function PluginView:select(i)
  if #self.rows == 0 then return end
  self.selected = common.clamp(i, 1, #self.rows)
  self:scroll_to_selected()
  core.redraw = true
end

function PluginView:get_page_size()
  return math.max(1, math.floor((self.size.y - self:get_header_height()) / self:get_line_height()))
end

function PluginView:draw()
  self:draw_background(style.background)
  local font, lh = style.font, self:get_line_height()
  local ox, oy = self:get_content_offset()
  local x0 = ox + style.padding.x
  local width = self.size.x - style.padding.x * 2

  -- rows (under the header, which is drawn over them)
  local columns = {
    name = math.min(font:get_width("w") * 28, width * 0.3),
    status = font:get_width("installed (no repository)  "),
    on = font:get_width("off (user module) *  "),
    version = font:get_width("00000.0.0  "),
    source = font:get_width("lite-xl-plugins  "),
  }
  local y = oy + self:get_header_height()
  local first = math.max(1, math.floor((self.position.y - y) / lh) + 1)
  for i = first, #self.rows do
    local row = self.rows[i]
    local ry = y + (i - 1) * lh
    if ry > self.position.y + self.size.y then break end
    if i == self.selected then
      renderer.draw_rect(self.position.x, ry, self.size.x, lh, style.line_highlight)
    end
    local x = x0
    local name_color = row.status == "available" and style.text or style.accent
    common.draw_text(font, name_color, common.truncate_text(font, row.id, columns.name - style.padding.x), "left", x, ry, columns.name, lh)
    x = x + columns.name
    local status = STATUS_TEXT[row.status] or row.status
    if row.type ~= "plugin" then status = status .. " " .. row.type end
    common.draw_text(font, style.dim, status, "left", x, ry, columns.status, lh)
    x = x + columns.status
    local on = on_text(row)
    common.draw_text(font, on:find("^on") and style.good or style.dim, on, "left", x, ry, columns.on, lh)
    x = x + columns.on
    common.draw_text(font, style.dim, row.version, "left", x, ry, columns.version, lh)
    x = x + columns.version
    common.draw_text(font, style.dim, common.truncate_text(font, row.source, columns.source - style.padding.x), "left", x, ry, columns.source, lh)
    x = x + columns.source
    local rest = x0 + width - x
    if rest > 0 then
      common.draw_text(font, style.dim, common.truncate_text(font, row.description, rest), "left", x, ry, rest, lh)
    end
  end

  -- header: what's shown, the filter, and how to act
  local hy = self.position.y
  renderer.draw_rect(self.position.x, hy, self.size.x, self:get_header_height(), style.background)
  local state
  if PluginManager.refreshing then state = "Listing add-ons..."
  elseif PluginManager.error then state = "lpm: " .. PluginManager.error
  elseif not PluginManager.addons then state = "Not listed yet"
  else state = string.format("%d add-ons", #self.rows) end
  local filter = self.filter ~= "" and ("Filter: " .. self.filter .. "   ") or "Type to filter   "
  local x = common.draw_text(font, style.text, filter, "left", x0, hy + style.padding.y / 2, 0, lh)
  common.draw_text(font, PluginManager.error and style.error or style.dim, state, "left", x, hy + style.padding.y / 2, 0, lh)
  local sources = {}
  for _, repo in ipairs(PluginManager.repositories or {}) do
    table.insert(sources, PluginManager.source_name(PluginManager.repository_url(repo)))
  end
  local configured = type(require("core.config").plugins.plugin_manager.repositories) == "table"
  local sources_text = "Sources" .. (configured and " (from the config)" or "") .. ": "
    .. (#sources > 0 and table.concat(sources, ", ") or "-")
  common.draw_text(font, style.dim, common.truncate_text(font, sources_text, width), "left", x0, hy + style.padding.y / 2 + lh, 0, lh)
  local hint = "Enter or right click: actions   * takes a restart   filter: type:color  status:installed  source:name  on:no"
  if #PluginManager.pending > 0 then hint = "Restart to apply the changes   " .. hint end
  common.draw_text(font, style.dim, common.truncate_text(font, hint, width), "left", x0, hy + style.padding.y / 2 + lh * 2, 0, lh)
  renderer.draw_rect(self.position.x, hy + self:get_header_height() - 1, self.size.x, 1, style.divider)

  self:draw_scrollbar()
end

function PluginView:on_mouse_pressed(button, x, y, clicks)
  if PluginView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local i = self:row_at(y)
  if i then
    self:select(i)
    if button == "left" and clicks == 2 then command.perform("plugin-manager:actions") end
    return true
  end
end

function PluginView:set_filter(text)
  self.filter = text
  self:rebuild()
  self:select(1)
end

---Adds a filter token (type:color...), replacing one of the same key.
function PluginView:add_filter(token)
  local key = token:match("^(%a+):")
  local kept = {}
  for t in self.filter:gmatch("%S+") do
    if not key or not t:lower():find("^" .. key .. ":") then table.insert(kept, t) end
  end
  table.insert(kept, token)
  self:set_filter(table.concat(kept, " "))
end

function PluginView:on_text_input(text)
  self:set_filter(self.filter .. text)
end

---The selected row's actions, as context menu items.
function PluginView:actions()
  local row = self.rows[self.selected]
  if not row then return {} end
  local items = {}
  local function add(text, fn) table.insert(items, { text = text, command = fn }) end
  if row.status == "available" then add("Install", function() PluginManager.install(row.id) end) end
  if is_present_plugin(row) then
    local enabled, by = core.plugin_enabled(row.id)
    if enabled then
      add("Turn Off", function() PluginManager.set_enabled(row.id, false) end)
    elseif by ~= "config" then
      add("Turn On", function() PluginManager.set_enabled(row.id, true) end)
    else
      table.insert(items, { text = "Off in the user module", command = function() end, disabled = true })
    end
  end
  if row.status == "installed" or row.status == "orphan" or row.status == "upgradable" then
    add("Reinstall", function() PluginManager.reinstall(row.id) end)
    add("Uninstall", function() PluginManager.uninstall(row.id) end)
  end
  if #items == 0 then
    table.insert(items, { text = row.status == "core" and "Built in: can only be turned off" or "Nothing to do", command = function() end, disabled = true })
  end
  -- filters from the row
  local ContextMenu = require "core.contextmenu"
  table.insert(items, ContextMenu.DIVIDER)
  local view = self
  local function filter_item(text, token)
    add(text, function() view:add_filter(token) end)
  end
  if row.source ~= "" then
    filter_item("Show Only From " .. row.source, "source:" .. (row.source:find("%s") and row.source:gsub("%s.*", "") or row.source))
  end
  filter_item("Show Only " .. row.type:gsub("^%l", string.upper) .. (row.type == "library" and "" or "s"), "type:" .. row.type)
  filter_item("Show Only Installed", "status:here")
  if self.filter ~= "" then add("Clear Filter", function() view:set_filter("") end) end
  return items
end

---Opens the list, or goes to it if it's open.
function PluginView.open()
  for _, view in ipairs(core.root_view.root_node:get_children()) do
    if view:is(PluginView) then
      core.root_view.root_node:get_node_for_view(view):set_active_view(view)
      return view
    end
  end
  local view = PluginView()
  core.root_view:get_active_node_default():add_view(view)
  return view
end

local function contextmenu()
  if require("core.config").plugins.contextmenu == false then return nil end
  local ok, menu = pcall(require, "plugins.contextmenu")
  return ok and menu or nil
end

command.add(PluginView, {
  ["plugin-manager:select-previous"] = function(v) v:select(v.selected - 1) end,
  ["plugin-manager:select-next"] = function(v) v:select(v.selected + 1) end,
  ["plugin-manager:select-page-up"] = function(v) v:select(v.selected - v:get_page_size()) end,
  ["plugin-manager:select-page-down"] = function(v) v:select(v.selected + v:get_page_size()) end,
  ["plugin-manager:select-first"] = function(v) v:select(1) end,
  ["plugin-manager:select-last"] = function(v) v:select(#v.rows) end,
  ["plugin-manager:actions"] = function(v)
    local menu = contextmenu()
    if not menu or not v.rows[v.selected] then return end
    local _, oy = v:get_content_offset()
    local y = oy + v:get_header_height() + v.selected * v:get_line_height()
    v.menu_from_keyboard = true -- the selected row's (the position is below it)
    menu:show(v.position.x + style.padding.x * 4, math.min(y, v.position.y + v.size.y))
    v.menu_from_keyboard = nil
  end,
})

command.add(function() return core.active_view:is(PluginView) and core.active_view.filter ~= "", core.active_view end, {
  ["plugin-manager:delete-filter-character"] = function(v)
    v.filter = v.filter:sub(1, (utf8.offset(v.filter, -1) or 1) - 1)
    v:rebuild()
  end,
  ["plugin-manager:clear-filter"] = function(v)
    v.filter = ""
    v:rebuild()
  end,
})

keymap.add({
  ["up"] = "plugin-manager:select-previous",
  ["down"] = "plugin-manager:select-next",
  ["pageup"] = "plugin-manager:select-page-up",
  ["pagedown"] = "plugin-manager:select-page-down",
  ["home"] = "plugin-manager:select-first",
  ["end"] = "plugin-manager:select-last",
  ["return"] = "plugin-manager:actions",
  ["backspace"] = "plugin-manager:delete-filter-character",
  ["escape"] = "plugin-manager:clear-filter",
})

-- the actions of the row right-clicked (selected first)
local menu = contextmenu()
if menu then
  menu:register(function() return core.active_view:is(PluginView) end, function(x, y)
    local view = core.active_view
    local i = y and not view.menu_from_keyboard and view:row_at(y)
    if i then view:select(i) end
    return view:actions()
  end)
end

return PluginView
