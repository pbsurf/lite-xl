-- mod-version:3
-- Binary files open in a read-only hex view: offsets, 16 bytes a row in hex,
-- and the same bytes as ASCII. A file is binary when its first bytes
-- (config.plugins.hexview.detect_bytes) have a NUL; its Doc then reads it as
-- no text (doc.binary, Doc:read_file) and can't be saved, and
-- core.get_doc_view_class gives a HexView for it wherever a doc is opened.
-- hexview:open-as-hex shows any file's bytes. The view reads the file in
-- chunks as it draws them, so a file of any size opens at once.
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

config.plugins.hexview = common.merge({
  -- how many bytes from the start of a file are checked for a NUL byte
  detect_bytes = 8000,
}, config.plugins.hexview)

local ROW = 16          -- bytes per row
local CHUNK = 64 * 1024 -- bytes read from the file at once (a multiple of ROW)
local MAX_CHUNKS = 16   -- chunks kept in memory per view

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


-- A binary file reads as no text, and docs count their reads (file_version),
-- for views of their file's bytes to read it again
local doc_read_file = Doc.read_file
function Doc:read_file(filename)
  self.file_version = (self.file_version or 0) + 1
  self.binary = is_binary_file(self.abs_filename or filename) or nil
  if self.binary then
    core.redraw = true
    return { "\n" }, false
  end
  return doc_read_file(self, filename)
end

local doc_save = Doc.save
function Doc:save(...)
  if self.binary then
    error(string.format("%s is a binary file, open read-only", self.filename or "file"))
  end
  return doc_save(self, ...)
end


---@class plugins.hexview : core.view
local HexView = View:extend()
HexView.context = "session"

function HexView:__tostring() return "HexView" end

---@param doc core.doc a binary doc, or any doc with a file: its saved bytes
function HexView:new(doc)
  HexView.super.new(self)
  self.doc = doc
  self.cursor = "ibeam"
  self.scrollable = true
  self.anchor, self.caret = 0, 0 -- byte offsets from 0; the selection is both and all between
  self:read_file()
end

function HexView:read_file()
  local info = self.doc.abs_filename and system.get_file_info(self.doc.abs_filename)
  self.file_size = info and info.size or 0
  self.chunks, self.nchunks = {}, 0
  self.file_version = self.doc.file_version
  self.anchor = math.min(self.anchor, math.max(0, self.file_size - 1))
  self.caret = math.min(self.caret, math.max(0, self.file_size - 1))
end

-- the bytes of a row (rows from 0), at most ROW
function HexView:get_row(row)
  local index = (row * ROW) // CHUNK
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
  local start = row * ROW - index * CHUNK + 1
  return chunk:sub(start, start + ROW - 1)
end

