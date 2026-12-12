-- mod-version:3
local core = require "core"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local storage = require "core.storage"
local Doc = require "core.doc"
local DocView = require "core.docview"

---Bookmarks: lines of files to come back to, kept per project (core.storage),
---following edits (lines inserted or removed above one move it). Each keeps its
---line's text, trimmed, as of when it was set or the file last saved: where a
---file is loaded or reloaded with that text elsewhere (changed outside the
---editor: a git checkout, another editor), the bookmark goes to the nearest
---line that has it.
---
---ctrl+f2 (or a ctrl+click in the gutter, or the gutter's context menu) sets or
---removes one; f2 and shift+f2 go to the next and previous in the file,
---alt+f2 and alt+shift+f2 in the project (all files, by path). The Bookmarks
---tab in the bottom panel (bookmarks:list) lists them all.
---
---The gutter marks a bookmarked line's number with a tag in style.bookmark
---(by default a translucent blue).
local bookmarks = {}

---@class bookmarks.bookmark
---@field line integer
---@field text string the line's text, trimmed

-- absolute filename -> its bookmarks, by line (one per line)
---@type table<string, bookmarks.bookmark[]>
local files = {}
local project

---Counts changes (a view showing them is out of date when it differs).
bookmarks.version = 0

local function trim(s) return (s or ""):match("^%s*(.-)%s*$") end

local function open_doc_of(file)
  for _, doc in ipairs(core.docs) do
    if doc.abs_filename == file then return doc end
  end
end

local function save()
  local t = {}
  for file, list in pairs(files) do
    if #list > 0 then
      t[file] = {}
      for i, b in ipairs(list) do t[file][i] = { line = b.line, text = b.text } end
    end
  end
  storage.save("bookmarks", project, t)
end

local function changed()
  bookmarks.version = bookmarks.version + 1
  save()
end

-- sorted by line, one per line (the first kept)
local function tidy(list)
  table.sort(list, function(a, b) return a.line < b.line end)
  for i = #list, 2, -1 do
    if list[i].line == list[i - 1].line then table.remove(list, i) end
  end
end

-- Moves the file's bookmarks whose text is no longer on their line to the
-- nearest line that has it (none: they stay, within the doc). Whether any moved.
local function anchor(doc)
  local list = doc.abs_filename and files[doc.abs_filename]
  if not list then return false end
  local lines, moved = doc.lines, false
  for _, b in ipairs(list) do
    local line = math.max(1, math.min(b.line, #lines))
    if b.text ~= "" and trim(lines[line]) ~= b.text then
      for d = 1, #lines do
        local above, below = line - d, line + d
        if above < 1 and below > #lines then break end
        if above >= 1 and trim(lines[above]) == b.text then line = above; break end
        if below <= #lines and trim(lines[below]) == b.text then line = below; break end
      end
    end
    if line ~= b.line then b.line, moved = line, true end
  end
  if moved then tidy(list) end
  return moved
end

---Loads the project's bookmarks (if the project changed).
function bookmarks.load()
  if project == core.project_dir then return end
  project = core.project_dir
  files = {}
  bookmarks.version = bookmarks.version + 1
  local t = storage.load("bookmarks", project)
  for file, list in pairs(type(t) == "table" and t or {}) do
    if type(file) == "string" and type(list) == "table" then
      local l = {}
      for _, b in ipairs(list) do
        if type(b) == "table" and math.type(b.line) == "integer" and b.line >= 1 then
          table.insert(l, { line = b.line, text = type(b.text) == "string" and b.text or "" })
        end
      end
      tidy(l)
      if #l > 0 then files[file] = l end
    end
  end
  -- files already open may have changed since
  local moved = false
  for _, doc in ipairs(core.docs) do
    if anchor(doc) then moved = true end
  end
  if moved then save() end
end

---A file's bookmarks, by line (not to be changed).
---@param file string
---@return bookmarks.bookmark[]
function bookmarks.list(file)
  bookmarks.load()
  return files[file] or {}
end

---The files with bookmarks, sorted.
---@return string[]
function bookmarks.files()
  bookmarks.load()
  local t = {}
  for file, list in pairs(files) do
    if #list > 0 then table.insert(t, file) end
  end
  table.sort(t)
  return t
end

---Whether a line has a bookmark.
function bookmarks.has(file, line)
  for _, b in ipairs(bookmarks.list(file)) do
    if b.line == line then return true end
    if b.line > line then break end
  end
  return false
end

---Sets or removes a line's bookmark.
---@param file string
---@param line integer
---@param on boolean
function bookmarks.set(file, line, on)
  if bookmarks.has(file, line) == on then return end
  if on then
    local doc = open_doc_of(file)
    files[file] = files[file] or {}
    table.insert(files[file], { line = line, text = trim(doc and doc.lines[line]) })
    tidy(files[file])
  else
    for i, b in ipairs(files[file]) do
      if b.line == line then table.remove(files[file], i); break end
    end
    if #files[file] == 0 then files[file] = nil end
  end
  changed()
end

function bookmarks.toggle(file, line)
  bookmarks.set(file, line, not bookmarks.has(file, line))
end

---Removes a file's bookmarks, or all of them (no file).
---@param file? string
function bookmarks.clear(file)
  bookmarks.load()
  if file then files[file] = nil else files = {} end
  changed()
end

---The bookmark after (`step` 1) or before (-1) a place in the project, in
---the order of bookmarks.files() and lines, wrapping around; nil if none.
---@param step 1|-1
---@param file? string where from (nil: before the first, or after the last)
---@param line? integer
---@return string? file
---@return integer? line
function bookmarks.step(step, file, line)
  local all = {}
  for _, f in ipairs(bookmarks.files()) do
    for _, b in ipairs(files[f]) do table.insert(all, { f, b.line }) end
  end
  if #all == 0 then return end
  local function after(a) -- whether a comes after the place
    if not file then return true end
    if a[1] ~= file then return a[1] > file end
    return a[2] > line
  end
  local function before(a)
    if not file then return true end
    if a[1] ~= file then return a[1] < file end
    return a[2] < line
  end
  if step > 0 then
    for _, a in ipairs(all) do if after(a) then return a[1], a[2] end end
    return all[1][1], all[1][2]
  end
  for i = #all, 1, -1 do if before(all[i]) then return all[i][1], all[i][2] end end
  return all[#all][1], all[#all][2]
end


------------------------------ Following edits

-- Lines after an insertion of n lines move down by n; a removal moves those
-- after it up, and those in it to its first line. While a doc reloads, they
-- stay: anchor() places them after.
local function shift(doc, line1, line2, delta)
  local list = doc.abs_filename and files[doc.abs_filename]
  if not list or delta == 0 or doc.bookmarks_reloading then return end
  for _, b in ipairs(list) do
    if b.line > line2 then
      b.line = b.line + delta
    elseif delta < 0 and b.line > line1 then
      b.line = line1
    end
  end
  tidy(list)
  bookmarks.version = bookmarks.version + 1
  -- saved with the doc: until then, the file's lines are as stored
  doc.bookmarks_moved = true
end

local raw_insert, raw_remove = Doc.raw_insert, Doc.raw_remove
function Doc:raw_insert(line, col, text, ...)
  local before = #self.lines
  raw_insert(self, line, col, text, ...)
  -- text inserted at a line's start pushes it down too
  local at = col == 1 and line - 1 or line
  shift(self, at, at, #self.lines - before)
end

function Doc:raw_remove(line1, col1, line2, col2, ...)
  raw_remove(self, line1, col1, line2, col2, ...)
  shift(self, line1, line2, -(line2 - line1))
end

local doc_load = Doc.load
function Doc:load(...)
  local res = doc_load(self, ...)
  if self.abs_filename then
    bookmarks.load()
    if anchor(self) then changed() end
  end
  return res
end

local doc_reload = Doc.reload
function Doc:reload(...)
  bookmarks.load()
  self.bookmarks_reloading = true
  local ok, res = pcall(doc_reload, self, ...)
  self.bookmarks_reloading = nil
  if not ok then error(res, 0) end
  if anchor(self) then changed() end
  return res
end

-- saved: the bookmarks' lines and texts are the file's now (and a file saved
-- under another name takes its bookmarks along)
local doc_save = Doc.save
function Doc:save(...)
  local old = self.abs_filename
  local res = doc_save(self, ...)
  local file = self.abs_filename
  if not file then return res end
  bookmarks.load()
  local any = self.bookmarks_moved
  self.bookmarks_moved = nil
  if old and old ~= file and files[old] then
    files[file], files[old], any = files[old], nil, true
  end
  for _, b in ipairs(files[file] or {}) do
    local text = trim(self.lines[b.line])
    if text ~= b.text then b.text, any = text, true end
  end
  if any then changed() end
  return res
end


------------------------------ The gutter

local default_color = { 70, 130, 230, 110 }
local function marker_color() return style.bookmark or default_color end

---Draws a bookmark's tag, a rectangle pointing right, filling x, y, w, h.
function bookmarks.draw_marker(x, y, w, h, color)
  local tip = math.floor(h * 0.3)
  renderer.draw_path({
    "M", x, y, "L", x + w - tip, y, "L", x + w, y + h / 2,
    "L", x + w - tip, y + h, "L", x, y + h, "Z",
  }, color or marker_color())
end

-- behind the line number: draw_line_gutter's width ends with the numbers'
-- column, whatever columns other add-ons put before it
local draw_line_gutter = DocView.draw_line_gutter
function DocView:draw_line_gutter(line, x, y, width)
  local file = self.doc.abs_filename
  if file and bookmarks.has(file, line) then
    local lh = self:get_line_height()
    local font = self:get_font()
    local right = x + style.padding.x + width
    local w = font:get_width(tostring(#self.doc.lines)) + style.padding.x * 0.75
    local inset = math.floor(lh * 0.08)
    bookmarks.draw_marker(right - w + style.padding.x * 0.25, y + inset,
      w + math.floor((lh - 2 * inset) * 0.3), lh - 2 * inset)
  end
  return draw_line_gutter(self, line, x, y, width)
end

-- on the tag, the number stands out
local get_line_number_color = DocView.get_line_number_color
function DocView:get_line_number_color(line)
  local file = self.doc.abs_filename
  if file and bookmarks.has(file, line) then return style.text end
  return get_line_number_color(self, line)
end

-- a ctrl+click in the gutter sets or removes the line's
local on_mouse_pressed = DocView.on_mouse_pressed
function DocView:on_mouse_pressed(button, x, y, clicks)
  if button == "left" and self.hovering_gutter and keymap.modkeys["ctrl"]
    and self.doc.abs_filename then
    bookmarks.toggle(self.doc.abs_filename, (self:resolve_screen_position(x, y)))
    return true
  end
  return on_mouse_pressed(self, button, x, y, clicks)
end


------------------------------ Commands

local function go_to(file, line)
  local dv = core.active_view
  if not (dv:extends(DocView) and dv.doc.abs_filename == file) then
    if not system.get_file_info(file) then
      core.warn("Bookmarked file not found: %s", file)
      return
    end
    dv = core.root_view:open_doc(core.open_doc(file))
  end
  dv.doc:set_selection(line, 1)
  dv:scroll_to_line(line, true)
end

-- the next or previous in the doc, wrapping around
local function step_in_doc(dv, step)
  local list = bookmarks.list(dv.doc.abs_filename)
  if #list == 0 then return end
  local line = dv.doc:get_selection()
  local to = step > 0 and list[1] or list[#list]
  for i = step > 0 and 1 or #list, step > 0 and #list or 1, step do
    if step > 0 and list[i].line > line or step < 0 and list[i].line < line then
      to = list[i]
      break
    end
  end
  go_to(dv.doc.abs_filename, to.line)
end

local function step_in_project(step)
  local dv = core.active_view
  local file, line
  if dv:extends(DocView) and dv.doc.abs_filename then
    file, line = dv.doc.abs_filename, (dv.doc:get_selection())
  end
  local f, l = bookmarks.step(step, file, line)
  if f then go_to(f, l) end
end

local function view() return require "plugins.bookmarks.view" end

command.add(function()
  local dv = core.active_view
  return dv:extends(DocView) and dv.doc.abs_filename ~= nil, dv
end, {
  -- on each caret's line: all set, unless they all are
  ["bookmarks:toggle"] = function(dv)
    local file, lines, all = dv.doc.abs_filename, {}, true
    for _, line in dv.doc:get_selections() do
      table.insert(lines, line)
      all = all and bookmarks.has(file, line)
    end
    for _, line in ipairs(lines) do bookmarks.set(file, line, not all) end
  end,
  ["bookmarks:next"] = function(dv) step_in_doc(dv, 1) end,
  ["bookmarks:previous"] = function(dv) step_in_doc(dv, -1) end,
  ["bookmarks:clear-file"] = function(dv) bookmarks.clear(dv.doc.abs_filename) end,
})

command.add(nil, {
  ["bookmarks:next-in-project"] = function() step_in_project(1) end,
  ["bookmarks:previous-in-project"] = function() step_in_project(-1) end,
  ["bookmarks:clear-all"] = function() bookmarks.clear() end,
  ["bookmarks:list"] = function() view().show(true) end,
})

keymap.add {
  ["ctrl+f2"] = "bookmarks:toggle",
  ["f2"] = "bookmarks:next",
  ["shift+f2"] = "bookmarks:previous",
  ["alt+f2"] = "bookmarks:next-in-project",
  ["alt+shift+f2"] = "bookmarks:previous-in-project",
}

-- in the gutter's context menu: the line right-clicked
local menu_found, menu = pcall(require, "plugins.contextmenu")
if menu_found then
  menu:register(function(x, y)
    return menu.in_gutter(x, y) and menu.gutter_line ~= nil
      and core.active_view:extends(DocView) and core.active_view.doc.abs_filename ~= nil
  end, function()
    local file, line = core.active_view.doc.abs_filename, menu.gutter_line
    local has = bookmarks.has(file, line)
    return {
      menu.DIVIDER,
      { text = has and "Remove Bookmark" or "Add Bookmark",
        command = function() bookmarks.set(file, line, not has) end },
    }
  end, menu.GUTTER)
end

return bookmarks
