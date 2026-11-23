-- mod-version:3
-- Cells: `# %%` blocks of a Python file run in a REPL in a terminal tab (the
-- bottom panel's), one per project directory, keeping its state between runs:
-- IPython if the interpreter has it, else python. The REPL is found as ty finds
-- the interpreter: VIRTUAL_ENV, else the project's .venv, else python3 on PATH.
--
-- Code is sent as a short line, `_lx(n)  # file.py:12-20`: the code itself goes
-- in a temp file that startup.py's _lx compiles under the source's name and
-- lines (see there). Sends wait for the REPL's prompt (it turns on bracketed
-- paste for each one), so a cell sent while another runs isn't echoed into its
-- output, and runs after it.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"
local keymap = require "core.keymap"
local style = require "core.style"
local panel = require "core.panel"
local DocView = require "core.docview"
local TerminalView = require("plugins.terminal").class

config.plugins.cells = common.merge({
  -- IPython when the interpreter has it (its `ipython` beside it)
  ipython = true,
  -- the interpreter, overriding the search (a path or a name on PATH)
  python = nil,
  -- seconds to wait for the REPL's first prompt before sending anyway (a REPL
  -- that doesn't turn on bracketed paste)
  start_timeout = 10,
}, config.plugins.cells)

local cells = {}

local plugin_dir = common.dirname(debug.getinfo(1, "S").source:sub(2))
local tmp_root = os.getenv("TMPDIR") or os.getenv("TEMP") or (PLATFORM == "Windows" and os.getenv("TMP")) or "/tmp"

---------------------------------------------------------------- cells in a doc

---Whether a doc is Python.
function cells.is_python(doc)
  return doc.syntax and doc.syntax.name == "Python"
    or (doc.filename and doc.filename:find("%.pyw?$")) ~= nil
end

local function is_marker(text) return text:find("^#%s*%%%%") ~= nil end
local function is_markdown(text)
  return is_marker(text) and (text:find("%[markdown%]") or text:find("%[md%]")) ~= nil
end

---The lines of the doc's cell markers.
function cells.markers(doc)
  local markers = {}
  for i, text in ipairs(doc.lines) do
    if is_marker(text) then table.insert(markers, i) end
  end
  return markers
end

---The cell holding a line: { marker = its marker's line or nil (before the
---first), first, last = its code's lines, title, markdown }.
function cells.cell_at(doc, line)
  local marker
  for i = line, 1, -1 do
    if is_marker(doc.lines[i]) then marker = i break end
  end
  local last = #doc.lines
  for i = line + 1, #doc.lines do
    if is_marker(doc.lines[i]) then last = i - 1 break end
  end
  local text = marker and doc.lines[marker] or ""
  return {
    marker = marker, first = (marker or 0) + 1, last = last,
    title = marker and text:match("^#%s*%%%%%s*(.-)%s*$") or nil,
    markdown = marker and is_markdown(text) or false,
  }
end

---All the doc's cells, in order (the code before the first marker one if it
---has any).
function cells.all(doc)
  local list = {}
  local markers = cells.markers(doc)
  local first = markers[1] or #doc.lines + 1
  for i = 1, first - 1 do
    if doc.lines[i]:find("%S") then table.insert(list, cells.cell_at(doc, 1)) break end
  end
  for _, m in ipairs(markers) do table.insert(list, cells.cell_at(doc, m)) end
  return list
end