function HexView:get_byte(offset)
  return self:get_row(offset // ROW):byte(offset % ROW + 1)
end

function HexView:get_bytes(from, to)
  local parts = {}
  for row = from // ROW, to // ROW do
    local s = self:get_row(row)
    local first = row == from // ROW and from % ROW + 1 or 1
    local last = row == to // ROW and to % ROW + 1 or ROW
    parts[#parts + 1] = s:sub(first, last)
  end
  return table.concat(parts)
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

-- rootview scrolls a doc's new view to its selection
function HexView:scroll_to_line() end


---------------------------------------------------------------------- layout

function HexView:get_font() return style.code_font end

function HexView:get_line_height()
  return math.floor(self:get_font():get_height() * config.line_height)
end

-- x of the offset column, the hex column and the ASCII column from the left of
-- the content, and a character's width
function HexView:get_columns()
  local cw = self:get_font():get_width("0")
  local digits = math.max(8, #string.format("%X", math.max(0, self.file_size - 1)))
  local x_offset = style.padding.x
  local x_hex = x_offset + (digits + 2) * cw
  local x_ascii = x_hex + (ROW * 3 + 1) * cw
  return x_offset, x_hex, x_ascii, cw, digits
end

-- x of byte i of a row (from 0) in the hex column, from its left
local function hex_x(i, cw)
  return (i * 3 + (i >= ROW / 2 and 1 or 0)) * cw
end

function HexView:get_row_count()
  return (self.file_size + ROW - 1) // ROW
end

function HexView:get_scrollable_size()
  return self:get_row_count() * self:get_line_height() + style.padding.y * 2
end

function HexView:get_h_scrollable_size()
  local _, _, x_ascii, cw = self:get_columns()
  return x_ascii + ROW * cw + style.padding.x
end

-- the byte at a point on the screen (nearest in its row)
function HexView:offset_at(x, y)
  local ox, oy = self:get_content_offset()
  local _, x_hex, x_ascii, cw = self:get_columns()
  local row = common.clamp(math.floor((y - oy - style.padding.y) / self:get_line_height()),
    0, math.max(0, self:get_row_count() - 1))
  local i
  x = x - ox
  if x >= x_ascii - cw then
    i = math.floor((x - x_ascii) / cw)
  else
    local col = math.floor((x - x_hex) / cw)
    i = col > ROW / 2 * 3 and (col - 1) // 3 or col // 3
  end
  i = common.clamp(i, 0, ROW - 1)
  return common.clamp(row * ROW + i, 0, math.max(0, self.file_size - 1))
end

function HexView:scroll_to_offset(offset)
  local lh = self:get_line_height()
  local y = style.padding.y + (offset // ROW) * lh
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
    self.anchor = offset - offset % ROW
    self.caret = math.min(self.anchor + ROW - 1, self.file_size - 1)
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
  local caret_row = self.caret // ROW

  core.push_clip_rect(self.position.x, self.position.y, self.size.x, self.size.y)
  for row = first, last do
    local y = oy + style.padding.y + row * lh
    local bytes = self:get_row(row)
    local row_start = row * ROW
    if row == caret_row then
      renderer.draw_rect(self.position.x, y, self.size.x, lh, style.line_highlight)
    end
    -- the selection, in both columns
    local s, e = math.max(sel1, row_start), math.min(sel2, row_start + #bytes - 1)
    if s <= e and self.file_size > 0 then
      local i1, i2 = s - row_start, e - row_start
      renderer.draw_rect(ox + x_hex + hex_x(i1, cw), y, hex_x(i2, cw) - hex_x(i1, cw) + 2 * cw, lh, style.selection)
      renderer.draw_rect(ox + x_ascii + i1 * cw, y, (i2 - i1 + 1) * cw, lh, style.selection)
    end
    renderer.draw_text(font, string.format(offset_format, row_start), ox + x_offset, y + ty,
      row == caret_row and style.line_number2 or style.line_number)
    for i = 1, #bytes do
      local b = bytes:byte(i)
      local color = b == 0 and style.dim or style.text
      renderer.draw_text(font, HEX[b], ox + x_hex + hex_x(i - 1, cw), y + ty, color)
      renderer.draw_text(font, ASCII[b], ox + x_ascii + (i - 1) * cw, y + ty,
        ASCII[b] == "." and b ~= 0x2e and style.dim or style.text)
    end
    -- the caret: before its byte, in both columns
    if row == caret_row and self.file_size > 0 then
      local i = self.caret - row_start
      local w = style.caret_width
      renderer.draw_rect(ox + x_hex + hex_x(i, cw), y, w, lh, style.caret)
      renderer.draw_rect(ox + x_ascii + i * cw, y, w, lh, style.caret)
    end
  end
  core.pop_clip_rect()
  self:draw_scrollbar()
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
  return math.max(1, math.floor(hv.size.y / hv:get_line_height()) - 1) * ROW
end
local motions = {
  ["previous-byte"] = function(hv) return hv.caret - 1 end,
  ["next-byte"] = function(hv) return hv.caret + 1 end,
  ["previous-row"] = function(hv) return hv.caret - ROW end,
  ["next-row"] = function(hv) return hv.caret + ROW end,
  ["previous-page"] = function(hv) return hv.caret - page(hv) end,
  ["next-page"] = function(hv) return hv.caret + page(hv) end,
  ["start-of-row"] = function(hv) return hv.caret - hv.caret % ROW end,
  ["end-of-row"] = function(hv) return hv.caret - hv.caret % ROW + ROW - 1 end,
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

-- any file's saved bytes, beside its doc's view
command.add(function()
  local view = core.active_view
  return view:is(DocView) and view.doc.abs_filename ~= nil, view
end, {
  ["hexview:open-as-hex"] = function(dv)
    local node = core.root_view.root_node:get_node_for_view(dv)
    for _, view in ipairs(node.views) do
      if view:is(HexView) and view.doc == dv.doc then node:set_active_view(view) return end
    end
    node:add_view(HexView(dv.doc), node:get_view_idx(dv) + 1)
  end,
})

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
