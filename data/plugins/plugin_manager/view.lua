-- The plugin manager's list (plugin-manager:show): the add-ons lpm knows and the plugins and
-- color themes core finds, one row each, with what can be done to them in a menu (Enter, or
-- a right click). The header's chips filter the list (Type, Status, On, Source: click one
-- to add or remove it, "all" to clear its group). Typing filters too: words match names and
-- descriptions, and the chips' tokens can be typed:
--   type:plugin|color|font|library|meta   status:installed|available|upgradable|builtin|added
--   on:on|off   tested:yes|no              source:<name>
-- keep rows with that (several values: any of them, as type:plugin,color; ! before the
-- value: not, as type:!color). status:installed is everything here, not merely available;
-- on:on is the plugins that load and the color theme in use, on:off the others here.
-- tested:no is an add-on from a source other than ours that our manifest's "compatibility"
-- doesn't list as tested (untested, broken or replaced by core); tested:yes the others.
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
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
  orphan = "installed (no source)",
  core = "built in",
  bundled = "built in",
  ["local"] = "added",
  incompatible = "incompatible",
}

function PluginView:new()
  PluginView.super.new(self)
  self.scrollable = true
  self.filter = ""
  self.all_rows = {}
  self.rows = {}
  self.sources = {}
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

-- a source as a filter value: lower case, without spaces ("built in" -> built-in)
local function source_key(source)
  return (source:lower():gsub("%s+", "-"))
end

---------------------------------------------------------------------------------------------
-- Filtering

-- The filter's tokens: { words = { ... }, keys = { type = { values..., negated = bool }, ... } }
local FILTER_KEYS = { type = true, status = true, source = true, on = true, tested = true }
local VALUE_ALIASES = { on = { yes = "on", no = "off" }, status = { here = "installed" } }

local function parse_filter(text)
  local filter = { words = {}, keys = {} }
  for token in text:lower():gmatch("%S+") do
    local key, value = token:match("^(%a+):(.*)$")
    if key and FILTER_KEYS[key] then
      local negated = value:sub(1, 1) == "!"
      if negated then value = value:sub(2) end
      local values = { negated = negated }
      for v in value:gmatch("[^,]+") do
        table.insert(values, VALUE_ALIASES[key] and VALUE_ALIASES[key][v] or v)
      end
      if #values > 0 then filter.keys[key] = values end
    else
      table.insert(filter.words, token)
    end
  end
  return filter
end

-- the statuses a row's status counts as, for status:
local STATUS_CLASSES = {
  installed = { installed = true },
  orphan = { installed = true },
  upgradable = { installed = true, upgradable = true },
  core = { installed = true, builtin = true },
  bundled = { installed = true, builtin = true },
  ["local"] = { installed = true, added = true },
  available = { available = true },
}

-- whether row is a plugin that's here (it can be turned on or off)
local function is_present_plugin(row)
  return row.type == "plugin" and row.status ~= "available"
end

-- on: a plugin that loads, the color theme in use (core.color_theme); off: another that's here
local function on_value(row)
  if row.type == "color" and row.status ~= "available" then
    return core.color_theme == row.id and "on" or "off"
  end
  if not is_present_plugin(row) then return nil end
  return core.plugin_enabled(row.id) and "on" or "off"
end

-- "no" for an add-on not known to work with this fork's core, else "yes"
local NOT_TESTED = { untested = true, broken = true, replaced = true }
local function tested_value(row)
  return NOT_TESTED[row.compat] and "no" or "yes"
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
      elseif key == "tested" then any = any or tested_value(row) == v
      elseif key == "source" then
        local s = source_key(row.source)
        if sources[v] then any = any or s == v
        else any = any or s:find(v, 1, true) ~= nil end
      elseif key == "on" then any = any or on_value(row) == v
      end
    end
    if any == values.negated then return false end
  end
  return true
end

---------------------------------------------------------------------------------------------
-- Rows

-- "installed, on", "built in, off *", "added, off (user module)", "built in color": the
-- status, and for a plugin that's here whether it's on (* when that takes a restart), for
-- the color theme in use "in use"
local COMPAT_TEXT = { untested = ", untested", replaced = ", replaced by core", broken = ", broken" }

