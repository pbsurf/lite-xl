-- mod-version:3
-- Binary files open in a read-only hex view: offsets, 16 bytes a row in hex,
-- and the same bytes as ASCII. A file is binary when its first bytes
-- (config.plugins.hexview.detect_bytes) have a NUL; its Doc then reads it as
-- no text (doc.binary, Doc:read_file) and can't be saved, and
-- core.get_doc_view_class gives a HexView for it wherever a doc is opened.
-- hexview:open-as-hex shows any file's bytes, and hexview:open-as-text opens
-- a binary file for editing as text (doc.force_text; config.text_files for
-- files always opened so), saved byte for byte. The view reads the file in
-- chunks as it draws them, so a file of any size opens at once. Rows are as
-- many bytes as fit (a power of two), and search_ui searches the bytes, as
-- text or as hex (get_search_doc).
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local Doc = require "core.doc"
local DocView = require "core.docview"
local View = require "core.view"
local StatusView = require "core.statusview"
local RootView = require "core.rootview"
local ContextMenu = require "core.contextmenu"

config.plugins.hexview = common.merge({
  -- how many bytes from the start of a file are checked for a NUL byte
  detect_bytes = 8000,
  -- bytes per row: "auto" for as many as fit (8, 16 or 32), or a number
  bytes_per_row = "auto",
  -- files up to this size can be searched (search_ui reads them whole)
  search_max_size = 64 * 1024 * 1024,
  -- files opened as text though their first bytes have a NUL (UTF-16 text,
  -- logs with stray NULs): Lua patterns matched against the absolute path,
  -- e.g. { "%.log$" }
  text_files = {},
  -- opening a binary file larger than this as text asks first: a few long
  -- lines are slow to edit
  text_max_size = 5 * 1024 * 1024,
}, config.plugins.hexview)

local CHUNK = 64 * 1024 -- bytes read from the file at once
local MAX_CHUNKS = 16   -- chunks kept in memory per view
local GROUP = 8         -- bytes between the wider gaps in the hex column

local HEX, ASCII = {}, {}
for b = 0, 255 do
  HEX[b] = string.format("%02X", b)
  ASCII[b] = (b >= 0x20 and b < 0x7f) and string.char(b) or "."
end


local function is_binary_file(filename)
  local fp = io.open(filename, "rb")
  if not fp then return false end
  local head = fp:read(config.plugins.hexview.detect_bytes) or ""
  fp:close()
  return head:find("\0", 1, true) ~= nil
end


local function is_text_file(path)
  for _, pattern in ipairs(config.plugins.hexview.text_files) do
    if path:find(pattern) then return true end
  end
  return false
end


-- A binary file reads as no text, unless it's opened as text (force_text,
-- text_files): then core keeps its bytes as read (a "\r" of mixed line endings
-- in its line), and no final newline is added or whitespace trimmed (the
-- trimwhitespace plugin) when it's saved. Docs count
-- their reads and saves (file_version), for views of their file's bytes to
-- read it again.
local doc_read_file = Doc.read_file
function Doc:read_file(filename)
  self.file_version = (self.file_version or 0) + 1
  local path = self.abs_filename or filename
  local binary = is_binary_file(path)
  self.binary = binary and not self.force_text and not is_text_file(path) or nil
  if self.binary then
    core.redraw = true
    return { "\n" }, false
  end
  if binary then
    self.insert_final_newline, self.disable_trim_whitespace = false, true
    self.hexview_as_text = true
  elseif self.hexview_as_text then -- no longer binary: as other files again
    self.insert_final_newline, self.disable_trim_whitespace = nil, nil
    self.hexview_as_text = nil
  end
  return doc_read_file(self, filename)
end

local doc_save = Doc.save
function Doc:save(...)
  if self.binary then
    error(string.format("%s is a binary file, open read-only", self.filename or "file"))
  end
  local res = doc_save(self, ...)
  self.file_version = (self.file_version or 0) + 1
  return res
end


---@class plugins.hexview : core.view
local HexView = View:extend()
HexView.context = "session"
HexView.hex_search = true -- for search_ui

function HexView:__tostring() return "HexView" end

---@param doc core.doc a binary doc, or any doc with a file: its saved bytes
function HexView:new(doc)
  HexView.super.new(self)
  self.doc = doc
  self.cursor = "ibeam"
  self.scrollable = true
  self.anchor, self.caret = 0, 0 -- byte offsets from 0; the selection is both and all between
  self.row_bytes = 16 -- set from the width as the view updates
  self:read_file()
