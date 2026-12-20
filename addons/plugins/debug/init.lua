-- mod-version:3
local core = require "core"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local storage = require "core.storage"
local panel = require "core.panel"
local Node = require "core.node"
local DocView = require "core.docview"
local shapes = require "libraries.shapes"

local breakpoints = require "plugins.debug.breakpoints"
local Session = require "plugins.debug.session"
local Gdb = require "plugins.debug.gdb"
local Dbgeng = require "plugins.debug.dbgeng"
local Dap = require "plugins.debug.dap"
local hover = require "plugins.debug.hover"

---Debugger: runs the program under gdb (on Windows, Windows' debugger engine,
---dbgeng, as cdb and WinDbg do; Python's under debugpy, or any program under
---a Debug Adapter Protocol adapter), in a terminal tab of its own, with
---breakpoints in the gutter, the line it stopped at marked, and its call stack
---and variables in tabs. Those are ordinary tabs: in the bottom panel at
---first, and kept where they're dragged, the panel's split too (the workspace
---restores them, the panel hidden until a session shows it); a closed one stays
---closed until shown with its command.
---
---Scripting (lxeval): `local debug = require "plugins.debug"`; `debug.start()`,
---then `debug.session` (plugins.debug.session) has the state and actions.
local debug = {}

config.plugins.debug = common.merge({
  -- "gdb", "dap" (a Debug Adapter Protocol adapter: gdb's own by default),
  -- or "dbgeng" (Windows' debugger engine, for programs built with MSVC or
  -- clang-cl, with PDBs). Python programs (.py) are debugged by debugpy,
  -- through DAP, whatever this is.
  backend = PLATFORM == "Windows" and "dbgeng" or "gdb",
  -- dap: adapters added to or overriding plugins.debug.dap's (debugpy, gdb,
  -- lldb-dap), by name: e.g. { ["lldb-dap"] = { command = function() return
  -- { "lldb-dap-21" } end } }
  dap_adapters = {},
  -- debugpy: the Python interpreter it's installed in, which runs the
  -- program too; nil for the build add-on's (config.plugins.build.python, a
  -- venv's...), else python3
  python = nil,
  -- gdb's executable, and arguments before the program's
  gdb = "gdb",
  gdb_arguments = {},
  -- dbgeng: the directory of the dbgeng.dll to use; nil for the Debugging
  -- Tools for Windows' if installed, else Windows' own
  dbgeng_dir = nil,
  -- dbgeng: where symbols are looked for (as .sympath); nil for
  -- _NT_SYMBOL_PATH, else Microsoft's symbol server (for Windows' DLLs and the
  -- C runtime), cached in %LOCALAPPDATA%\dbg\sym. The program's PDB is found
  -- without it.
  symbol_path = nil,
  -- dbgeng: the program in a console window of its own (for one that wants a
  -- real console), rather than the Program tab
  new_console = false,
  -- syntax names of the files that get a breakpoint column
  breakpoint_syntaxes = {
    "C", "C++", "Objective-C", "D", "Go", "Rust", "Fortran", "Zig", "Odin", "Nim", "Assembly", "Python",
  },
  -- stops select the innermost frame in the project, and frames outside it are
  -- folded in the call stack
  just_my_code = true,
  -- globs (gdb's `skip -gfi`) of files not stepped into; * doesn't match /
  -- (with dbgeng, ** does; and code whose source isn't there is skipped too)
  skip_files = (function()
    if PLATFORM == "Windows" then
      return { "**\\Microsoft Visual Studio\\**", "**\\Windows Kits\\**" }
    end
    local t = {}
    for depth = 1, 6 do table.insert(t, "/usr/include" .. string.rep("/*", depth)) end
    return t
  end)(),
  max_frames = 200,
  -- while stopped, hovering a variable in the editor shows its value (and
  -- the language server's hover info doesn't show)
  hover_values = true,
  -- a stop (a breakpoint hit, a signal, a step) raises and focuses the editor's
  -- window if another has the focus
  raise_window = true,
  -- the keys: f5 start or continue (f8 too, as before), f10 step over, f11
  -- step into, f12 step out, shift+f5 or shift+f8 stop, f9 breakpoint, ctrl+f8
  -- run to the cursor. f10 and f11 step only while stopped: otherwise they're
  -- line wrapping's and fullscreen's
  keys = true,
  -- also the keys that work without a session: starting (f5, f8) and f9;
  -- the commands stay available, the gutter takes clicks, and ctrl+f8 (run to
  -- the cursor) starts too
  idle_keys = true,
}, config.plugins.debug)

style.debug = common.merge({
  breakpoint = { common.color "#e51400" },
  -- the line stopped at, and another frame's selected
  current = { common.color "#f2c744" },
  frame = { common.color "#4ec9b0" },
  current_line = { common.color "#f2c74430" },
  frame_line = { common.color "#4ec9b024" },
  -- a value that changed since last shown
  changed = style.text,
  changed_background = { common.color "#f2c74440" },
  -- the expression whose value is shown on hover
  hover = { common.color "#f2c74428" },
}, style.debug)

---The current session (or the last one, ended), nil before the first.
---@type debug.session?
debug.session = nil

---The views' ids, in the order they're first shown.
debug.view_ids = { "program", "stack", "variables", "watches", "threads", "breakpoints" }
local view_modules = {
  program = "plugins.debug.programview",
  stack = "plugins.debug.stackview",
  variables = "plugins.debug.variablesview",
  watches = "plugins.debug.watchesview",
  threads = "plugins.debug.threadsview",
  breakpoints = "plugins.debug.breakpointsview",
}
-- shown by a session unless closed; the others once shown with their command
-- (threads also once a program has several)
local default_views = { program = true, stack = true, variables = true, watches = true }

-- id -> the view (one each)
local views = {}
-- id -> "open" (shown by a session) or "closed" (not until shown with its
-- command); nil for the default
local view_state = storage.load("debug", "view_state") or {}

local function set_view_state(id, state)
  if view_state[id] == state then return end
  view_state[id] = state
  storage.save("debug", "view_state", view_state)
end

local function opens_with_session(id)
  return view_state[id] == "open" or (view_state[id] == nil and default_views[id])
end

local function view_is_open(view)
  return core.root_view.root_node:get_node_for_view(view) ~= nil or panel.contains(view)
end

---The view of an id, made if there's none: restored by the workspace, or
---for a session.
---@param id string
---@return core.view
function debug.get_view(id)
  local view = views[id]
  if view and view_is_open(view) then return view end
  if not view then
    view = require(view_modules[id])()
    views[id] = view
  end
  return view
end

---The view of an id if it's open.
function debug.find_view(id)
  local view = views[id]
  return view and view_is_open(view) and view or nil
end

---Shows a view: where it is, or in the panel.
function debug.show_view(id, focus)
  set_view_state(id, "open")
  panel.show(debug.get_view(id), { focus = focus })
end

-- a view closed by the user (not moved: removed and added in one go) is
-- remembered as closed
local node_remove_view = Node.remove_view
function Node:remove_view(root, view, ...)
  local res = node_remove_view(self, root, view, ...)
  for id, v in pairs(views) do
    if v == view then
      core.add_thread(function()
        if views[id] == view and not view_is_open(view) then
          views[id] = nil
          set_view_state(id, "closed")
          if view.close then pcall(view.close, view) end
        end
      end)
    end
  end
  return res
end

-- the session's views that aren't closed, in the panel unless elsewhere
local function show_views()
  local active = core.active_view
  for _, id in ipairs(debug.view_ids) do
    if opens_with_session(id) and not debug.find_view(id) then
      panel.show(debug.get_view(id), { focus = false })
    end
  end
  -- the program's in front, for its output and input
  if debug.find_view("program") then panel.show(views.program, { focus = false }) end
  if active then core.set_active_view(active) end
end

-- at a session's first stop, the stack in front of the program in the panel
local function front_stack_once(session)
  if session.stack_shown then return end
  session.stack_shown = true
  local program, stack = debug.find_view("program"), debug.find_view("stack")
  if not (program and stack) then return end
  local node = core.root_view.root_node:get_node_for_view(program)
  if node and node.active_view == program and node == core.root_view.root_node:get_node_for_view(stack) then
    local active = core.active_view
    node:set_active_view(stack)
    if active and active ~= program then core.set_active_view(active) end
  end
end


------------------------------ Editor: the line stopped at

-- the terminal's text color for the debugger's lines (the header...): dim
local function dim_sgr()
  local c = style.dim
  return string.format("\x1b[38;2;%d;%d;%dm", c[1], c[2], c[3])
end

---Where the selected frame is: file, line, and whether it's the innermost.
local function current_location()
  local session = debug.session
  local frame = session and session.state == "stopped" and session:get_frame()
  if frame and frame.file and frame.line then return frame.file, frame.line, session.frame_index == 1 end
end

-- the docview to show it in: preview tab in the editor used last, focused
-- unless the focus is in one of the debugger's views (stepping from there)
local function show_location(file, line)
  if not system.get_file_info(file) then return end
  local in_views = false
  for _, v in pairs(views) do if core.active_view == v then in_views = true end end
  if in_views then
    core.root_view:peek_file(file, line, 1)
    return
  end
  local dv = core.root_view:open_doc(core.open_doc(file), { preview = true })
  dv.doc:set_selection(line, 1)
  dv:scroll_to_line(line, true, true)
end

local function on_event(name, session)
  if session ~= debug.session then return end
  -- a value shown on hover may be another now
  if name ~= "output" and name ~= "breakpoints" and name ~= "threads" then hover.clear() end
  if name == "stopped" then
    local file, line = current_location()
    if file then show_location(file, line) end
    front_stack_once(session)
    if config.plugins.debug.raise_window and not system.window_has_focus() then
      system.raise_window()
    end
  elseif name == "frame" or name == "thread" then
    local file, line = current_location()
    if file then show_location(file, line) end
  elseif name == "threads" then
    -- a program with several: the threads, unless they were closed
    if session.threads and #session.threads > 1 and view_state.threads == nil and not debug.find_view("threads") then
      panel.show(debug.get_view("threads"), { focus = false })
    end
  elseif name == "ended" then
    local program = debug.find_view("program")
    if program and program.terminal then
      local text = session.exit and (session.exit.description or ("exited with code " .. session.exit.code))
        or (session.error and ("failed: " .. session.error) or "stopped")
      local x = program.terminal:cursor()
      program:write((x > 0 and "\r\n" or "") .. dim_sgr() .. "[" .. text .. "]\x1b[0m\r\n")
    end
  end
end

breakpoints.on_change = function(file)
  if debug.session and debug.session.state ~= "ended" then debug.session:sync_breakpoints(file) end
  core.redraw = true
end


------------------------------ Starting

---Whether a session is under way (not ended).
function debug.is_active()
  return debug.session ~= nil and debug.session.state ~= "ended"
end

local has_build, build = pcall(require, "plugins.build")

-- the selected build target, if its backend says how to debug it (Python's)
local function build_target()
  local target = has_build and build.targets and build.targets[build.state.target]
  local backend = target and target.backend
  if backend and backend.debug_options and (not backend.can_debug or backend.can_debug(target)) then
    return target
  end
end

---Whether there's something to start (without working out what: see get_target).
function debug.has_target()
  return build_target() ~= nil or config.target_binary ~= nil
end

---What start() runs by default (plugins.build): the build target's, as its
---backend says (Python's: the file or module, under debugpy), else its binary,
---with its arguments, working directory, environment and debugger commands.
---Raises the backend's error (no interpreter...).
---@return debug.launch_options?
function debug.get_target()
  local target = build_target()
  if target then return target.backend.debug_options(target) end
  if not config.target_binary then return nil end
  return {
    program = core.project_absolute_path(common.home_expand(config.target_binary)),
    arguments = config.target_binary_arguments,
    cwd = config.target_workdir and core.project_absolute_path(config.target_workdir) or core.project_dir,
    env = config.target_environment,
    commands = config.target_debugger_commands,
  }
end

local function command_line(options)
  -- (debugpy's: the interpreter running it)
  local words = options.module and { options.python, "-m", options.module }
    or options.python and { options.python, options.program } or { options.program }
  for _, a in ipairs(options.arguments or {}) do table.insert(words, a) end
  if has_build then return build.command_line(words) end
  return table.concat(words, " ")
end

---Starts debugging: the target's program (or `options.program`), with
---options overriding the target's (debug.launch_options: stop_at_entry, run_to...).
---@param options? table
---@return debug.session?
function debug.start(options)
  if debug.is_active() then return nil end
  breakpoints.load()
  local ok, target = pcall(debug.get_target)
  if not ok then
    core.error("debug: %s", target)
    return nil
  end
  options = common.merge(target or {}, options or {})
  if not options.program and not options.module then
    core.error("debug: no program to debug (set a build target)")
    return nil
  end
  if options.program and not system.get_file_info(options.program) then
    core.error("debug: %s doesn't exist (not built?)", options.program)
    return nil
  end
  local conf = config.plugins.debug
  local is_python = options.module ~= nil or options.program:find("%.pyw?$") ~= nil
  local name = options.backend or ((is_python or options.adapter) and "dap") or conf.backend
  local backend = name == "dbgeng" and Dbgeng or name == "dap" and Dap or Gdb
  local adapter = backend == Dap and select(2, Dap.get_adapter(options))
  if backend == Gdb or adapter == "gdb" then
    options.debugger = options.debugger or conf.gdb
    options.debugger_arguments = options.debugger_arguments or conf.gdb_arguments
  elseif adapter == "debugpy" then
    local python_backend = has_build and build.get_backends("python")
    if not options.python then
      options.python = conf.python or (python_backend and python_backend.interpreter()) or "python3"
    end
    -- a venv's, as if activated
    if python_backend and common.is_absolute_path(options.python) then
      options.env = common.merge(python_backend.environment(options.python), options.env)
    end
  elseif backend == Dbgeng then
    options.engine_dir = options.engine_dir or conf.dbgeng_dir
    options.symbol_path = options.symbol_path or conf.symbol_path
    if options.new_console == nil then options.new_console = conf.new_console end
  end
  options.skip_files = options.skip_files or conf.skip_files

  show_views()
  local program = debug.find_view("program")
  if program then
    options.tty = program:open_pty()
    program:write(dim_sgr() .. "$ " .. command_line(options) .. "\x1b[0m\r\n")
  end
  local session = Session(backend, options)
  debug.session = session
  session.on_event = on_event
  -- without a pty, the program's output comes from gdb
  if not options.tty and program then
    local on_backend_event = session.on_backend_event
    session.on_backend_event = function(self, name, data)
      if name == "output" and data.category == "target" then
        program:write((data.text:gsub("\r?\n", "\r\n")))
        return
      end
      return on_backend_event(self, name, data)
    end
  end
  session:start()
  return session
end

---Builds the target (saving the docs first) and starts debugging it, if the
---build succeeds.
function debug.build_and_start(options)
  if not has_build or not build.can_build(build.targets[build.state.target]) then
    return debug.start(options)
  end
  core.save_all(function()
    build.build(function(status)
      if status == 0 then debug.start(options) end
    end)
  end)
end

local function can_build()
  return has_build and build.targets and build.can_build(build.targets[build.state.target]) and not build.is_running()
end


------------------------------ Editor: the gutter

local function supports_breakpoints(doc)
  if not (doc and doc.abs_filename and doc.syntax) then return false end
  for _, name in ipairs(config.plugins.debug.breakpoint_syntaxes) do
    if doc.syntax.name == name then return true end
  end
  return false
end

-- width added to the gutter for the breakpoint column, left of the line numbers
local function column_width(dv)
  return supports_breakpoints(dv.doc) and math.floor(dv:get_line_height() * 0.9) or 0
end

-- the column's clickable area, which includes the gutter's left padding
local function column_hit_width(dv)
  local w = column_width(dv)
  return w > 0 and w + style.padding.x / 2 or 0
end

local get_gutter_width = DocView.get_gutter_width
function DocView:get_gutter_width()
  local width, padding = get_gutter_width(self)
  return width + column_width(self), padding
end

-- whether x, y is in the view's breakpoint column
local function in_column(dv, x, y)
  -- the column starts where draw_line_gutter last drew it: add-ons may put
  -- columns of their own before it
  local cx = dv.position.x + (dv.debug_column_x or 0)
  return x >= cx and x < cx + column_hit_width(dv)
    and y >= dv.position.y and y < dv.position.y + dv.size.y
    and not dv:scrollbar_overlaps_point(x, y)
end

local on_mouse_pressed = DocView.on_mouse_pressed
function DocView:on_mouse_pressed(button, x, y, clicks)
  if button == "left" and self.debug_hovered_line then
    breakpoints.load()
    breakpoints.toggle(self.doc.abs_filename, self.debug_hovered_line)
    return true
  end
  return on_mouse_pressed(self, button, x, y, clicks)
end

local on_mouse_moved = DocView.on_mouse_moved
function DocView:on_mouse_moved(x, y, ...)
  local was = self.debug_hovered_line
  self.debug_hovered_line = nil
  if on_mouse_moved(self, x, y, ...) then
    if was then core.redraw = true end
    return true
  end
  -- the breakpoint a click would toggle, on hover; while a button is held,
  -- only if it was pressed in the column (not in a drag from elsewhere)
  local pressed = core.root_view.mouse.pressed
  if in_column(self, x, y) and (not pressed or in_column(self, pressed.x, pressed.y)) then
    self.debug_hovered_line = self:resolve_screen_position(x, y)
    self.cursor = "arrow"
  end
  if was ~= self.debug_hovered_line then core.redraw = true end
end

local on_mouse_left = DocView.on_mouse_left
function DocView:on_mouse_left()
  on_mouse_left(self)
  self.debug_hovered_line = nil
end

local function with_alpha(color, a)
  return { color[1], color[2], color[3], (color[4] or 255) * a }
end

---Draws a breakpoint's marker, centered at cx, cy: a disc, a ring if it's
---disabled, with an equals sign in it if it has a condition or hit count;
---faded if the debugger couldn't place it.
function debug.draw_breakpoint(cx, cy, r, file, line, faded)
  local color = faded and with_alpha(style.debug.breakpoint, 0.45) or style.debug.breakpoint
  local enabled = breakpoints.enabled(file, line)
  if enabled then
    shapes.circle(cx, cy, r, color)
  else
    shapes.circle(cx, cy, r - SCALE / 2, color, SCALE)
  end
  if breakpoints.is_conditional(file, line) then
    local w, h = math.floor(r * 1.1), math.max(SCALE, math.floor(r * 0.22))
    local gap = math.max(SCALE, math.floor(r * 0.28))
    local bar = enabled and style.background or color
    renderer.draw_rect(cx - w / 2, cy - gap / 2 - h, w, h, bar)
    renderer.draw_rect(cx - w / 2, cy + gap / 2, w, h, bar)
  end
end

local draw_line_gutter = DocView.draw_line_gutter
function DocView:draw_line_gutter(vline, x, y, width)
  local bw = column_width(self)
  self.debug_column_x = x - self.position.x
  if bw > 0 then
    local line = self.get_dline and self:get_dline(vline) or vline
    local lh = self:get_line_height()
    local cx, cy = x + column_hit_width(self) / 2, y + lh / 2
    local r = math.floor(self:get_font():get_height() * 0.32)
    breakpoints.load()
    local has = breakpoints.has(self.doc.abs_filename, line)
    if has then
      -- faded if the debugger couldn't place it
      local status = debug.is_active() and debug.session:get_breakpoint_status(self.doc.abs_filename, line)
      debug.draw_breakpoint(cx, cy, r, self.doc.abs_filename, line, status and not status.verified)
    elseif self.debug_hovered_line == line then
      -- where a click would set one
      shapes.circle(cx, cy, r, with_alpha(style.debug.breakpoint, 0.35))
    end
    local file, cur, innermost = current_location()
    if file == self.doc.abs_filename and line == cur then
      local color = innermost and style.debug.current or style.debug.frame
      if has then
        -- in the breakpoint's circle
        local a = r * 1.1
        shapes.arrow(cx - a * 0.4, cy - a / 2, a * 0.85, a, color, true)
      else
        local h = r * 2
        shapes.arrow(cx - r * 1.15, cy - h / 2, r * 2.3, h, color)
      end
    end
  end
  return draw_line_gutter(self, vline, x + bw, y, width - bw)
end

-- the line stopped at gets a background of its own, in place of the current
-- line's highlight
local draw_line_body = DocView.draw_line_body
function DocView:draw_line_body(line, x, y)
  local file, cur, innermost = current_location()
  if file == self.doc.abs_filename and line == cur then
    local x1 = self.position.x + self:get_gutter_width()
    -- every row of the line, with line wrapping
    local rows = 0
    for _ in self:each_range_row(line, 1, #self.doc.lines[line] + 1) do rows = rows + 1 end
    renderer.draw_rect(x1, y, self.size.x - (x1 - self.position.x),
      self:get_line_height() * math.max(rows, 1),
      innermost and style.debug.current_line or style.debug.frame_line)
    self.debug_drawing_current = true
    local res = draw_line_body(self, line, x, y)
    self.debug_drawing_current = false
    return res
  end
  return draw_line_body(self, line, x, y)
end

local draw_line_highlight = DocView.draw_line_highlight
function DocView:draw_line_highlight(...)
  if self.debug_drawing_current then return end
  return draw_line_highlight(self, ...)
end


hover.setup(debug, supports_breakpoints)

-- while stopped, the language server's hover popups don't show over a value
-- shown (or being evaluated): elsewhere (a function, a type, a variable of
-- another function), and once a target has none, they do
core.add_thread(function()
  local lsp = package.loaded["plugins.lsp"]
  if lsp and lsp.hover_suppressors then
    table.insert(lsp.hover_suppressors, function()
      return config.plugins.debug.hover_values and hover.has_value()
    end)
    hover.on_no_value = function()
      if not lsp.hover_position.triggered then lsp.hover_timer:restart() end
    end
  end
end)


------------------------------ Commands

local function session_in(...)
  local states = { ... }
  return function()
    local s = debug.session
    if not s then return false end
    for _, state in ipairs(states) do if s.state == state then return true, s end end
    return false
  end
end

local function idle() return not debug.is_active() and debug.has_target() end

command.add(idle, {
  ["debug:start"] = function() debug.start() end,
  ["debug:start-at-entry"] = function() debug.start({ stop_at_entry = true }) end,
})

-- (a target with nothing to build, a Python file, just starts)
command.add(idle, {
  ["debug:build-and-start"] = function() debug.build_and_start() end,
})

-- f5: build and start when not debugging, continue when stopped
command.add(function()
  if debug.session and debug.session.state == "stopped" then return true end
  return idle()
end, {
  ["debug:start-or-continue"] = function()
    if debug.session and debug.session.state == "stopped" then
      debug.session:continue()
    elseif can_build() then
      debug.build_and_start()
    else
      debug.start()
    end
  end,
})

command.add(session_in("stopped"), {
  ["debug:continue"] = function(s) s:continue() end,
  ["debug:step-over"] = function(s) s:step_over() end,
  ["debug:step-into"] = function(s) s:step_into() end,
  ["debug:step-out"] = function(s) s:step_out() end,
})

command.add(session_in("running"), {
  ["debug:pause"] = function(s) s:pause() end,
})

command.add(session_in("starting", "running", "stopped"), {
  ["debug:stop"] = function(s) s:terminate() end,
})

local function cursor_line()
  local view = core.active_view
  if view:is(DocView) and view.doc.abs_filename then
    local line = view.doc:get_selection()
    return view.doc.abs_filename, line
  end
end

-- run to the cursor: continuing, or starting the program
command.add(function()
  local file = cursor_line()
  if not file then return false end
  if debug.session and debug.session.state == "stopped" then return true end
  return idle()
end, {
  ["debug:run-to-cursor"] = function()
    local file, line = cursor_line()
    if debug.session and debug.session.state == "stopped" then
      debug.session:run_to(file, line)
    else
      debug.start({ run_to = { file, line } })
    end
  end,
})

command.add(function()
  local view = core.active_view
  return view:is(DocView) and supports_breakpoints(view.doc), view
end, {
  ["debug:toggle-breakpoint"] = function(view)
    breakpoints.load()
    local line = view.doc:get_selection()
    breakpoints.toggle(view.doc.abs_filename, line)
  end,
})

command.add(nil, {
  ["debug:clear-breakpoints"] = function()
    breakpoints.load()
    breakpoints.clear_all()
  end,
  ["debug:enable-all-breakpoints"] = function() breakpoints.set_all_enabled(true) end,
  ["debug:disable-all-breakpoints"] = function() breakpoints.set_all_enabled(false) end,
})

for _, id in ipairs(debug.view_ids) do
  -- their commands are made as they load
  if id ~= "program" then require(view_modules[id]) end
  command.add(nil, {
    ["debug:show-" .. id:gsub("stack", "call-stack")] = function() debug.show_view(id, true) end,
  })
end

-- the stack's frames from anywhere: up (outward) and down
command.add(function()
  local s = debug.session
  return s and s.state == "stopped" and s.frames ~= nil, s
end, {
  ["debug:frame-up"] = function(s) s:select_frame((s.frame_index or 0) + 1) end,
  ["debug:frame-down"] = function(s) s:select_frame((s.frame_index or 2) - 1) end,
})

if config.plugins.debug.keys then
  local idle = config.plugins.debug.idle_keys
  keymap.add {
    ["f5"]         = idle and "debug:start-or-continue" or "debug:continue",
    ["f8"]         = { idle and "debug:start-or-continue" or "debug:continue", "debug:pause" },
    ["shift+f5"]   = "debug:stop",
    ["shift+f8"]   = "debug:stop",
    ["f10"]        = "debug:step-over",
    ["f11"]        = "debug:step-into",
    ["f12"]        = "debug:step-out",
    ["ctrl+f8"]    = "debug:run-to-cursor",
    ["ctrl+alt+up"]   = "debug:frame-up",
    ["ctrl+alt+down"] = "debug:frame-down",
  }
  -- these work without a session
  if idle then
    keymap.add { ["f9"] = "debug:toggle-breakpoint" }
  end
end


-- in the editor's context menu while debugging: running to the line clicked
-- (a right-click puts the caret there), while stopped, in a debugged file;
-- the selection or the word clicked as a watch
local menu_found, menu = pcall(require, "plugins.contextmenu")
if menu_found then
  menu:register(function()
    return debug.is_active() and core.active_view:is(DocView)
  end, function()
    local items = { menu.DIVIDER }
    if debug.session.state == "stopped" and supports_breakpoints(core.active_view.doc) then
      table.insert(items, { text = "Run to Here", command = "debug:run-to-cursor",
        info = keymap.get_binding("debug:run-to-cursor") })
    end
    table.insert(items, { text = "Add Watch", command = "debug:add-watch-at-cursor" })
    return items
  end)
end


------------------------------ Breakpoint conditions

---Asks for a breakpoint's condition (setting the breakpoint if there's none):
---an expression in the program's language; empty for none.
function debug.edit_condition(file, line)
  breakpoints.load()
  local bp = breakpoints.get(file, line)
  core.command_view:enter("Break When (condition)", {
    text = bp and bp.condition or "",
    select_text = true,
    submit = function(text) breakpoints.set_condition(file, line, text) end,
  })
end

---Asks for the hit a breakpoint stops from (setting the breakpoint if there's
---none); empty or 1 for every hit.
function debug.edit_hit_count(file, line)
  breakpoints.load()
  local bp = breakpoints.get(file, line)
  core.command_view:enter("Break From Hit", {
    text = bp and bp.hit_count and tostring(bp.hit_count) or "",
    select_text = true,
    validate = function(text)
      return not text:find("%S") or math.tointeger(tonumber(text)) ~= nil and tonumber(text) >= 1
    end,
    submit = function(text) breakpoints.set_hit_count(file, line, math.tointeger(tonumber(text))) end,
  })
end

---Context menu items for a line's breakpoint (or for setting one).
---@return core.contextmenu.item[]
function debug.breakpoint_menu_items(file, line)
  breakpoints.load()
  local bp = breakpoints.get(file, line)
  if not bp then
    return {
      { text = "Add Breakpoint", command = function() breakpoints.set(file, line, true) end },
      { text = "Add Conditional Breakpoint...", command = function() debug.edit_condition(file, line) end },
    }
  end
  return {
    { text = bp.condition and "Edit Condition..." or "Add Condition...",
      command = function() debug.edit_condition(file, line) end },
    { text = bp.hit_count and "Edit Hit Count..." or "Add Hit Count...",
      command = function() debug.edit_hit_count(file, line) end },
    { text = bp.enabled and "Disable Breakpoint" or "Enable Breakpoint",
      command = function() breakpoints.set_enabled(file, line, not bp.enabled) end },
    { text = "Remove Breakpoint", command = function() breakpoints.set(file, line, false) end },
  }
end

-- first in the gutter's menu (anywhere in the gutter): the line's breakpoint,
-- and while stopped, running to the line (a right-click there puts the caret
-- at its start)
if menu_found then
  menu:register(function(x, y)
    return menu.in_gutter(x, y) and menu.gutter_line ~= nil
      and core.active_view:is(DocView) and supports_breakpoints(core.active_view.doc)
  end, function()
    local items = debug.breakpoint_menu_items(core.active_view.doc.abs_filename, menu.gutter_line)
    if debug.is_active() and debug.session.state == "stopped" then
      table.insert(items, menu.DIVIDER)
      table.insert(items, { text = "Run to Here", command = "debug:run-to-cursor" })
    end
    table.insert(items, menu.DIVIDER)
    return items
  end, menu.GUTTER, -1)
end


------------------------------ Build integration

if has_build then
  -- in the target menu, after Build and Run
  for i, row in ipairs(build.menu_actions) do
    if row.command == "build:build-and-run" then
      table.insert(build.menu_actions, i + 1, { text = "Build and Debug", command = "debug:build-and-start" })
      table.insert(build.menu_actions, i + 2, { text = "Stop Debugging", command = "debug:stop" })
      break
    end
  end
end

debug.breakpoints = breakpoints
debug.Session = Session

return debug