local function status_text(row)
  local text = STATUS_TEXT[row.status] or row.status
  if COMPAT_TEXT[row.compat] then return text .. (row.type ~= "plugin" and " " .. row.type or "") .. COMPAT_TEXT[row.compat] end
  if row.type ~= "plugin" then
    return text .. " " .. row.type .. (row.type == "color" and on_value(row) == "on" and ", in use" or "")
  end
  if not is_present_plugin(row) then return text end
  local enabled, by = core.plugin_enabled(row.id)
  local loaded = package.loaded["plugins." .. row.id] ~= nil
  text = text .. (enabled and ", on" or (by == "config" and ", off (user module)" or ", off"))
  if enabled ~= loaded and by ~= "config" then text = text .. " *" end
  return text
end

-- The rows: lpm's add-ons, and plugins and colors core finds that lpm doesn't know (from an
-- added add-on directory, or copied in by hand), sorted by name. One core finds that lpm has
-- only as available (ours, from an add-on directory) is here: "added". Libraries only with
-- show_libraries, or when the filter asks for them (type:library).
function PluginView:rebuild()
  local rows, seen = {}, {}
  local filter = parse_filter(self.filter)
  local want_libraries = false
  for _, v in ipairs(filter.keys.type or {}) do
    if v == "library" and not filter.keys.type.negated then want_libraries = true end
  end
  local found = { plugin = PluginManager.local_plugins(), color = PluginManager.local_colors() }
  for id, addon in pairs(PluginManager.addons or {}) do
    local type = addon.type or "plugin"
    if (want_libraries or PluginManager.shown_type(addon)) and addon.status ~= "incompatible" then
      seen[type .. ":" .. id] = true
      local on_disk = found[type] and found[type][id]
      local here = addon.status == "available" and on_disk and not on_disk.builtin
      local source
      if here then source = "local"
      elseif addon.status == "core" or addon.status == "bundled" then source = "built in"
      else source = PluginManager.source_name(addon.repository) end
      table.insert(rows, {
        id = id,
        type = type,
        status = here and "local" or addon.status,
        version = addon.version and tostring(addon.version) or "",
        description = plain(addon.description or ""),
        source = source,
        addon = addon,
      })
    end
  end
  for type, list in pairs(found) do
    for name, entry in pairs(list) do
      if not seen[type .. ":" .. name] then
        table.insert(rows, {
          id = name,
          type = type,
          status = entry.builtin and "core" or "local",
          version = "",
          description = entry.dir and common.home_encode(entry.dir) or "",
          source = entry.builtin and "built in" or "local",
        })
      end
    end
  end
  for _, row in ipairs(rows) do
    local note
    row.compat, note = PluginManager.compatibility(row.id, row.source, row.type)
    if note then row.description = "(" .. (row.compat == "replaced" and "replaced by " or "") .. note .. ") " .. row.description end
    row.status_text = status_text(row)
  end

  -- the sources: the repositories' in their order, then the others
  local sources, names = {}, {}
  local function add_source(name)
    if name ~= "" and not names[source_key(name)] then
      names[source_key(name)] = true
      table.insert(sources, name)
    end
  end
  for _, repo in ipairs(PluginManager.repositories or {}) do
    add_source(PluginManager.source_name(PluginManager.repository_url(repo)))
  end
  local others = {}
  for _, row in ipairs(rows) do if not names[source_key(row.source)] then others[row.source] = true end end
  for _, name in ipairs({ "local", "built in" }) do
    if others[name] then add_source(name) others[name] = nil end
  end
  local rest = {}
  for name in pairs(others) do table.insert(rest, name) end
  table.sort(rest)
  for _, name in ipairs(rest) do add_source(name) end

  local shown = {}
  for _, row in ipairs(rows) do
    if matches(row, filter, names) then table.insert(shown, row) end
  end
  table.sort(shown, function(a, b) return a.id < b.id or (a.id == b.id and a.type < b.type) end)
  local selected = self.rows[self.selected]
  self.all_rows = rows
  self.rows = shown
  self.sources = sources
  self.selected = 1
  for i, row in ipairs(shown) do
    if selected and row.id == selected.id and row.type == selected.type then self.selected = i end
  end
  self.generation = PluginManager.generation
  self.columns = nil
  self.header = nil
end