end

function HexView:read_file()
  local info = self.doc.abs_filename and system.get_file_info(self.doc.abs_filename)
  self.file_size = info and info.size or 0
  self.chunks, self.nchunks = {}, 0
  self.search_doc = nil
  self.file_version = self.doc.file_version
  self.anchor = math.min(self.anchor, math.max(0, self.file_size - 1))
  self.caret = math.min(self.caret, math.max(0, self.file_size - 1))
end

function HexView:get_chunk(index)
  local chunk = self.chunks[index]
  if not chunk then
    if self.nchunks >= MAX_CHUNKS then self.chunks, self.nchunks = {}, 0 end
    local fp = io.open(self.doc.abs_filename, "rb")
    chunk = ""
    if fp then
      fp:seek("set", index * CHUNK)
      chunk = fp:read(CHUNK) or ""
      fp:close()
    end
    self.chunks[index], self.nchunks = chunk, self.nchunks + 1
  end
  return chunk
end

-- the bytes from offset `from` to `to` (both included, from 0)
function HexView:get_bytes(from, to)
  to = math.min(to, self.file_size - 1)
  local parts = {}
  for index = from // CHUNK, to // CHUNK do
    local base = index * CHUNK
    parts[#parts + 1] = self:get_chunk(index):sub(math.max(from, base) - base + 1, math.min(to, base + CHUNK - 1) - base + 1)
  end
  return table.concat(parts)
end

-- the bytes of a row (rows from 0)
function HexView:get_row(row)
  return self:get_bytes(row * self.row_bytes, row * self.row_bytes + self.row_bytes - 1)
end

function HexView:get_byte(offset)
  return self:get_chunk(offset // CHUNK):byte(offset % CHUNK + 1)
end

function HexView:get_selection()
  return math.min(self.anchor, self.caret), math.max(self.anchor, self.caret)
end

-- a text file's (hexview:open-as-hex) apart from its doc's view
function HexView:get_name()
  return DocView.get_name(self) .. (self.doc.binary and "" or " (hex)")
end
function HexView:get_filename() return common.home_encode(self.doc.abs_filename or self:get_name()) end
function HexView:get_icon(hovered) return DocView.get_icon(self, hovered) end

function HexView:get_tab_tooltip_info()
  return { self.doc.binary and "binary" or "hex view", common.format_size(self.file_size), "read-only" }
end



---------------------------------------------------------------------- layout

function HexView:get_font() return style.code_font end

function HexView:get_line_height()
  return math.floor(self:get_font():get_height() * config.line_height)
end

-- x of byte i of a row (from 0) in the hex column, from its left, in
-- characters: two digits and a space each, and a space more between groups
local function hex_col(i)
  return i * 3 + i // GROUP
end

-- x of the offset column, the hex column and the ASCII column from the left of
-- the content, a character's width, and the offsets' digits; for n bytes a
-- row (default the view's)
function HexView:get_columns(n)
  n = n or self.row_bytes
  local cw = self:get_font():get_width("0")
  local digits = math.max(8, #string.format("%X", math.max(0, self.file_size - 1)))
  local x_offset = style.padding.x
  local x_hex = x_offset + (digits + 2) * cw
  local x_ascii = x_hex + (hex_col(n) + 1) * cw
  return x_offset, x_hex, x_ascii, cw, digits
end

-- the bytes per row that fit the view's width, from 8 to 32 (powers of two:
-- offsets stay round), or as configured
function HexView:fit_row_bytes()
  local fixed = tonumber(config.plugins.hexview.bytes_per_row)
  if fixed then return math.max(1, math.floor(fixed)) end
  local n = 32
  while n > 8 do
    local _, _, x_ascii, cw = self:get_columns(n)
    if x_ascii + (n + 1) * cw + style.padding.x <= self.size.x then break end
    n = n // 2
  end
  return n
end

function HexView:get_row_count()
  return (self.file_size + self.row_bytes - 1) // self.row_bytes
end

function HexView:get_scrollable_size()
  return self:get_row_count() * self:get_line_height() + style.padding.y * 2
end

function HexView:get_h_scrollable_size()
  local _, _, x_ascii, cw = self:get_columns()
  return x_ascii + self.row_bytes * cw + style.padding.x
end

-- the byte at a point on the screen (nearest in its row)
function HexView:offset_at(x, y)
  local ox, oy = self:get_content_offset()
  local _, x_hex, x_ascii, cw = self:get_columns()
  local row = common.clamp(math.floor((y - oy - style.padding.y) / self:get_line_height()),
    0, math.max(0, self:get_row_count() - 1))
  local n, i = self.row_bytes, nil
  x = x - ox
  if x >= x_ascii - cw then
    i = math.floor((x - x_ascii) / cw)
  else
    local col = math.floor((x - x_hex) / cw)
    local group_cols = hex_col(GROUP)
    i = col // group_cols * GROUP + math.min(GROUP - 1, col % group_cols // 3)
  end
  i = common.clamp(i, 0, n - 1)
  return common.clamp(row * n + i, 0, math.max(0, self.file_size - 1))
end

function HexView:scroll_to_offset(offset)
  local lh = self:get_line_height()
  local y = style.padding.y + (offset // self.row_bytes) * lh
  if y - style.padding.y < self.scroll.to.y then
    self.scroll.to.y = y - style.padding.y
  elseif y + lh + style.padding.y > self.scroll.to.y + self.size.y then
    self.scroll.to.y = y + lh + style.padding.y - self.size.y
  end
end

function HexView:set_caret(offset, extend)
  self.caret = common.clamp(offset, 0, math.max(0, self.file_size - 1))
  if not extend then self.anchor = self.caret end
  self:scroll_to_offset(self.caret)
  core.redraw = true
end


----------------------------------------------------------------------- input

function HexView:on_mouse_pressed(button, x, y, clicks)
  if HexView.super.on_mouse_pressed(self, button, x, y, clicks) then return true end
  if button ~= "left" or self.file_size == 0 then return end
  local offset = self:offset_at(x, y)
  if clicks >= 2 then
    -- a double click selects the row
    self.anchor = offset - offset % self.row_bytes
    self.caret = math.min(self.anchor + self.row_bytes - 1, self.file_size - 1)
  else
    self:set_caret(offset, keymap.modkeys["shift"])
  end
  self.selecting = true
  core.redraw = true
  return true
end

function HexView:on_mouse_moved(x, y, ...)
  if HexView.super.on_mouse_moved(self, x, y, ...) then return true end
  if self.selecting then self:set_caret(self:offset_at(x, y), true) end
end

function HexView:on_mouse_released(...)
  HexView.super.on_mouse_released(self, ...)
  self.selecting = nil
end

function HexView:update()
  if self.doc.file_version ~= self.file_version then self:read_file() end
  -- a new width: the byte at the top stays there
  local n = self:fit_row_bytes()
  if n ~= self.row_bytes then
    local lh = self:get_line_height()
    local function top_byte(y) return (y - style.padding.y) / lh * self.row_bytes end
    local top, top_to = top_byte(self.scroll.y), top_byte(self.scroll.to.y)
    self.row_bytes = n
    self.scroll.y = math.floor(top / n) * lh + style.padding.y
    self.scroll.to.y = math.floor(top_to / n) * lh + style.padding.y
    if self.scroll.y < style.padding.y then self.scroll.y, self.scroll.to.y = 0, 0 end
  end
  HexView.super.update(self)
end


------------------------------------------------------------------------ draw

function HexView:draw()
  self:draw_background(style.background)
  local font = self:get_font()
  local lh = self:get_line_height()
  local ty = (lh - font:get_height()) / 2
  local ox, oy = self:get_content_offset()
  local x_offset, x_hex, x_ascii, cw, digits = self:get_columns()
  local offset_format = "%0" .. digits .. "X"
  local rows = self:get_row_count()
  local first = math.max(0, math.floor((self.scroll.y - style.padding.y) / lh))
  local last = math.min(rows - 1, math.floor((self.scroll.y + self.size.y - style.padding.y) / lh))
  local sel1, sel2 = self:get_selection()
  local n = self.row_bytes
  local caret_row = self.caret // n
  local matches = self:get_search_matches(first * n, (last + 1) * n - 1)

  core.push_clip_rect(self.position.x, self.position.y, self.size.x, self.size.y)
  for row = first, last do
    local y = oy + style.padding.y + row * lh
    local bytes = self:get_row(row)
    local row_start = row * n
    if row == caret_row then
      renderer.draw_rect(self.position.x, y, self.size.x, lh, style.line_highlight)
    end
    -- a range of bytes (from 0, both included) marked in both columns
    local function mark(s, e, color)
      s, e = math.max(s, row_start), math.min(e, row_start + #bytes - 1)
      if s > e then return end
      local i1, i2 = s - row_start, e - row_start
      renderer.draw_rect(ox + x_hex + hex_col(i1) * cw, y, (hex_col(i2) - hex_col(i1) + 2) * cw, lh, color)
      renderer.draw_rect(ox + x_ascii + i1 * cw, y, (i2 - i1 + 1) * cw, lh, color)
    end
    if matches then
      for _, m in ipairs(matches) do mark(m[1], m[2], matches.color) end
    end
    if self.file_size > 0 then mark(sel1, sel2, style.selection) end
    renderer.draw_text(font, string.format(offset_format, row_start), ox + x_offset, y + ty,
      row == caret_row and style.line_number2 or style.line_number)
    for i = 1, #bytes do
      local b = bytes:byte(i)
      local color = b == 0 and style.dim or style.text
      renderer.draw_text(font, HEX[b], ox + x_hex + hex_col(i - 1) * cw, y + ty, color)
      renderer.draw_text(font, ASCII[b], ox + x_ascii + (i - 1) * cw, y + ty,
        ASCII[b] == "." and b ~= 0x2e and style.dim or style.text)
    end
    -- the caret: before its byte, in both columns
    if row == caret_row and self.file_size > 0 then
      local i = self.caret - row_start
      local w = style.caret_width
      renderer.draw_rect(ox + x_hex + hex_col(i) * cw, y, w, lh, style.caret)
      renderer.draw_rect(ox + x_ascii + i * cw, y, w, lh, style.caret)
    end
  end
  core.pop_clip_rect()
  self:draw_scrollbar()
end


---------------------------------------------------------------------- search

-- For search_ui: the file as a doc of one line, its bytes and a "\n" (which
-- core.doc.search needs after a match at the end), so matches may span rows;
-- columns are offsets + 1. Read only; the view offers search_ui's Hex option
-- (hex_search).
-- The selection is the view's: a search's (set_selection) as it was set while
-- the view's is unchanged, since a range of bytes (both ends included) has
-- no empty selection, which the start of a search needs.
local SearchDoc = {}
SearchDoc.__index = SearchDoc
SearchDoc.read_only = true

function SearchDoc:sanitize_position(line, col)
  return 1, common.clamp(col, 1, #self.lines[1])
end

function SearchDoc:get_text(_, col1, _, col2)
  if col1 > col2 then col1, col2 = col2, col1 end
  return self.lines[1]:sub(col1, col2 - 1)
end

function SearchDoc:get_selection()
  local hv, set = self.view, self.set
  if set and set.anchor == hv.anchor and set.caret == hv.caret then
    return 1, set[1], 1, set[2]
  end
  if hv.anchor == hv.caret then return 1, hv.caret + 1, 1, hv.caret + 1 end
  if hv.caret > hv.anchor then return 1, hv.caret + 2, 1, hv.anchor + 1 end
  return 1, hv.caret + 1, 1, hv.anchor + 2
end

-- col1: the caret, col2 (exclusive at whichever end) the anchor
function SearchDoc:set_selection(_, col1, _, col2)
  local hv = self.view
  col2 = col2 or col1
  if col1 == col2 then
    hv.anchor, hv.caret = col1 - 1, col1 - 1
  elseif col1 > col2 then
    hv.anchor, hv.caret = col2 - 1, col1 - 2
  else
    hv.anchor, hv.caret = col2 - 2, col1 - 1
  end
  local max = math.max(0, hv.file_size - 1)
  hv.anchor, hv.caret = common.clamp(hv.anchor, 0, max), common.clamp(hv.caret, 0, max)
  self.set = { col1, col2, anchor = hv.anchor, caret = hv.caret }
  hv:scroll_to_offset(hv.caret)
  core.redraw = true
end

function HexView:get_search_doc()
  if not self.search_doc then
    local text = ""
    if self.file_size > config.plugins.hexview.search_max_size then
      core.warn("%s is too large to search (over %s)", self:get_name(),
        common.format_size(config.plugins.hexview.search_max_size))
    else
      local fp = io.open(self.doc.abs_filename, "rb")
      if fp then text = fp:read("a") or "" fp:close() end
    end
    self.search_doc = setmetatable({ view = self, lines = { text .. "\n" } }, SearchDoc)
  end
  return self.search_doc
end

-- search_ui moves to a match by its selection, which scrolls already
function HexView:scroll_to_line() end

-- search_ui's matches (Highlight All) among the bytes from offset `from` to
-- `to`, as { s, e } (from 0, both included), and their color in .color
function HexView:get_search_matches(from, to)
  local search_ui = package.loaded["plugins.search_ui"]
  if not (search_ui and search_ui.highlight_matcher) or self.file_size == 0 then return end
  local match, color = search_ui.highlight_matcher(self)
  if not match then return end
  -- with bytes around them, for matches crossing their edges
  local margin = 256
  local first = math.max(0, from - margin)
  local matches = { color = color }
  for _, m in ipairs(match(self:get_bytes(first, to + margin))) do
    local s, e = first + m[1] - 1, first + m[2] - 2
    if e >= from and s <= to then matches[#matches + 1] = { s, e } end
  end
  return matches
end


-------------------------------------------------------------- workspace, hook

function HexView:get_workspace_state()
  if not self.doc.abs_filename then return end
  return { filename = self.doc.abs_filename, caret = self.caret, anchor = self.anchor }
end

function HexView.from_workspace_state(_, state)
  local ok, doc = pcall(core.open_doc, state.filename)
  if not ok then return end
  local view = HexView(doc)
  view.anchor = math.min(state.anchor or 0, math.max(0, view.file_size - 1))
  view.caret = math.min(state.caret or 0, math.max(0, view.file_size - 1))
  return view
end

local get_doc_view_class = core.get_doc_view_class
function core.get_doc_view_class(doc)
  if doc.binary then return HexView end
  return get_doc_view_class(doc)
end


-------------------------------------------------------------------- commands

local function move(f)
  return function(hv) hv:set_caret(f(hv), false) end
end
local function extend(f)
  return function(hv) hv:set_caret(f(hv), true) end
end
local function page(hv)
  return math.max(1, math.floor(hv.size.y / hv:get_line_height()) - 1) * hv.row_bytes
end
local motions = {
  ["previous-byte"] = function(hv) return hv.caret - 1 end,
  ["next-byte"] = function(hv) return hv.caret + 1 end,
  ["previous-row"] = function(hv) return hv.caret - hv.row_bytes end,
  ["next-row"] = function(hv) return hv.caret + hv.row_bytes end,
  ["previous-page"] = function(hv) return hv.caret - page(hv) end,
  ["next-page"] = function(hv) return hv.caret + page(hv) end,
  ["start-of-row"] = function(hv) return hv.caret - hv.caret % hv.row_bytes end,
  ["end-of-row"] = function(hv) return hv.caret - hv.caret % hv.row_bytes + hv.row_bytes - 1 end,
  ["start-of-file"] = function() return 0 end,
  ["end-of-file"] = function(hv) return hv.file_size - 1 end,
}

local commands = {}
for name, f in pairs(motions) do
  commands["hexview:move-to-" .. name] = move(f)
  commands["hexview:select-to-" .. name] = extend(f)
end

commands["hexview:select-all"] = function(hv)
  hv.anchor = 0
  hv.caret = math.max(0, hv.file_size - 1)
  core.redraw = true
end

commands["hexview:copy"] = function(hv)
  if hv.file_size == 0 then return end
  local s, e = hv:get_selection()
  local bytes = hv:get_bytes(s, e)
  system.set_clipboard((bytes:gsub(".", function(c) return HEX[c:byte()] .. " " end):sub(1, -2)))
end

commands["hexview:copy-as-text"] = function(hv)
  if hv.file_size == 0 then return end
  system.set_clipboard(hv:get_bytes(hv:get_selection()))
end

commands["hexview:go-to-offset"] = function(hv)
  core.command_view:enter("Go to offset (decimal, or hex as 0x…)", {
    submit = function(text)
      local n = tonumber(text)
      if not n then core.error("Invalid offset: %s", text) return end
      core.set_active_view(hv)
      hv:set_caret(math.floor(n), false)
    end,
  })
end

command.add(HexView, commands)

-- Replaces each view of doc of class `from` (exactly: not a CommandView for
-- DocView) with a `to` of it, in its place; whether there was one
local function replace_views(doc, from, to)
  local root = core.root_view.root_node
  local replaced = false
  for _, view in ipairs(root:get_children()) do
    if view.doc == doc and getmetatable(view) == from then
      local node = root:get_node_for_view(view)
      local active = node.active_view
      local new = to(doc)
      node:add_view(new, node:get_view_idx(view))
      node:remove_view(root, view)
      node:set_active_view(active == view and new or active)
      if core.active_view == view then core.set_active_view(new) end
      replaced = true
    end
  end
  return replaced
end

---Opens a binary doc for editing as text, in place of its hex views; asks
---first if it's larger than text_max_size.
---@param doc core.doc
local function open_as_text(doc)
  if not doc.binary then core.root_view:open_doc(doc) return end
  local function open()
    doc.force_text = true
    doc:load(doc.abs_filename)
    if not replace_views(doc, HexView, DocView) then core.root_view:open_doc(doc) end
  end
  local info = system.get_file_info(doc.abs_filename)
  local size = info and info.size or 0
  if size <= config.plugins.hexview.text_max_size then open() return end
  core.nag_view:show("Open as Text", string.format(
    "%s is %s of binary data: as text, its few long lines may be slow to edit. Open it as text?",
    doc:get_name(), common.format_size(size)), {
    { text = "Open as Text", default_yes = true },
    { text = "Cancel", default_no = true },
  }, function(item)
    if item.text == "Open as Text" then open() end
  end)
end

---Shows a doc's file as hex: a binary file opened as text goes back to hex
---views in place of its text ones (once saved); a text file's opens beside
---`view` (its doc's view, if given), or in the active split.
---@param doc core.doc
---@param view? core.view
local function open_as_hex(doc, view)
  if doc.force_text then
    if doc:is_dirty() then
      core.warn("%s has unsaved changes: save them before opening it as hex", doc:get_name())
      return
    end
    doc.force_text = nil
    doc:load(doc.abs_filename)
    if doc.binary then
      if not replace_views(doc, DocView, HexView) then core.root_view:open_doc(doc) end
      return
    end
  end
  local node = view and core.root_view.root_node:get_node_for_view(view)
    or core.root_view:get_active_node_default()
  for _, v in ipairs(node.views) do
    if v:is(HexView) and v.doc == doc then node:set_active_view(v) return end
  end
  local idx = view and node:get_view_idx(view)
  node:add_view(HexView(doc), idx and idx + 1)
end

command.add(function()
  local view = core.active_view
  return view:is(HexView) and view.doc.binary == true, view
end, {
  ["hexview:open-as-text"] = function(hv) open_as_text(hv.doc) end,
})

command.add(function()
  local view = core.active_view
  return view:is(DocView) and view.doc.abs_filename ~= nil, view
end, {
  ["hexview:open-as-hex"] = function(dv) open_as_hex(dv.doc, dv) end,
})

-- in the tab menu; a file's view isn't moved to the bottom panel (files never
-- open there), which the menu offers for views other than DocViews
for _, item in ipairs(RootView.tab_menu_items) do
  if item.text == "Move to Panel" then
    local show = item.show
    item.show = function(node, view)
      return not view:is(HexView) and (not show or show(node, view))
    end
  end
end
table.insert(RootView.tab_menu_items, ContextMenu.DIVIDER)
table.insert(RootView.tab_menu_items, {
  text = "Open as Text",
  show = function(_, view) return view:is(HexView) and view.doc.binary == true end,
  command = function(_, view) open_as_text(view.doc) end,
})
table.insert(RootView.tab_menu_items, {
  text = "Open as Hex",
  show = function(_, view) return getmetatable(view) == DocView and view.doc.force_text == true end,
  command = function(_, view) open_as_hex(view.doc, view) end,
})

-- in the file browser's menu: "Open as Text" for a binary file, "Open as Hex"
-- for one opened as text (other files: hexview:open-as-hex, in the File menu)
if config.plugins.treeview ~= false then
  local ok, treeview = pcall(require, "plugins.treeview")
  if ok and treeview and treeview.contextmenu then
    local function tree_file()
      local item = treeview.hovered_item or treeview.selected_item
      return item and item.type == "file" and item or nil
    end
    local function opens_as_hex(item)
      local doc
      for _, d in ipairs(core.docs) do
        if d.abs_filename == item.abs_filename then doc = d end
      end
      if doc then return doc.binary == true end
      return is_binary_file(item.abs_filename) and not is_text_file(item.abs_filename)
    end
    local function open_file(item)
      return core.open_doc(core.normalize_to_project_dir(item.abs_filename))
    end
    command.add(function()
      local item = tree_file()
      return item ~= nil and (core.active_view == treeview or treeview.contextmenu.show_context_menu), item
    end, {
      ["hexview:open-file-as-text"] = function(item) open_as_text(open_file(item)) end,
      ["hexview:open-file-as-hex"] = function(item)
        local doc = open_file(item)
        if doc.binary then core.root_view:open_doc(doc) else open_as_hex(doc) end
      end,
    })
    treeview.contextmenu:register(function()
      local item = core.active_view == treeview and treeview.hovered_item
      return item and item.type == "file" and opens_as_hex(item)
    end, { { text = "Open as Text", command = "hexview:open-file-as-text" } })
    treeview.contextmenu:register(function()
      local item = core.active_view == treeview and treeview.hovered_item
      if not (item and item.type == "file") then return false end
      for _, d in ipairs(core.docs) do
        if d.abs_filename == item.abs_filename then return d.force_text == true end
      end
      return false
    end, { { text = "Open as Hex", command = "hexview:open-file-as-hex" } })
  end
end

keymap.add {
  ["left"] = "hexview:move-to-previous-byte",
  ["right"] = "hexview:move-to-next-byte",
  ["up"] = "hexview:move-to-previous-row",
  ["down"] = "hexview:move-to-next-row",
  ["pageup"] = "hexview:move-to-previous-page",
  ["pagedown"] = "hexview:move-to-next-page",
  ["home"] = "hexview:move-to-start-of-row",
  ["end"] = "hexview:move-to-end-of-row",
  ["ctrl+home"] = "hexview:move-to-start-of-file",
  ["ctrl+end"] = "hexview:move-to-end-of-file",
  ["shift+left"] = "hexview:select-to-previous-byte",
  ["shift+right"] = "hexview:select-to-next-byte",
  ["shift+up"] = "hexview:select-to-previous-row",
  ["shift+down"] = "hexview:select-to-next-row",
  ["shift+pageup"] = "hexview:select-to-previous-page",
  ["shift+pagedown"] = "hexview:select-to-next-page",
  ["shift+home"] = "hexview:select-to-start-of-row",
  ["shift+end"] = "hexview:select-to-end-of-row",
  ["ctrl+shift+home"] = "hexview:select-to-start-of-file",
  ["ctrl+shift+end"] = "hexview:select-to-end-of-file",
  ["ctrl+a"] = "hexview:select-all",
  ["ctrl+c"] = "hexview:copy",
  ["ctrl+g"] = "hexview:go-to-offset",
}


------------------------------------------------------------------ status bar

local function le(hv, n)
  if hv.caret + n > hv.file_size then return end
  local v = 0
  for i = n - 1, 0, -1 do v = v * 256 + hv:get_byte(hv.caret + i) end
  return v
end

core.status_view:add_item({
  predicate = function() return core.active_view:is(HexView) end,
  name = "hexview:offset",
  alignment = StatusView.Item.LEFT,
  priority = 10,
  get_item = function()
    local hv = core.active_view
    local s, e = hv:get_selection()
    local item = { style.text, string.format("0x%X", hv.caret) }
    if e > s then
      table.insert(item, style.dim)
      table.insert(item, string.format(" (%d bytes)", e - s + 1))
    end
    return item
  end,
  command = "hexview:go-to-offset",
  tooltip = function()
    local hv = core.active_view
    if hv.file_size == 0 then return "Empty file" end
    local b = hv:get_byte(hv.caret)
    local lines = {
      string.format("Offset %d (0x%X) of %d bytes", hv.caret, hv.caret, hv.file_size),
      string.format("u8 %d, i8 %d", b, b >= 128 and b - 256 or b),
    }
    local u16, u32 = le(hv, 2), le(hv, 4)
    if u16 then table.insert(lines, string.format("u16 LE %d", u16)) end
    if u32 then table.insert(lines, string.format("u32 LE %d", u32)) end
    return table.concat(lines, "\n")
  end,
})


return HexView
