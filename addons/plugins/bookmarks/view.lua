local core = require "core"
local common = require "core.common"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local View = require "core.view"
local panel = require "core.panel"
local ResultsList = require "core.resultslist"
local bookmarks = require "plugins.bookmarks"

---All bookmarks, by file and line, with the line's code (the open doc's, else as
---it was when last saved): selecting one shows its line, Delete removes it; a
---right-click has that too, and removing a file's or all of them. A tab in the
---bottom panel (one: bookmarks:list shows it), restored with the workspace.
---@class bookmarks.view : core.view
local BookmarksView = View:extend()

function BookmarksView:new()
  BookmarksView.super.new(self)
  self.scrollable = true
  -- { file, line, text }, in order
  self.items = {}
  self.version = nil
  self.selected_idx = nil
  self.hovered_row = nil
  self.max_h_scroll = 0
end

local instance

---The view (made if there's none).
function BookmarksView.get()
  instance = instance or BookmarksView()
  return instance
end

---Shows the view, in the bottom panel unless it's elsewhere.
---@param focus? boolean
function BookmarksView.show(focus)
  panel.show(BookmarksView.get(), { focus = focus })
end

function BookmarksView:get_name()
  self:update_items()
  return #self.items > 0 and ("Bookmarks: " .. #self.items) or "Bookmarks"
end

function BookmarksView:get_workspace_state() return {} end
function BookmarksView:from_workspace_state() return BookmarksView.get() end

function BookmarksView:get_line_height()
  return style.padding.y + math.max(style.font:get_height(), style.code_font:get_height())
end

function BookmarksView:update_items()
  bookmarks.load()
  if self.version == bookmarks.version then return end
  self.version = bookmarks.version
  local selected_idx = self.selected_idx
  local selected = self.items[selected_idx or 0]
  self.items = {}
  self.selected_idx = nil
  for _, file in ipairs(bookmarks.files()) do
    for _, b in ipairs(bookmarks.list(file)) do
      table.insert(self.items, { file = file, line = b.line, text = b.text })
      if selected and selected.file == file and selected.line == b.line then self.selected_idx = #self.items end
    end
  end
  -- removed: the one after it, or the last
  if selected and not self.selected_idx and #self.items > 0 then
    self.selected_idx = math.min(#self.items, selected_idx)
  end
  core.redraw = true
end

-- the code on a bookmark's line: the open doc's, else the text it keeps
local function get_code(item)
  for _, doc in ipairs(core.docs) do
    if doc.abs_filename == item.file then
      return (doc.lines[item.line] or ""):match("^%s*(.-)%s*$")
    end
  end
  return item.text
end

function BookmarksView:get_scrollable_size()
  self:update_items()
  return math.max(#self.items, 1) * self:get_line_height() + style.padding.y
end

function BookmarksView:get_h_scrollable_size() return self.max_h_scroll end

-- ResultsList's interface
function BookmarksView:get_result_count() self:update_items() return #self.items end
function BookmarksView:get_selected_index() return self.selected_idx end
function BookmarksView:get_page_size() return math.max(1, math.floor(self.size.y / self:get_line_height()) - 1) end

function BookmarksView:get_result_location(idx)
  local item = self.items[idx]
  if item then return item.file, item.line, 1 end
end

function BookmarksView:set_selected_index(idx)
  self.selected_idx = idx
  local h = self:get_line_height()
  self.scroll.to.y = math.min(self.scroll.to.y, h * (idx - 1))
  self.scroll.to.y = math.max(self.scroll.to.y, h * idx + style.padding.y - self.size.y)
end

function BookmarksView:row_at(x, y)
  if not self:overlaps_point(x, y) then return nil end
  local _, oy = self:get_content_offset()
  local idx = math.floor((y - oy) / self:get_line_height()) + 1
  return self.items[idx] and idx or nil
end

function BookmarksView:on_mouse_moved(x, y, ...)
  if BookmarksView.super.on_mouse_moved(self, x, y, ...) then
    self.hovered_row = nil
    return true
  end
  self.hovered_row = self:row_at(x, y)
end

function BookmarksView:on_mouse_left()
  BookmarksView.super.on_mouse_left(self)
  self.hovered_row = nil
end

function BookmarksView:on_mouse_pressed(button, x, y, clicks)
  if BookmarksView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  local idx = self:row_at(x, y)
  if button ~= "left" or not idx then return end
  self:click_result(idx, clicks)
  return true
end

local function display_path(file)
  if common.path_belongs_to(file, core.project_dir) then
    return common.relative_path(core.project_dir, file)
  end
  return common.home_encode(file)
end

function BookmarksView:draw_item(item, x, y, h, selected)
  -- the gutter's tag
  local th = math.floor(style.code_font:get_height() * 0.8)
  bookmarks.draw_marker(x, y + (h - th) / 2, math.floor(th * 1.1), th)
  x = x + math.floor(th * 1.1) + style.padding.x
  x = common.draw_text(style.font, style.text, display_path(item.file) .. ":" .. item.line, "left", x, y, 0, h)
  local code = get_code(item)
  if #code > 200 then code = code:sub(1, 200) .. "…" end
  return common.draw_text(style.code_font, selected and style.text or style.dim, "  " .. code, "left", x, y, 0, h)
end

function BookmarksView:draw()
  self:draw_background(style.background)
  self:update_items()
  local h = self:get_line_height()
  local ox, oy = self:get_content_offset()
  local _, _, w = self:get_content_bounds()
  core.push_clip_rect(self.position.x, self.position.y, self.size.x, self.size.y)
  if #self.items == 0 then
    common.draw_text(style.font, style.dim, "No bookmarks: ctrl+f2, or a ctrl+click in the gutter, sets one",
      "left", ox + style.padding.x, oy, 0, h)
  end
  for i, item in ipairs(self.items) do
    local y = oy + (i - 1) * h
    if y + h >= self.position.y and y < self.position.y + self.size.y then
      if i == self.selected_idx then
        renderer.draw_rect(ox, y, w, h, style.selection)
      elseif i == self.hovered_row then
        renderer.draw_rect(ox, y, w, h, style.line_highlight)
      end
      local x = self:draw_item(item, ox + style.padding.x, y, h, i == self.selected_idx)
      self.max_h_scroll = math.max(self.max_h_scroll, x + style.padding.x - self.position.x + self.scroll.x)
    end
  end
  core.pop_clip_rect()
  self:draw_scrollbar()
end

ResultsList.add_to(BookmarksView, "bookmarks-list")

command.add(function()
  local view = core.active_view
  return view:is(BookmarksView) and view.items[view.selected_idx or 0] ~= nil, view
end, {
  ["bookmarks-list:remove"] = function(view)
    local item = view.items[view.selected_idx]
    bookmarks.set(item.file, item.line, false)
  end,
})

keymap.add {
  ["delete"] = "bookmarks-list:remove",
}

-- a right-click: on a row, it's selected, with removing it or its file's;
-- then (anywhere in the view) removing all
local menu_found, menu = pcall(require, "plugins.contextmenu")
if menu_found then
  menu:register(function()
    local view = core.active_view
    local mouse = core.root_view.mouse
    return view:is(BookmarksView) and #view.items > 0 and view:overlaps_point(mouse.x, mouse.y)
      and not view:scrollbar_overlaps_point(mouse.x, mouse.y)
  end, function()
    local view = core.active_view
    local items = {}
    local item = view.items[view.hovered_row or 0]
    if item then
      view.selected_idx = view.hovered_row
      table.insert(items, { text = "Remove Bookmark", command = "bookmarks-list:remove" })
      table.insert(items, { text = "Remove File's Bookmarks",
        command = function() bookmarks.clear(item.file) end })
      table.insert(items, menu.DIVIDER)
    end
    table.insert(items, { text = "Remove All Bookmarks", command = "bookmarks:clear-all" })
    return items
  end)
end

return BookmarksView