function PluginView:update()
  if self.generation ~= PluginManager.generation or self.color_theme ~= core.color_theme then
    self.color_theme = core.color_theme
    self:rebuild()
  end
  PluginView.super.update(self)
end

---------------------------------------------------------------------------------------------
-- Layout

function PluginView:get_line_height()
  return style.font:get_height() + style.padding.y
end

local GROUPS = {
  { key = "type", label = "Type", chips = {
    { "plugin", "plugins" }, { "color", "colors" }, { "font", "fonts" }, { "library", "libraries" },
    { "meta", "meta" } } },
  { key = "status", label = "Status", chips = {
    { "installed", "installed" }, { "available", "available" }, { "upgradable", "upgradable" } } },
  { key = "on", label = "On", chips = { { "on", "on" }, { "off", "off" } } },
  { key = "tested", label = "Tested", chips = { { "yes", "yes" }, { "no", "no" } } },
  { key = "source", label = "Source" },
}

-- The header's layout (positions relative to the view): the filter line, then the chip
-- groups flowing left to right, wrapping. Cached until the width, font, filter or rows change.
function PluginView:layout_header()
  local font, lh = style.font, self:get_line_height()
  local cache_key = table.concat({ self.size.x, font:get_height(), self.filter }, "\0")
  if self.header and self.header.cache_key == cache_key then return self.header end
  local filter = parse_filter(self.filter)
  local left, right = style.padding.x, self.size.x - style.padding.x
  local gap, pad = style.padding.x, style.padding.x / 2
  local x, y = left, style.padding.y / 2 + lh
  local labels, chips = {}, {}
  for _, group in ipairs(GROUPS) do
    local list = group.chips
    if group.key == "source" then
      list = {}
      for _, name in ipairs(self.sources) do table.insert(list, { source_key(name), name }) end
    end
    local values = filter.keys[group.key]
    local active = {}
    if values and not values.negated then
      for _, v in ipairs(values) do active[v] = true end
    end
    local items = { { value = nil, label = "all", active = values == nil } }
    for _, c in ipairs(list) do
      table.insert(items, { value = c[1], label = c[2], active = active[c[1]] or false })
    end
    local label = group.label .. ":"
    local lw = font:get_width(label) + pad
    local first_w = font:get_width(items[1].label) + pad * 2
    if x > left and x + lw + first_w > right then x, y = left, y + lh end
    table.insert(labels, { text = label, x = x, y = y })
    x = x + lw
    for _, item in ipairs(items) do
      local w = font:get_width(item.label) + pad * 2
      if x + w > right and x > left then x, y = left + lw, y + lh end
      item.key, item.x, item.y, item.w, item.h = group.key, x, y, w, lh
      table.insert(chips, item)
      x = x + w + pad / 2
    end
    x = x + gap * 2
  end
  self.header = {
    cache_key = cache_key, labels = labels, chips = chips,
    height = y + lh + style.padding.y / 2,
  }
  return self.header
end

function PluginView:get_header_height()
  return self:layout_header().height
end

function PluginView:get_scrollable_size()
  return self:get_header_height() + #self.rows * self:get_line_height() + style.padding.y
end

-- Column widths from the content (every row, filtered or not, so they don't move while
-- filtering), each capped at a share of the width; the description takes the rest.
local COLUMNS = {
  { key = "id", cap = 0.3 },
  { key = "status_text", cap = 0.3 },
  { key = "version", cap = 0.07 }, -- a few have dates (20230616.094245): truncated
  { key = "source", cap = 0.2 },
}

