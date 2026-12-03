-- The plugin manager's list (plugin-manager:show): the add-ons lpm knows and the plugins and
-- color themes core finds, one row each, with what can be done to them in a menu (Enter, or
-- a right click). The header's buttons filter the list, each with a menu of its values
-- (Type, Status, On, Tested: one value or all; Source: any of them, the menu staying open
-- while they're ticked). Typing filters too: words match names and descriptions, and the
-- buttons' tokens can be typed:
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
local ContextMenu = require "core.contextmenu"
local RootView = require "core.rootview"
local PluginManager = require "plugins.plugin_manager"

-- The filter buttons' menu: core's, but an item with `keep_open` (a value ticked in a group
-- taking several) leaves it open, its items remade.
local Dropdown = ContextMenu:extend()

function Dropdown:new()
  Dropdown.super.new(self)
  self:register(nil, function() return self.make_items and self.make_items() end)
end

function Dropdown:refresh()
  local selected = self.selected
  self:show(self.position.x, self.position.y)
  self.selected, self.height = selected, self.items and self.items.height or 0
end

function Dropdown:on_mouse_pressed(button, px, py, clicks)
  if not self.show_context_menu then return false end
  local selected = button == "left" and self:get_item_selected()
  if selected and selected.keep_open and not selected.disabled then
    self:on_selected(selected)
    self:refresh()
    return true
  end
  return Dropdown.super.on_mouse_pressed(self, button, px, py, clicks)
end

function Dropdown:call_selected_item()
  local selected = self:get_item_selected()
  if selected and selected.keep_open and not selected.disabled then
    self:on_selected(selected)
    self:refresh()
    return
  end
  Dropdown.super.call_selected_item(self)
end

local dropdown = Dropdown()

local root_view_mouse_moved, root_view_update, root_view_draw = RootView.on_mouse_moved, RootView.update, RootView.draw
function RootView:on_mouse_moved(...)
  if dropdown:on_mouse_moved(...) then return end
  root_view_mouse_moved(self, ...)
end
function RootView:update(...)
  root_view_update(self, ...)
  dropdown:update()
end
function RootView:draw(...)
  dropdown:draw() -- queued (defer_draw) before the root view draws, which draws the queue
  root_view_draw(self, ...)
end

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
  included = "included",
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
  included = { installed = true, included = true },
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

-- "installed, on", "built in, off *", "included, off (needed by lsp)", "built in color": the
-- status, and for a plugin that's here whether it's on (* when that takes a restart), for
-- the color theme in use "in use"
local COMPAT_TEXT = { untested = ", untested", replaced = ", replaced by core", broken = ", broken" }

local function status_text(row)
  local text = STATUS_TEXT[row.status] or row.status
  local compat = COMPAT_TEXT[row.compat] or ""
  if row.type ~= "plugin" then
    return text .. " " .. row.type .. (row.type == "color" and on_value(row) == "on" and ", in use" or "") .. compat
  end
  if not is_present_plugin(row) then return text .. compat end
  local enabled, by = core.plugin_enabled(row.id)
  local loaded = package.loaded["plugins." .. row.id] ~= nil
  local on = row.status == "included" and core.addon_listed(row.id) and ", on (config)" or ", on"
  text = text .. (enabled and on or (by == "config" and ", off (user module)" or ", off"))
  if enabled ~= loaded and PluginManager.changed[row.id] then
    text = text .. " *" -- turned on or off this session: from the next start
  elseif loaded and not enabled then
    local needed = PluginManager.dependents(row.id, true)
    if #needed > 0 then text = text .. " (needed by " .. table.concat(needed, ", ") .. ")" end
  end
  return text .. compat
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
      local status = here and (on_disk.opt_in and "included" or "local") or addon.status
      local source
      if here then source = status
      elseif addon.status == "core" or addon.status == "bundled" then source = "built in"
      else source = PluginManager.source_name(addon.repository) end
      table.insert(rows, {
        id = id,
        type = type,
        status = status,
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
        -- what the add-on directory's manifest says of it (a package's: lpm doesn't know them)
        local info = PluginManager.local_manifests().addons[name] or {}
        local status = entry.builtin and "core" or entry.opt_in and "included" or "local"
        table.insert(rows, {
          id = name,
          type = type,
          status = status,
          version = info.version and tostring(info.version) or "",
          description = info.description and plain(tostring(info.description))
            or (entry.dir and common.home_encode(entry.dir) or ""),
          source = status == "core" and "built in" or status,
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
  for _, name in ipairs({ "included", "local", "built in" }) do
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

-- The filter's groups: their tokens' key, label and values ({ value, label }); a group
-- with `multiple` takes several values (any of them matches), the others one.
local GROUPS = {
  { key = "type", label = "Type", values = {
    { "plugin", "plugins" }, { "color", "colors" }, { "font", "fonts" }, { "library", "libraries" },
    { "meta", "meta" } } },
  { key = "status", label = "Status", values = {
    { "installed", "installed" }, { "builtin", "built in" }, { "included", "included" }, { "added", "added" },
    { "available", "available" }, { "upgradable", "upgradable" } } },
  { key = "on", label = "On", values = { { "on", "on" }, { "off", "off" } } },
  { key = "tested", label = "Tested", values = { { "yes", "yes" }, { "no", "no" } } },
  { key = "source", label = "Source", multiple = true },
}

function PluginView:group_values(group)
  if group.key ~= "source" then return group.values end
  local values = {}
  for _, name in ipairs(self.sources) do table.insert(values, { source_key(name), name }) end
  return values
end

-- A group's button text: "Type: colors", "Source: lite-xl, local", "Type: not color"
function PluginView:button_text(group, values)
  if not values then return group.label .. ": all" end
  local labels = {}
  for _, v in ipairs(values) do
    local label = v
    for _, gv in ipairs(self:group_values(group)) do if gv[1] == v then label = gv[2] end end
    table.insert(labels, label)
  end
  return group.label .. ": " .. (values.negated and "not " or "") .. table.concat(labels, ", ")
end

-- The header's layout (positions relative to the view): the filter line, then a button per
-- group, wrapping (a whole button at a time). Cached until the width, font, filter or rows
-- change.
function PluginView:layout_header()
  local font, lh = style.font, self:get_line_height()
  local cache_key = table.concat({ self.size.x, font:get_height(), self.filter }, "\0")
  if self.header and self.header.cache_key == cache_key then return self.header end
  local filter = parse_filter(self.filter)
  local left, right = style.padding.x, self.size.x - style.padding.x
  local pad = style.padding.x / 2
  local arrow_w = style.icon_font:get_width("-")
  local max_text = font:get_width("Source: lite-xl-plugin-manager, local")
  local x, y = left, style.padding.y / 2 + lh
  local buttons = {}
  for _, group in ipairs(GROUPS) do
    local values = filter.keys[group.key]
    local text = self:button_text(group, values)
    local text_w = math.min(font:get_width(text), max_text)
    local w = pad + text_w + pad + arrow_w + pad
    if x > left and x + w > right then x, y = left, y + lh end
    table.insert(buttons, {
      group = group, text = text, text_w = text_w, active = values ~= nil,
      x = x, y = y, w = w, h = lh,
    })
    x = x + w + pad
  end
  self.header = { cache_key = cache_key, buttons = buttons, height = y + lh + style.padding.y / 2 }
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

function PluginView:button_at(x, y)
  local px, py = x - self.position.x, y - self.position.y
  for _, button in ipairs(self:layout_header().buttons) do
    if px >= button.x and px < button.x + button.w and py >= button.y and py < button.y + button.h then
      return button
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

  -- header: the filter and what's shown, then the filter buttons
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
  local hint = PluginManager.restart_pending and "Restart to apply the changes" or "Enter or right click: actions"
  local hint_color = PluginManager.restart_pending and style.accent or style.dim
  local hint_w = font:get_width(hint)
  if x + style.padding.x * 2 + hint_w < hx + self.size.x - style.padding.x then
    common.draw_text(font, hint_color, hint, "right", hx, ty, self.size.x - style.padding.x, lh)
  end
  local inset = math.floor(style.padding.y / 4)
  local pad = style.padding.x / 2
  for _, button in ipairs(header.buttons) do
    local bx, by = hx + button.x, hy + button.y
    local open = self.open_button and self.open_button.group == button.group and dropdown.show_context_menu
    local bg = (button.active or open) and style.selection
      or (button.group == self.hovered_group and style.line_highlight) or style.background
    renderer.draw_rect(bx, by + inset, button.w, button.h - inset * 2, bg)
    if not button.active and not open then -- an outline, so it reads as a button
      local c = style.divider
      renderer.draw_rect(bx, by + inset, button.w, 1, c)
      renderer.draw_rect(bx, by + button.h - inset - 1, button.w, 1, c)
      renderer.draw_rect(bx, by + inset, 1, button.h - inset * 2, c)
      renderer.draw_rect(bx + button.w - 1, by + inset, 1, button.h - inset * 2, c)
    end
    local color = button.active and style.accent or style.text
    common.draw_text(font, color, common.truncate_text(font, button.text, button.text_w), "left", bx + pad, by, 0, button.h)
    common.draw_text(style.icon_font, color, "-", "right", bx, by, button.w - pad, button.h)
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

-- A group's value chosen in its menu: one value replaces the group's filter, or, in a
-- group with several (Source), is added or removed; nil (all) clears it.
function PluginView:choose(group, value)
  if value == nil then return self:set_filter_key(group.key, nil) end
  if not group.multiple then return self:set_filter_key(group.key, { value }) end
  local current = parse_filter(self.filter).keys[group.key]
  local values, had = {}, false
  if current and not current.negated then
    for _, v in ipairs(current) do
      if v == value then had = true else table.insert(values, v) end
    end
  end
  if not had then table.insert(values, value) end
  self:set_filter_key(group.key, values)
end

-- The menu of a group's values, below its button.
function PluginView:open_menu(button)
  local view, group = self, button.group
  self.open_button = button
  dropdown.make_items = function()
    local current = parse_filter(view.filter).keys[group.key]
    local active = {}
    if current and not current.negated then for _, v in ipairs(current) do active[v] = true end end
    local items = {
      { text = "all", active = current == nil, info = current == nil and "✓" or "", keep_open = false,
        command = function() view:choose(group, nil) end },
      ContextMenu.DIVIDER,
    }
    for _, gv in ipairs(view:group_values(group)) do
      table.insert(items, {
        text = gv[2],
        active = active[gv[1]] or false,
        info = active[gv[1]] and "✓" or "",
        keep_open = group.multiple,
        command = function() view:choose(group, gv[1]) end,
      })
    end
    return items
  end
  dropdown:show(self.position.x + button.x, self.position.y + button.y + button.h)
end

function PluginView:on_mouse_moved(x, y, ...)
  if PluginView.super.on_mouse_moved(self, x, y, ...) then return true end
  local button = self:button_at(x, y)
  local group = button and button.group
  if group ~= self.hovered_group then
    self.hovered_group = group
    core.redraw = true
  end
  self.cursor = button and "hand" or "arrow"
end

function PluginView:on_mouse_left()
  PluginView.super.on_mouse_left(self)
  if self.hovered_group then self.hovered_group = nil core.redraw = true end
end

function PluginView:on_mouse_pressed(button, x, y, clicks)
  if PluginView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local b = button == "left" and self:button_at(x, y)
  if b then
    self:open_menu(b)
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
