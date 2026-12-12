local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local Object = require "core.object"
local View = require "core.view"

local divider_width = 1
local divider_padding = 5
local DIVIDER = {}

---An item in the context menu.
---@class core.contextmenu.item
---@field text string
---@field info string|nil If provided, this text is displayed on the right side of the menu.
---Without it, the key binding of `command`, if any, is displayed there.
---@field active boolean|nil If true, the text is drawn in the accent color (e.g. the current choice).
---@field checked boolean|nil If true, a check mark is drawn on the right side (after any info).
---@field disabled boolean|nil If true, the item is dimmed and can't be chosen; set on
---show for items whose command wouldn't act (see `command.enabled`).
---@field command string|fun()
---@field shift core.contextmenu.item|nil The item while Shift is held (e.g. a
---stronger form of the command), in its place.

---A list of items with the same predicate.
---@see core.command.predicate
---@class core.contextmenu.itemset
---@field predicate core.command.predicate
---@field items core.contextmenu.item[]
---@field exclusive boolean|nil When its predicate holds, only the exclusive sets show.
---@field order number Where the set goes among the others (lowest first; in the order registered among equals).

---A context menu.
---@class core.contextmenu : core.object
---@field itemset core.contextmenu.itemset[]
---@field show_context_menu boolean
---@field selected number
---@field position core.view.position
---@field current_scale number
---@field modal boolean
local ContextMenu = Object:extend()