function PluginView:get_columns(width)
  local font = style.font
  local cache_key = width .. "\0" .. font:get_height()
  if self.columns and self.columns.cache_key == cache_key then return self.columns end
  local columns = { cache_key = cache_key }
  local gap = style.padding.x * 2
  for _, c in ipairs(COLUMNS) do
    local longest = {}
    for _, row in ipairs(self.all_rows) do
      local text = row[c.key]
      -- measuring each is slow: only the longest few by bytes (UTF-8 widths vary a little)
      if #longest < 8 or #text > #longest[#longest] then
        table.insert(longest, text)
        table.sort(longest, function(a, b) return #a > #b end)
        longest[9] = nil
      end
    end
    local w = 0
    for _, text in ipairs(longest) do w = math.max(w, font:get_width(text)) end
    columns[c.key] = w > 0 and math.min(w + gap, math.floor(width * c.cap)) or 0
  end
  self.columns = columns
  return columns
end

function PluginView:row_at(y)
  if y < self.position.y + self:get_header_height() then return nil end
  local _, oy = self:get_content_offset()
  local i = math.floor((y - oy - self:get_header_height()) / self:get_line_height()) + 1
  return self.rows[i] and i or nil
end

function PluginView:chip_at(x, y)
  local px, py = x - self.position.x, y - self.position.y
  for _, chip in ipairs(self:layout_header().chips) do
    if px >= chip.x and px < chip.x + chip.w and py >= chip.y and py < chip.y + chip.h then
      return chip
    end
  end
end

function PluginView:scroll_to_selected()
  local lh, hh = self:get_line_height(), self:get_header_height()
  local top = hh + (self.selected - 1) * lh
  if top < self.scroll.to.y + hh then
    self.scroll.to.y = math.max(0, top - hh)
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

---------------------------------------------------------------------------------------------
-- Drawing

function PluginView:draw()
  self:draw_background(style.background)
  local font, lh = style.font, self:get_line_height()
  local ox, oy = self:get_content_offset()
  local x0 = ox + style.padding.x
  local width = self.size.x - style.padding.x * 2
  local header = self:layout_header()
  local columns = self:get_columns(width)

  -- rows (under the header, which is drawn over them)
  local y = oy + header.height
  local first = math.max(1, math.floor((self.position.y - y) / lh) + 1)
  for i = first, #self.rows do
    local row = self.rows[i]
    local ry = y + (i - 1) * lh
    if ry > self.position.y + self.size.y then break end
    if i == self.selected then
      renderer.draw_rect(self.position.x, ry, self.size.x, lh, style.line_highlight)
    end
    local x = x0
    local function cell(text, color, w)
      if w > 0 then
        common.draw_text(font, color, common.truncate_text(font, text, w - style.padding.x), "left", x, ry, w, lh)
      end
      x = x + w
    end
    cell(row.id, row.status == "available" and style.text or style.accent, columns.id)
    local status_color = style.dim
    if on_value(row) == "on" then status_color = style.good
    elseif COMPAT_TEXT[row.compat] then status_color = style.warn end
    cell(row.status_text, status_color, columns.status_text)
    cell(row.version, style.dim, columns.version)
    cell(row.source, style.dim, columns.source)
    local rest = x0 + width - x
    if rest > 0 then
      common.draw_text(font, style.dim, common.truncate_text(font, row.description, rest), "left", x, ry, rest, lh)
    end
  end

  -- header: the filter and what's shown, then the chips
  local hx, hy = self.position.x, self.position.y
  renderer.draw_rect(hx, hy, self.size.x, header.height, style.background)
  local ty = hy + style.padding.y / 2
  local x
  if self.filter ~= "" then
    x = common.draw_text(font, style.dim, "Filter: ", "left", hx + style.padding.x, ty, 0, lh)
    x = common.draw_text(font, style.text, self.filter, "left", x, ty, 0, lh)
  else
    x = common.draw_text(font, style.dim, "Type to filter by name or description", "left", hx + style.padding.x, ty, 0, lh)
  end
  local state
  if PluginManager.refreshing then state = "Listing add-ons..."
  elseif PluginManager.error then state = "lpm: " .. PluginManager.error
  elseif not PluginManager.addons then state = "Not listed yet"
  else state = string.format("%d of %d", #self.rows, #self.all_rows) end
  x = common.draw_text(font, PluginManager.error and style.error or style.dim, "   " .. state, "left", x, ty, 0, lh)
  local hint = #PluginManager.pending > 0 and "Restart to apply the changes" or "Enter or right click: actions"
  local hint_color = #PluginManager.pending > 0 and style.accent or style.dim
  local hint_w = font:get_width(hint)
  if x + style.padding.x * 2 + hint_w < hx + self.size.x - style.padding.x then
    common.draw_text(font, hint_color, hint, "right", hx, ty, self.size.x - style.padding.x, lh)
  end
  for _, label in ipairs(header.labels) do
    common.draw_text(font, style.dim, label.text, "left", hx + label.x, hy + label.y, 0, lh)
  end
  for _, chip in ipairs(header.chips) do
    local cx, cy = hx + chip.x, hy + chip.y
    local inset = math.floor(style.padding.y / 4)
    if chip.active then
      renderer.draw_rect(cx, cy + inset, chip.w, chip.h - inset * 2, style.selection)
    elseif chip == self.hovered_chip then
      renderer.draw_rect(cx, cy + inset, chip.w, chip.h - inset * 2, style.line_highlight)
    end
    common.draw_text(font, chip.active and style.accent or style.text, chip.label, "center", cx, cy, chip.w, chip.h)
  end
  renderer.draw_rect(hx, hy + header.height - 1, self.size.x, 1, style.divider)

  self:draw_scrollbar()
end

---------------------------------------------------------------------------------------------
-- Input

function PluginView:set_filter(text)
  self.filter = text
  self:rebuild()
  self:select(1)
end

---Sets the filter's token for `key` to `values` (a list; nil or empty: none), keeping the
---rest of the filter.
function PluginView:set_filter_key(key, values)
  local kept = {}
  for t in self.filter:gmatch("%S+") do
    if not t:lower():find("^" .. key .. ":") then table.insert(kept, t) end
  end
  if values and #values > 0 then table.insert(kept, key .. ":" .. table.concat(values, ",")) end
  self:set_filter(table.concat(kept, " "))
end

-- A chip clicked: "all" clears its group; another adds or removes its value (replacing a
-- negated token of the group).
function PluginView:toggle_chip(chip)
  if chip.value == nil then return self:set_filter_key(chip.key, nil) end
  local current = parse_filter(self.filter).keys[chip.key]
  local values = {}
  if current and not current.negated then
    for _, v in ipairs(current) do if v ~= chip.value then table.insert(values, v) end end
  end
  if not chip.active then table.insert(values, chip.value) end
  self:set_filter_key(chip.key, values)
end

function PluginView:on_mouse_moved(x, y, ...)
  if PluginView.super.on_mouse_moved(self, x, y, ...) then return true end
  local chip = self:chip_at(x, y)
  if chip ~= self.hovered_chip then
    self.hovered_chip = chip
    core.redraw = true
  end
  self.cursor = chip and "hand" or "arrow"
end

function PluginView:on_mouse_left()
  PluginView.super.on_mouse_left(self)
  if self.hovered_chip then self.hovered_chip = nil core.redraw = true end
end

function PluginView:on_mouse_pressed(button, x, y, clicks)
  if PluginView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local chip = button == "left" and self:chip_at(x, y)
  if chip then
    self:toggle_chip(chip)
    self.hovered_chip = nil
    return true
  end
  local i = self:row_at(y)
  if i then
    self:select(i)
    if button == "left" and clicks == 2 then command.perform("plugin-manager:actions") end
    return true
  end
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
  if row.status == "available" then
    if row.compat == "replaced" then
      table.insert(items, { text = "Replaced by core: not installable", command = function() end, disabled = true })
    else
      add(row.compat == "broken" and "Install (known broken)..." or "Install", function() PluginManager.install(row.id) end)
    end
  end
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
    local text = "Nothing to do"
    if row.status == "core" or row.status == "bundled" then
      text = row.type == "plugin" and "Built in: can only be turned off" or "Built in"
    end
    table.insert(items, { text = text, command = function() end, disabled = true })
  end
  -- filters from the row
  local ContextMenu = require "core.contextmenu"
  table.insert(items, ContextMenu.DIVIDER)
  local view = self
  if row.source ~= "" then
    add("Show Only From " .. row.source, function() view:set_filter_key("source", { source_key(row.source) }) end)
  end
  local type_name = row.type:gsub("^%l", string.upper) .. (row.type == "library" and "" or "s")
  if row.type == "library" then type_name = "Libraries" end
  add("Show Only " .. type_name, function() view:set_filter_key("type", { row.type }) end)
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
  if config.plugins.contextmenu == false then return nil end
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
    v:set_filter(v.filter:sub(1, (utf8.offset(v.filter, -1) or 1) - 1))
  end,
  ["plugin-manager:clear-filter"] = function(v)
    v:set_filter("")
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