---The code of lines first to last, without leading and trailing blank lines,
---and the line it starts at; nil if it's all blank.
local function get_code(doc, first, last)
  while first <= last and not doc.lines[first]:find("%S") do first = first + 1 end
  while last >= first and not doc.lines[last]:find("%S") do last = last - 1 end
  if first > last then return nil end
  local code = {}
  for i = first, last do code[#code + 1] = doc.lines[i]:gsub("\n$", "") end
  return table.concat(code, "\n") .. "\n", first, last
end

---The code of a list of consecutive cells (markdown cells' lines blank), as
---for get_code.
local function get_cells_code(doc, list)
  if #list == 0 then return nil end
  local first, last = list[1].first, list[#list].last
  local code = {}
  local blank = {}
  for _, cell in ipairs(list) do
    if cell.markdown then for i = cell.first, cell.last do blank[i] = true end end
  end
  for i = first, last do code[#code + 1] = blank[i] and "" or doc.lines[i]:gsub("\n$", "") end
  local text = table.concat(code, "\n")
  -- leading blank lines dropped, keeping the line numbers right
  local lead = text:match("^%s*\n") or ""
  local _, skipped = lead:gsub("\n", "")
  text = text:sub(#lead + 1)
  if not text:find("%S") then return nil end
  return text:gsub("%s*$", "") .. "\n", first + skipped, last
end

---------------------------------------------------------------- the interpreter

local function find_on_path(name)
  local sep = PLATFORM == "Windows" and ";" or ":"
  for dir in (os.getenv("PATH") or ""):gmatch("[^" .. sep .. "]+") do
    for _, ext in ipairs(PLATFORM == "Windows" and { ".exe", "" } or { "" }) do
      local path = dir .. PATHSEP .. name .. ext
      local info = system.get_file_info(path)
      if info and info.type == "file" then return path end
    end
  end
end

local function venv_python(venv)
  local path = venv .. PATHSEP .. (PLATFORM == "Windows" and "Scripts\\python.exe" or "bin/python")
  return system.get_file_info(path) and path or nil
end

---The REPL's command for a project directory: { program, args... }, and its
---name ("IPython" or "Python").
function cells.repl_command(dir)
  local python = config.plugins.cells.python
  if python and not common.is_absolute_path(python) then python = find_on_path(python) end
  if not python and os.getenv("VIRTUAL_ENV") then python = venv_python(os.getenv("VIRTUAL_ENV")) end
  python = python or venv_python(dir .. PATHSEP .. ".venv")
  python = python or find_on_path(PLATFORM == "Windows" and "python" or "python3")
  if not python then return nil end
  if config.plugins.cells.ipython then
    local ipython = common.dirname(python) .. PATHSEP .. (PLATFORM == "Windows" and "ipython.exe" or "ipython")
    if system.get_file_info(ipython) then return { ipython }, "IPython" end
  end
  return { python }, "Python"
end

---------------------------------------------------------------- the REPL view

---A REPL's terminal tab: the REPL on a pty of its own, restarted by the next
---run after it exits, its earlier output staying.
local ReplView = TerminalView:extend()
cells.ReplView = ReplView
ReplView.close_on_exit = false

-- the REPL views, by project directory
cells.repls = {}

function ReplView:new(dir)
  ReplView.super.new(self, { shell = "DUMMY" })
  self.dir = dir
  self.repl_name = "Python"
  -- lines waiting for a prompt to be sent
  self.queue = {}
  -- the paste mode count (terminal:paste_mode) when the last one was sent
  self.sent_at = nil
  -- the temp files' directory, while the REPL runs
  self.tmp_dir = nil
  self.count = 0
  self.started = false
end

function ReplView:get_name()
  local name = self.repl_name .. ": " .. common.basename(self.dir)
  if self.terminal and self.started and self.terminal:exited() then return name .. " (exited)" end
  return name
end

function ReplView:get_progress()
  return self:is_busy() or nil
end

function ReplView:get_tab_tooltip_info()
  return { self.command and self.command[1] or nil, common.home_encode(self.dir) }
end

function ReplView:is_transient() return true end

function ReplView:running()
  return self.terminal and self.started and self.terminal:exited() == false
end

---Whether the REPL is running code (not at its prompt), or has sends waiting.
function ReplView:is_busy()
  if not self:running() then return false end
  return #self.queue > 0 or self.terminal:paste_mode() ~= "bracketed"
end

---The terminal, made now if the view hasn't been shown yet (as BuildView does).
function ReplView:get_terminal()
  if not self.terminal then
    if self.size.y <= 0 then self.size.y = panel.height or core.root_view.size.y / 3 end
    if self.size.x <= 0 then self.size.x = core.root_view.size.x end
    ReplView.super.update(self)
  end
  return self.terminal
end

local function remove_dir(dir)
  for _, name in ipairs(system.list_dir(dir) or {}) do os.remove(dir .. PATHSEP .. name) end
  system.rmdir(dir)
end

---Starts the REPL (again, after it exited); returns false and says why if it
---can't.
function ReplView:start()
  local terminal = self:get_terminal()
  if self:running() then return true end
  local cmd, name = cells.repl_command(self.dir)
  if not cmd then
    core.error("cells: no Python interpreter found")
    return false
  end
  self.command, self.repl_name = cmd, name
  if self.tmp_dir then remove_dir(self.tmp_dir) end
  self.tmp_dir = core.temp_filename("-cells", tmp_root)
  system.mkdir(self.tmp_dir)
  local env = {}
  for k, v in pairs(self.options.environment) do env[k] = v end
  env.PWD = self.dir
  env.LITE_XL_CELLS_DIR = self.tmp_dir
  env.LITE_XL_PYTHONSTARTUP = os.getenv("PYTHONSTARTUP") or false
  env.PYTHONSTARTUP = plugin_dir .. PATHSEP .. "startup.py"
  -- a venv's interpreter runs as if the venv were activated
  local bin = common.dirname(cmd[1])
  local venv = common.dirname(bin)
  if system.get_file_info(venv .. PATHSEP .. "pyvenv.cfg") then
    env.VIRTUAL_ENV = venv
    env.PATH = bin .. (PLATFORM == "Windows" and ";" or ":") .. (os.getenv("PATH") or "")
  end
  if self.started then
    terminal:scrollback(0)
    local shifts = terminal:output((select(1, terminal:cursor()) > 0 and "\r\n" or "") .. "\x1b[2m-- restarted --\x1b[0m\r\n")
    self:on_output(shifts)
  end
  local args = {}
  for i = 2, #cmd do args[i - 1] = cmd[i] end
  local ok, err = pcall(terminal.spawn, terminal, self.options.term, cmd[1], args, TerminalView.native_environment(env))
  if not ok then
    core.error("cells: %s", err)
    return false
  end
  self.started = true
  self.queue, self.sent_at, self.no_prompts = {}, nil, false
  self.started_at = system.get_time()
  -- the reading thread ended with the last REPL's output
  self.routine = nil
  self:spawn_reader()
  -- a REPL that never turns on bracketed paste gets its sends anyway, after a while
  -- (the count goes on from the last REPL's)
  local started_at, prompts = self.started_at, select(2, terminal:paste_mode())
  core.add_thread(function()
    local deadline = system.get_time() + config.plugins.cells.start_timeout
    while self.started_at == started_at and select(2, self.terminal:paste_mode()) == prompts do
      if system.get_time() > deadline then
        self.no_prompts = true
        self:flush()
        break
      end
      coroutine.yield(0.25)
    end
  end)
  core.redraw = true
  return true
end

-- TerminalView:spawn's reading thread, for a terminal that exists already
function ReplView:spawn_reader()
  local weak = setmetatable({ self = self }, { __mode = "v" })
  self.routine = core.add_thread(function()
    while weak.self and weak.self.terminal do
      local shifts = weak.self:shift_selection_update()
      core.redraw = shifts or core.redraw
      local source = weak.self.terminal:watch_source()
      if not source then break end
      if shifts then
        coroutine.yield(1 / config.fps)
      else
        core.wait_for(core.watch_readable(source))
      end
    end
  end)
end

function ReplView:on_output(shifts)
  ReplView.super.on_output(self, shifts)
  if #self.queue > 0 then self:flush() end
end

---Sends the next queued line if the REPL is at a new prompt.
function ReplView:flush()
  if #self.queue == 0 or not self:running() then return end
  local mode, count = self.terminal:paste_mode()
  if not self.no_prompts and (mode ~= "bracketed" or count == self.sent_at) then return end
  local line = table.remove(self.queue, 1)
  self.sent_at = count
  -- input reads output, which calls on_output and so flush, again: sent_at is set
  self:input(line .. "\r")
  if self.no_prompts and #self.queue > 0 then return self:flush() end
end

---Runs code from a file, its first line being line `line` of the file.
---@param label string what's run, shown after the call
function ReplView:run(code, filename, line, label)
  if not self:start() then return end
  self.count = self.count + 1
  local n = self.count
  local fp = io.open(self.tmp_dir .. PATHSEP .. n .. ".py", "wb")
  if not fp then
    core.error("cells: can't write to %s", self.tmp_dir)
    return
  end
  fp:write(filename, "\n", tostring(line), "\n", code)
  fp:close()
  table.insert(self.queue, string.format("_lx(%d)  # %s", n, label))
  self:flush()
  core.redraw = true
end

function ReplView:interrupt()
  self.queue = {}
  if self:running() then self:input("\x03") end
end

function ReplView:restart()
  if self:running() then
    self.started_at = nil
    self.terminal:kill()
    -- wait for it to exit: start() needs the pty free
    core.add_thread(function()
      local deadline = system.get_time() + 3
      while self.terminal and self.terminal:exited() == false do
        if system.get_time() > deadline then self.terminal:kill(9) end
        coroutine.yield(0.05)
      end
      self:start()
    end)
  else
    self:start()
  end
end

function ReplView:shutdown()
  if cells.repls[self.dir] == self then cells.repls[self.dir] = nil end
  self.queue = {}
  if self:running() then self.terminal:kill() end
  if self.tmp_dir then remove_dir(self.tmp_dir) self.tmp_dir = nil end
end

function ReplView:try_close(do_close)
  ReplView.super.try_close(self, function()
    self:shutdown()
    do_close()
  end)
end

---The project directory a file is in, else its own directory.
local function project_dir_for(filename)
  for _, dir in ipairs(core.project_directories) do
    if filename and common.path_belongs_to(filename, dir.name) then return dir.name end
  end
  return filename and common.dirname(filename) or core.project_dir
end

---The REPL for a file (made if needed), shown in the panel.
function cells.get_repl(filename, show)
  local dir = project_dir_for(filename)
  local view = cells.repls[dir]
  if not view then
    view = ReplView(dir)
    cells.repls[dir] = view
  end
  if show ~= false then panel.show(view, { focus = false }) end
  return view
end

-- the REPLs end with the project (quitting, or opening another)
local on_quit_project = core.on_quit_project
function core.on_quit_project(...)
  for _, repl in pairs(cells.repls) do repl:shutdown() end
  return on_quit_project(...)
end

---------------------------------------------------------------- running

local function doc_view()
  local view = core.active_view
  if view and view:is(DocView) and view.doc and cells.is_python(view.doc) then return view end
end

-- command predicate: a Python doc's view
local function in_python_doc()
  local dv = doc_view()
  return dv ~= nil, dv
end

local function label_for(doc, repl, first, last, title)
  local name = doc.filename and common.relative_path(repl.dir, doc.abs_filename or doc.filename) or doc:get_name()
  local where = first == last and tostring(first) or (first .. "-" .. last)
  return name .. ":" .. where .. ((title and title ~= "") and (" " .. title) or "")
end

---Runs code of the doc in its REPL.
local function run_code(doc, code, first, last, title)
  if not code then
    core.status_view:show_message("i", style.text, "Nothing to run")
    return
  end
  local repl = cells.get_repl(doc.abs_filename)
  local filename = doc.abs_filename or doc:get_name()
  repl:run(code, filename, first, label_for(doc, repl, first, last, title))
end

---Runs the selection (whole lines) if there is one, else the caret's cell;
---returns that cell.
local function run_cell(dv)
  local doc = dv.doc
  local line1, col1, line2, col2 = doc:get_selection(true)
  if line1 ~= line2 or col1 ~= col2 then
    if col2 == 1 and line2 > line1 then line2 = line2 - 1 end
    local code, first, last = get_code(doc, line1, line2)
    run_code(doc, code, first, last)
    return nil
  end
  local cell = cells.cell_at(doc, line1)
  if cell.markdown then return cell end
  local code, first, last = get_code(doc, cell.first, cell.last)
  run_code(doc, code, first, last, cell.title)
  return cell
end

local function has_cells_or_selection()
  local dv = doc_view()
  if not dv then return false end
  return dv.doc:has_selection() or #cells.markers(dv.doc) > 0, dv
end

command.add(has_cells_or_selection, {
  ["cells:run-cell"] = function(dv) run_cell(dv) end,
  ["cells:run-cell-and-advance"] = function(dv)
    local selected = dv.doc:has_selection()
    local cell = run_cell(dv)
    if selected or not cell then return end
    local doc = dv.doc
    local next_marker
    for i = cell.last + 1, #doc.lines do
      if is_marker(doc.lines[i]) then next_marker = i break end
    end
    if next_marker then
      local line = math.min(next_marker + 1, #doc.lines)
      doc:set_selection(line, 1)
    else
      doc:set_selection(#doc.lines, #doc.lines[#doc.lines])
    end
    dv:scroll_to_make_visible(doc:get_selection())
  end,
})

command.add(in_python_doc, {
  ["cells:run-cells-above"] = function(dv)
    local doc = dv.doc
    local line = doc:get_selection()
    local current = cells.cell_at(doc, line)
    local list = {}
    for _, cell in ipairs(cells.all(doc)) do
      if cell.last < current.first then table.insert(list, cell) end
    end
    run_code(doc, get_cells_code(doc, list))
  end,
  ["cells:run-all"] = function(dv)
    run_code(dv.doc, get_cells_code(dv.doc, cells.all(dv.doc)))
  end,
  ["cells:run-selection-or-line"] = function(dv)
    local doc = dv.doc
    local line1, col1, line2, col2 = doc:get_selection(true)
    if (line1 ~= line2 or col1 ~= col2) and col2 == 1 and line2 > line1 then line2 = line2 - 1 end
    run_code(doc, get_code(doc, line1, line2))
  end,
})

-- REPL commands: from a Python file, its REPL; from a REPL, itself
local function repl_view()
  local view = core.active_view
  if view and view:is(ReplView) then return true, view end
  local dv = doc_view()
  if dv then
    local repl = cells.repls[project_dir_for(dv.doc.abs_filename)]
    if repl then return true, repl end
  end
  return false
end

command.add(repl_view, {
  ["cells:interrupt"] = function(repl) repl:interrupt() end,
  ["cells:restart"] = function(repl) panel.show(repl, { focus = false }) repl:restart() end,
})

command.add(in_python_doc, {
  ["cells:show-repl"] = function(dv)
    local repl = cells.get_repl(dv.doc.abs_filename)
    repl:start()
  end,
})

keymap.add {
  ["ctrl+return"] = "cells:run-cell",
  ["shift+return"] = "cells:run-cell-and-advance",
  ["ctrl+alt+return"] = "cells:run-all",
}

---------------------------------------------------------------- drawing

-- each marker line gets a rule above it, in the accent color for the caret's cell
local draw_line_body = DocView.draw_line_body
function DocView:draw_line_body(line, x, y)
  local h = draw_line_body(self, line, x, y)
  local text = self.doc.lines[line]
  if text:byte(1) == 35 and is_marker(text) and cells.is_python(self.doc) then
    local caret = self.doc:get_selection()
    local current = line <= caret and cells.cell_at(self.doc, caret).marker == line
    local color = current and style.accent or style.divider or style.dim
    local thickness = math.max(1, math.floor(SCALE + 0.5))
    renderer.draw_rect(self.position.x, y, self.size.x, thickness, color)
  end
  return h
end

return cells