---A modal menu takes the keyboard while shown (see ContextMenu:on_key_pressed).
---Menus that are part of something handling keys itself (the menubar's) aren't.
---Typing goes to `core.context_menu:on_text_input(text)` if it has one, else
---nowhere.
ContextMenu.modal = true

function ContextMenu:__tostring() return "ContextMenu" end

---A unique value representing the divider in a context menu.
ContextMenu.DIVIDER = DIVIDER

---Creates a new context menu.
function ContextMenu:new()
  self.itemset = {}
  self.show_context_menu = false
  self.selected = -1
  self.height = 0
  self.position = { x = 0, y = 0 }
  self.current_scale = SCALE
end

-- the size of a checked item's check mark
local function check_size()
  return math.floor(style.font:get_height() * 0.7)
end

-- the item as it is now: its Shift variant while Shift is held
local function current(item)
  return item.shift and keymap.modkeys["shift"] and item.shift or item
end

local function get_item_size(item)
  local lw, lh
  if item.shift then
    -- room for either
    local w1, h1 = get_item_size(item.shift)
    local w2, h2 = get_item_size({ text = item.text, info = item.info, checked = item.checked })
    return math.max(w1, w2), math.max(h1, h2)
  elseif item == DIVIDER then
    lw = 0
    lh = divider_width + divider_padding * SCALE * 2
  else
    lw = style.font:get_width(item.text)
    if item.info then
      lw = lw + style.padding.x + style.font:get_width(item.info)
    end
    if item.checked then
      lw = lw + style.padding.x + check_size()
    end
    lh = style.font:get_height() + style.padding.y
  end
  return lw, lh
end

local function update_items_size(items, update_binding)
  local width, height = 0, 0
  for _, item in ipairs(items) do
    if update_binding and item ~= DIVIDER then
      for _, it in ipairs { item, item.shift } do
        if it.info == nil then it.info = keymap.get_binding(it.command) end
      end
    end
    local lw, lh = get_item_size(item)
    width = math.max(width, lw)
    height = height + lh
  end
  width = width + style.padding.x * 2
  items.width, items.height = width, height
end

---Registers a list of items into the context menu with a predicate.
---`items` may be a function, called with the menu's position when it is shown,
---that returns the items (or nil for none), for menus that depend on where it opens.
---An `exclusive` set shows alone (with any other exclusive ones that apply), in
---place of the rest: for a part of a view with a menu of its own, e.g. a gutter.
---A number is its priority (`true` is 1): of the exclusive sets that apply, only
---those of the highest show, so a part within another (a column of the gutter)
---can have its own menu in place of the whole's.
---`order` places the set among the others that show: lowest first, those of the
---same order (by default 0) in the order registered. Dividers are tidied up as
---shown (none first or last, nor two in a row), so a set can start with one.
---@param predicate core.command.predicate
---@param items core.contextmenu.item[] | fun(x: number, y: number): core.contextmenu.item[]?
---@param exclusive? boolean | number
---@param order? number
function ContextMenu:register(predicate, items, exclusive, order)
  predicate = command.generate_predicate(predicate)
  if type(items) ~= "function" then update_items_size(items, true) end
  if exclusive == true then exclusive = 1 end
  order = order or 0
  local pos = #self.itemset + 1
  while pos > 1 and self.itemset[pos - 1].order > order do pos = pos - 1 end
  table.insert(self.itemset, pos,
    { predicate = predicate, items = items, exclusive = exclusive or nil, order = order })
end

---Shows the context menu.
---@param x number
---@param y number
---@return boolean # If true, the context menu is shown.
function ContextMenu:show(x, y)
  self.items = nil
  local items_list = { width = 0, height = 0 }
  -- the highest priority of the exclusive sets that apply, if any
  local exclusive
  for _, items in ipairs(self.itemset) do
    if items.exclusive and (not exclusive or items.exclusive > exclusive)
      and items.predicate(x, y) then
      exclusive = items.exclusive
    end
  end
  for _, items in ipairs(self.itemset) do
    local set = items.exclusive == exclusive and items.predicate(x, y) and items.items
    if type(set) == "function" then
      set = set(x, y)
      if set then update_items_size(set) end
    end
    if set then
      items_list.width = math.max(items_list.width, set.width)
      items_list.height = items_list.height
      for _, subitems in ipairs(set) do
        -- no divider first, nor after another
        if subitems == DIVIDER and (#items_list == 0 or items_list[#items_list] == DIVIDER) then
          -- skipped
        elseif type(subitems.command) ~= "string" or command.is_valid(subitems.command) then
          for _, it in ipairs { subitems, subitems.shift } do
            if type(it.command) == "string" then
              it.disabled = not command.is_enabled(it.command)
            end
          end
          local lw, lh = get_item_size(subitems)
          items_list.height = items_list.height + lh
          table.insert(items_list, subitems)
        end
      end
    end
  end
  -- nor last
  if items_list[#items_list] == DIVIDER then
    local _, lh = get_item_size(DIVIDER)
    items_list.height = items_list.height - lh
    table.remove(items_list)
  end

  if #items_list > 0 then
    self.items = items_list
    local w, h = self.items.width, self.items.height

    -- by default the box is opened on the right and below
    x = common.clamp(x, 0, core.root_view.size.x - w - style.padding.x)
    y = common.clamp(y, 0, core.root_view.size.y - h)

    self.position.x, self.position.y = x, y
    self.show_context_menu = true
    if self.modal then core.context_menu = self end
    core.request_cursor("arrow")
    return true
  end
  return false
end

---Hides the context menu.
function ContextMenu:hide()
  local shown = self.show_context_menu
  self.show_context_menu = false
  if core.context_menu == self then core.context_menu = nil end
  self.items = nil
  self.selected = -1
  self.height = 0
  core.request_cursor(core.active_view.cursor)
  -- the menu took the mouse moves while shown
  if shown then core.root_view:recheck_pointer() end
end

---Returns an iterator that iterates over each context menu item and their dimensions.
---@return fun(): number, core.contextmenu.item, number, number, number, number
function ContextMenu:each_item()
  local x, y, w = self.position.x, self.position.y, self.items.width
  local oy = y
  return coroutine.wrap(function()
    for i, item in ipairs(self.items) do
      local _, lh = get_item_size(item)
      if y - oy > self.height then break end
      coroutine.yield(i, item, x, y, w, lh)
      y = y + lh
    end
  end)
end

---Event handler for mouse movements.
---@param px any
---@param py any
---@return boolean # true if the event is caught.
function ContextMenu:on_mouse_moved(px, py)
  if not self.show_context_menu then return false end

  self.selected = -1
  for i, item, x, y, w, h in self:each_item() do
    if px > x and px <= x + w and py > y and py <= y + h then
      -- a divider isn't an item to choose: nothing is selected over it
      if item ~= DIVIDER then self.selected = i end
      break
    end
  end
  return true
end

---Whether the point is on a divider of the shown menu.
---@param px number
---@param py number
---@return boolean
function ContextMenu:is_over_divider(px, py)
  for _, item, x, y, w, h in self:each_item() do
    if px > x and px <= x + w and py > y and py <= y + h then
      return item == DIVIDER
    end
  end
  return false
end

---Event handler for when the selection is confirmed.
---@param item core.contextmenu.item
function ContextMenu:on_selected(item)
  if type(item.command) == "string" then
    command.perform(item.command)
  else
    item.command()
  end
end

---Selects the item dir (1 or -1) from the selected one, wrapping around, past
---dividers and disabled items.
local function focus_step(self, dir)
  local n = #(self.items or {})
  local i = self.selected
  for _ = 1, n do
    i = i == -1 and (dir > 0 and 1 or n) or (i - 1 + dir) % n + 1
    local item = self.items[i]
    if item ~= DIVIDER and not item.disabled then
      self.selected = i
      return
    end
  end
end

---Selects the the previous item.
function ContextMenu:focus_previous()
  focus_step(self, -1)
end

---Selects the next item.
function ContextMenu:focus_next()
  focus_step(self, 1)
end

---Gets the currently selected item.
---@return core.contextmenu.item|nil
function ContextMenu:get_item_selected()
  return (self.items or {})[self.selected]
end

---Hides the context menu and performs the command if an item is selected.
function ContextMenu:call_selected_item()
    local selected = self:get_item_selected()
    selected = selected and current(selected)
    self:hide()
    if selected and not selected.disabled then
      self:on_selected(selected)
    end
end

---Event handler for key presses while the menu is shown, which it takes all of
---(core.on_event gives them to `core.context_menu`): up, down, return and
---escape work the menu; any other key closes it and goes no further.
---@param key string
function ContextMenu:on_key_pressed(key)
  if key == "up" then
    self:focus_previous()
  elseif key == "down" then
    self:focus_next()
  elseif key == "return" or key == "keypad enter" then
    self:call_selected_item()
  else
    self:hide()
  end
end

---Event handler for mouse press.
---@param button core.view.mousebutton
---@param px number
---@param py number
---@param clicks number
---@return boolean # true if the event is caught.
function ContextMenu:on_mouse_pressed(button, px, py, clicks)
  local caught = false

  if self.show_context_menu then
    if button == "left" then
      local selected = self:get_item_selected()
      -- a click on a divider does nothing: the menu stays open
      if not selected and self:is_over_divider(px, py) then return true end
      selected = selected and current(selected)
      if selected and not selected.disabled then
        self:on_selected(selected)
      end
    end
    self:hide()
    caught = true
  else
    if button == "right" then
      caught = self:show(px, py)
    end
  end
  return caught
end

---@type fun(self: table, k: string, dest: number, rate?: number, name?: string)
ContextMenu.move_towards = View.move_towards

---Event handler for content update.
function ContextMenu:update()
  if self.show_context_menu then
    self:move_towards("height", self.items.height, nil, "contextmenu")
  end
end

---Draws the context menu.
---
---This wraps `ContextMenu:draw_context_menu()`.
---@see core.contextmenu.draw_context_menu
function ContextMenu:draw()
  if not self.show_context_menu then return end
  if self.current_scale ~= SCALE then
    update_items_size(self.items)
    for _, set in ipairs(self.itemset) do
      if type(set.items) ~= "function" then update_items_size(set.items) end
    end
    self.current_scale = SCALE
  end
  core.root_view:defer_draw(self.draw_context_menu, self)
end

---Draws the context menu.
function ContextMenu:draw_context_menu()
  if not self.items then return end
  local bx, by, bw, bh = self.position.x, self.position.y, self.items.width, self.height
  common.draw_popup_box(bx, by, bw, bh)

  for i, item, x, y, w, h in self:each_item() do
    if item == DIVIDER then
      renderer.draw_rect(x, y + divider_padding * SCALE, w, divider_width, style.divider)
    else
      item = current(item)
      if i == self.selected and not item.disabled then
        renderer.draw_rect(x, y, w, h, style.selection)
      end

      local color = item.disabled and style.dim or item.active and style.accent or style.text
      common.draw_text(style.font, color, item.text, "left", x + style.padding.x, y, w, h)
      local right = w - style.padding.x
      if item.checked then
        local cs = check_size()
        common.draw_checkmark(x + right - cs, y + math.floor((h - cs) / 2), cs, color)
        right = right - cs - style.padding.x
      end
      if item.info then
        common.draw_text(style.font, style.dim, item.info, "right", x, y, right, h)
      end
    end
  end
end

return ContextMenu
