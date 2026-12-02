local core = require "core"
local common = require "core.common"
local mi = require "plugins.debug.mi"
local Gdb = require "plugins.debug.gdb"

---The Windows debugger engine backend: dbgeng.dll (cdb's and WinDbg's), run
---by dbgeng-mi.exe (dbgeng-mi.cpp, built beside the add-on's native modules),
---which takes gdb/MI-like commands and answers as gdb does, so this is gdb's
---backend for the most part. The program's output comes through a pipe, as
---"target" output. Values come from the debugger data model (dx's), so
---natvis views (the STL's) show; expressions are C++.
---
---Implements the backend interface described in plugins.debug.session.
---@class debug.dbgeng : debug.gdb
local Dbgeng = Gdb:extend()

Dbgeng.name = "dbgeng"

Dbgeng.capabilities = { pause = true, run_to = true, step_out = true, evaluate = true, threads = true, watch = true,
  function_lines = true, conditions = true, input = true }

---dbgeng-mi.exe: beside the debug add-on's native parts, in an add-on
---directory of package.cpath (the build's addons, or the user dir's).
---@return string?
function Dbgeng.find_helper()
  for template in package.cpath:gmatch("[^;]+") do
    local dir = template:match("^(.-)%?")
    if dir then
      local path = dir .. "plugins" .. PATHSEP .. "debug" .. PATHSEP .. "dbgeng-mi.exe"
      if system.get_file_info(path) then return path end
    end
  end
end

---The Debugging Tools for Windows' directory (newer than Windows' own
---dbgeng.dll, with natvis files and symsrv), if installed.
---@return string?
function Dbgeng.find_engine()
  for _, var in ipairs({ "ProgramFiles(x86)", "ProgramFiles" }) do
    local root = os.getenv(var)
    if root then
      local dir = root .. "\\Windows Kits\\10\\Debuggers\\x64"
      if system.get_file_info(dir .. "\\dbgeng.dll") then return dir end
    end
  end
end

---The symbol path without one configured: _NT_SYMBOL_PATH's (the engine
---reads it), else Microsoft's symbol server, cached in the user's local
---app data (as WinDbg's sym directory).
---@return string?
function Dbgeng.default_symbol_path()
  if os.getenv("_NT_SYMBOL_PATH") then return nil end
  local cache = (os.getenv("LOCALAPPDATA") or os.getenv("TEMP") or ".") .. "\\dbg\\sym"
  return "srv*" .. cache .. "*https://msdl.microsoft.com/download/symbols"
end

local descriptions = {
  ["breakpoint-hit"] = "Breakpoint",
  ["end-stepping-range"] = "Step",
  ["function-finished"] = "Stepped out",
  ["interrupted"] = "Paused",
}

function Dbgeng:on_record(rec)
  if rec.type == "exec" and rec.class == "stopped" then
    local r = rec.results
    if r.reason == "exited" then
      self.exited = true
      self.on_event("exited", { code = math.tointeger(tonumber(r["exit-code"])) or 0, description = r.description })
    else
      local description = r.description or descriptions[r.reason] or r.reason
      if r.reason == "breakpoint-hit" and r.disp == "del" then description = "Reached line" end
      self.on_event("stopped", {
        reason = r.reason, description = description,
        thread_id = tonumber(r["thread-id"]), frame = Gdb.frame_of(r.frame),
        signal = r["signal-name"],
      })
    end
    return
  end
  return Gdb.on_record(self, rec)
end

---Starts dbgeng-mi on the program, stopped at its initial break.
---@param opts debug.launch_options
function Dbgeng:start(opts)
  local helper = Dbgeng.find_helper()
  if not helper then return nil, "dbgeng-mi.exe isn't built (it's built with the editor, on Windows)" end
  local args = { helper }
  local engine = opts.engine_dir or Dbgeng.find_engine()
  if engine then
    table.insert(args, "--engine")
    table.insert(args, engine)
  end
  local symbol_path = opts.symbol_path or Dbgeng.default_symbol_path()
  if symbol_path then
    table.insert(args, "--symbol-path")
    table.insert(args, symbol_path)
  end
  if opts.new_console then table.insert(args, "--new-console") end
  for _, a in ipairs(opts.debugger_arguments or {}) do table.insert(args, a) end
  table.insert(args, "--")
  table.insert(args, opts.program)
  for _, a in ipairs(opts.arguments or {}) do table.insert(args, a) end
  local ok, proc = pcall(process.start, args, {
    cwd = opts.cwd, env = opts.env, stderr = process.REDIRECT_STDOUT,
  })
  if not ok then return nil, "can't start " .. helper .. ": " .. tostring(proc) end
  self.proc = proc
  core.add_thread(function() self:read_loop() end)

  for _, glob in ipairs(opts.skip_files or {}) do self:ask("-lite-skip-file " .. mi.quote(glob)) end
  local res, err = self:ask("-lite-launch")
  if not res then return nil, err end
  for _, command in ipairs(opts.commands or {}) do
    local done, cerr = self:cli(command)
    if not done then self.on_event("output", { category = "log", text = command .. ": " .. cerr .. "\n" }) end
  end
  return true
end

-- (its threads are named by their system ids, which aren't 0)
local function thread_frame(thread_id, level)
  return " --thread " .. (thread_id or 0) .. (level and (" --frame " .. level) or "")
end

function Dbgeng:new_stop()
  -- the helper drops its references as the program runs
  self.refs = {}
end

-- a variable from the helper's: its ref (the helper's) as one of ours
function Dbgeng:variable_of(v)
  local var = { name = v.name, value = v.value, type = v.type }
  if v.ref then var.ref = self:make_ref({ kind = "var", id = v.ref, name = v.name }) end
  return var
end

function Dbgeng:variables(ref)
  local t = self.refs[ref]
  if not t then return nil, "stale reference" end
  local res, err
  if t.kind == "scope" then
    res, err = self:ask("-lite-variables" .. thread_frame(t.thread, t.level) .. (t.args and " --arguments" or ""))
  else
    -- (the name, for what a pointer points to: *name)
    res, err = self:ask("-lite-children " .. t.id .. " " .. mi.quote(t.name))
  end
  if not res then return nil, err end
  local vars = {}
  for _, v in ipairs(res.variables or res.children or {}) do table.insert(vars, self:variable_of(v)) end
  if res.has_more == "1" then table.insert(vars, { name = "...", value = "more not shown" }) end
  return vars
end

function Dbgeng:watch(expression, thread_id, level)
  local res, err = self:ask("-lite-evaluate" .. thread_frame(thread_id, level) .. " " .. mi.quote(expression))
  if not res then return nil, err end
  return self:variable_of(res.variable)
end

function Dbgeng:evaluate(expression, thread_id, level)
  local res, err = self:ask("-data-evaluate-expression" .. thread_frame(thread_id, level) .. " " .. mi.quote(expression))
  if not res then return nil, err end
  return res.value
end

function Dbgeng:function_lines(thread_id, level)
  local res, err = self:ask("-lite-function-lines" .. thread_frame(thread_id, level))
  if not res then return nil, err end
  return res.file, tonumber(res.first), tonumber(res.last)
end

---Text typed for the program (its stdin, a pipe).
function Dbgeng:input(text)
  self:send("-lite-input " .. mi.quote(text))
end

-- unused here
function Dbgeng:shorten_types() end

return Dbgeng
