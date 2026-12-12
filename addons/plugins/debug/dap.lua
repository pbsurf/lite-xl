local core = require "core"
local common = require "core.common"
local Object = require "core.object"
local json = require "libraries.json"

---The Debug Adapter Protocol backend: a debug adapter (debugpy, lldb-dap,
---gdb's `-i=dap`...) run with DAP on its stdin and stdout (Content-Length
---framed JSON, as LSP's). Requests carry a sequence number their response
---comes back with, so they can be in flight together; the reader thread
---sleeps until the adapter writes (process:watch_source).
---
---What differs from adapter to adapter (the command, the launch request's
---arguments, the order of launching and configuring) is in `Dap.adapters`;
---config.plugins.debug.dap_adapters adds to or overrides them.
---
---The program runs in the Program tab's pty: adapters that can, start it with
---a runInTerminal request (debugpy, lldb-dap), which is answered by running it
---on that pty as its controlling terminal (so Ctrl-C reaches it); gdb is
---told to use it (`set inferior-tty`). Otherwise its output comes as output
---events, passed on as "target" output, as gdb's backend does without a pty.
---
---Implements the backend interface described in plugins.debug.session.
---@class debug.dap : core.object
local Dap = Object:extend()

Dap.name = "dap"

-- most variables listed (a big list's or dict's)
local MAX_CHILDREN = 500

-- the arguments of launch_options as a list of strings
local function list(t)
  local l = {}
  for _, v in ipairs(t or {}) do table.insert(l, tostring(v)) end
  return l
end

---@class debug.dap_adapter
---@field command fun(opts: debug.launch_options): string[] the adapter's command line
---@field id? string DAP's adapterID
---@field launch fun(opts: debug.launch_options, tty?: string): table the launch request's arguments
---@field setup? fun(dap: debug.dap, opts: debug.launch_options, tty?: string) after initialize, before configuring
---@field configure_before_launch? boolean the adapter starts the program at launch (gdb 15's
---  does not wait for configurationDone): breakpoints go first, launch at run()
---@field hit_condition fun(n: integer): string a hitCondition stopping from the nth hit on

---The adapters known by name (launch_options.adapter).
---@type table<string, debug.dap_adapter>
Dap.adapters = {
  -- Python's: debugpy's adapter, run by the interpreter it's installed in
  -- (launch_options.python), which also runs the program
  debugpy = {
    id = "debugpy",
    command = function(opts) return { opts.python or "python3", "-m", "debugpy.adapter" } end,
    launch = function(opts, tty)
      return {
        program = opts.program, module = opts.module, args = list(opts.arguments), cwd = opts.cwd,
        env = opts.env and next(opts.env) and opts.env or nil, python = opts.python and { opts.python } or nil,
        console = tty and "integratedTerminal" or "internalConsole",
        stopOnEntry = opts.stop_at_entry or nil,
        -- a function's return value shows as "(return) name" in its caller's locals
        showReturnValue = true,
      }
    end,
    -- (a bare number would stop on that hit only)
    hit_condition = function(n) return ">=" .. n end,
  },
  -- gdb's own DAP (gdb 14+, with Python); program output as output events,
  -- unless on a pty
  gdb = {
    id = "gdb",
    command = function(opts)
      local args = { opts.debugger or "gdb", "-i=dap", "-q", "-nx" }
      for _, a in ipairs(opts.debugger_arguments or {}) do table.insert(args, a) end
      return args
    end,
    configure_before_launch = true,
    setup = function(dap, opts, tty)
      local commands = { "set debuginfod enabled off", "set confirm off" }
      -- (launch's env would replace the whole environment)
      for name, value in pairs(opts.env or {}) do table.insert(commands, "set environment " .. name .. "=" .. value) end
      if tty then table.insert(commands, "set inferior-tty " .. tty) end
      for _, glob in ipairs(opts.skip_files or {}) do table.insert(commands, "skip -gfi " .. glob) end
      for _, c in ipairs(opts.commands or {}) do table.insert(commands, c) end
      dap:run_commands(commands)
    end,
    launch = function(opts)
      return {
        program = opts.program, args = list(opts.arguments), cwd = opts.cwd,
        stopAtBeginningOfMainSubprogram = opts.stop_at_entry or nil,
      }
    end,
    -- (gdb's is an ignore count)
    hit_condition = function(n) return tostring(n - 1) end,
  },
  -- LLVM's (lldb-vscode before LLVM 18); apt's is lldb-dap-<version>
  ["lldb-dap"] = {
    id = "lldb-dap",
    command = function(opts)
      local args = { opts.debugger or "lldb-dap" }
      for _, a in ipairs(opts.debugger_arguments or {}) do table.insert(args, a) end
      return args
    end,
    launch = function(opts, tty)
      local env = {}
      for name, value in pairs(opts.env or {}) do table.insert(env, name .. "=" .. value) end
      return {
        program = opts.program, args = list(opts.arguments), cwd = opts.cwd, env = #env > 0 and env or nil,
        stopOnEntry = opts.stop_at_entry or nil, runInTerminal = tty ~= nil or nil,
        preRunCommands = opts.commands and #opts.commands > 0 and opts.commands or nil,
      }
    end,
    hit_condition = function(n) return tostring(n - 1) end,
  },
}

---@param on_event fun(name: string, data: table) called from the reader thread;
---must not block (start a thread for requests)
function Dap:new(on_event)
  self.on_event = on_event
  self.next_seq = 1
  -- seq -> callback(success, body, message)
  self.pending = {}
  -- what the views may rely on: completed by the adapter's capabilities
  self.capabilities = { pause = true, run_to = true, step_out = true, evaluate = true, threads = true, watch = true }
  -- file -> the specs last set (set_breakpoints)
  self.specs = {}
  -- breakpoint id -> { file, line } (the spec's line), for breakpoint events
  self.breakpoint_ids = {}
  -- the temporary breakpoint of run_to: { file, line, id }
  self.temp = nil
  -- thread id -> level -> frame id, for the stop (new_stop clears it)
  self.frame_ids = {}
  -- the thread that last stopped (continue and pause need one)
  self.thread_id = nil
  -- step_out from a frame above the innermost: the steps out still to make
  self.steps_out_left = 0
  -- processes started for the adapter (runInTerminal): kept, or they'd be
  -- killed when collected
  self.terminal_procs = {}
  self.stderr = ""
end

---The DAP error of a failed response: its message, or its body's error's
---format with its variables.
local function error_message(message, body)
  local err = body and body.error
  if type(err) == "table" and err.format then
    return (err.format:gsub("{([%w_]+)}", function(name)
      return err.variables and err.variables[name] or "{" .. name .. "}"
    end))
  end
  return message or "error"
end

local function write_all(proc, data)
  while #data > 0 do
    local n = proc:write(data)
    if not n then return false end
    data = data:sub(n + 1)
    if #data > 0 then coroutine.yield(0.01) end
  end
  return true
end

function Dap:write(message)
  local body = json.encode(message)
  if self.log then self.log("> " .. body) end
  local data = "Content-Length: " .. #body .. "\r\n\r\n" .. body
  if coroutine.isyieldable() then return write_all(self.proc, data) end
  return self.proc:write(data) == #data
end

---Sends a request; `callback(success, body, message)` gets its response,
---called by the reader (before the events that follow it are handled).
---@param command string
---@param arguments? table (not an empty one: it would be encoded as [])
---@param callback? fun(success: boolean, body?: table, message?: string)
function Dap:send(command, arguments, callback)
  if not self.proc then
    if callback then callback(false, nil, self.adapter_name .. " isn't running") end
    return
  end
  local seq = self.next_seq
  self.next_seq = seq + 1
  self.pending[seq] = callback or false
  self:write({ seq = seq, type = "request", command = command, arguments = arguments })
end

---Sends a request and waits for its response, in a core thread.
---@return table? body ({} for a response without one), nil for an error
---@return string? error
function Dap:request(command, arguments, on_response)
  assert(require("plugins.debug.session").in_core_thread(), "Dap:request needs a core thread")
  local waiter = {}
  self:send(command, arguments, function(success, body, message)
    waiter.done, waiter.body = true, success and (body or {}) or nil
    waiter.err = not success and error_message(message, body) or nil
    if on_response and success then on_response(waiter.body) end
    core.wake(waiter)
  end)
  while not waiter.done do core.wait_for({ waiter }) end
  return waiter.body, waiter.err
end

-- a reverse request's response
function Dap:respond(request, success, body, message)
  self:write({ seq = 0, type = "response", request_seq = request.seq, command = request.command,
    success = success, body = body, message = message })
end

---Runs console commands (gdb's or lldb's, as its REPL takes them),
---reporting those that fail.
---@param commands string[]
function Dap:run_commands(commands)
  for _, command in ipairs(commands) do
    local _, err = self:request("evaluate", { expression = command, context = "repl" })
    if err then self.on_event("output", { category = "log", text = command .. ": " .. err .. "\n" }) end
  end
end

---Starts the adapter (`args`) and reads what it writes: messages on stdout,
---its errors on stderr (logged).
function Dap:spawn(args, opts)
  local ok, proc = pcall(process.start, args, { cwd = opts.cwd })
  if not ok then return nil, "can't start " .. args[1] .. ": " .. tostring(proc) end
  self.proc = proc
  core.add_thread(function() self:read_loop(proc) end)
  core.add_thread(function() self:read_stderr(proc) end)
  return true
end

---The adapter of launch options: theirs (a name, or a table), else debugpy's
---for a Python program, gdb's otherwise.
---@param opts debug.launch_options
---@return debug.dap_adapter?
---@return string name
function Dap.get_adapter(opts)
  local adapter = opts.adapter
  if type(adapter) == "table" then return adapter, adapter.id or "adapter" end
  local name = adapter or ((opts.module or opts.program and opts.program:find("%.pyw?$")) and "debugpy") or "gdb"
  local conf = require("core.config").plugins.debug.dap_adapters or {}
  local a = conf[name] or Dap.adapters[name]
  if a and conf[name] and Dap.adapters[name] then a = common.merge(Dap.adapters[name], conf[name]) end
  return a, name
end

---Starts the adapter and launches the program, which waits for
---configuration (breakpoints) and run().
---@param opts debug.launch_options
---@return boolean? ok
---@return string? error
function Dap:start(opts)
  local adapter, name = Dap.get_adapter(opts)
  if not adapter then return nil, "no debug adapter " .. name end
  self.adapter, self.adapter_name, self.opts = adapter, name, opts
  local started, err = self:spawn(adapter.command(opts), opts)
  if not started then return nil, err end

  local caps
  caps, err = self:request("initialize", {
    clientID = "lite-xl", clientName = "Lite XL", adapterID = adapter.id or name,
    pathFormat = "path", linesStartAt1 = true, columnsStartAt1 = true,
    supportsVariableType = true, supportsRunInTerminalRequest = opts.tty ~= nil,
    locale = "en",
  })
  if not caps then return nil, self:failure(err) end
  self.adapter_capabilities = caps
  self.capabilities.conditions = caps.supportsConditionalBreakpoints and caps.supportsHitConditionalBreakpoints
  if adapter.setup then adapter.setup(self, opts, opts.tty) end

  self.launch_arguments = common.merge(adapter.launch(opts, opts.tty), opts.configuration)
  if not adapter.configure_before_launch then
    -- answered once configured (configurationDone), with initialized before that
    self.launching = {}
    local launching = self.launching
    self:send(opts.request or "launch", self.launch_arguments, function(success, body, message)
      launching.done, launching.err = true, not success and error_message(message, body) or nil
      core.wake(launching)
    end)
  end
  while not self.initialized and not (self.launching and self.launching.done) and self.proc do
    core.wait_for({ self, self.launching })
  end
  if self.launching and self.launching.err then return nil, self.launching.err end
  if not self.proc then return nil, self:failure(self.adapter_name .. " exited") end
  return true
end

-- an error, with what the adapter wrote on stderr (why it couldn't start:
-- debugpy not installed...)
function Dap:failure(err)
  local stderr = self.stderr:gsub("%s+$", "")
  if stderr ~= "" then
    local last = stderr:match("([^\n]*)$")
    return err .. ": " .. last
  end
  return err
end

---Runs the program: until a breakpoint, or stopped at its entry (as launched).
function Dap:run()
  local adapter = self.adapter
  -- stopping on exceptions as the adapter does by default (debugpy: uncaught
  -- ones), as VS Code asks
  local filters = {}
  for _, f in ipairs(self.adapter_capabilities.exceptionBreakpointFilters or {}) do
    if f.default then table.insert(filters, f.filter) end
  end
  if #filters > 0 then self:request("setExceptionBreakpoints", { filters = filters }) end
  if adapter.configure_before_launch then
    local _, err = self:request(self.opts.request or "launch", self.launch_arguments)
    if err then return nil, err end
  end
  local running = function()
    if not self.stopped_once then self.on_event("running", {}) end
  end
  if self.adapter_capabilities.supportsConfigurationDoneRequest then
    local _, err = self:request("configurationDone", nil, running)
    if err then return nil, err end
  else
    running()
  end
  local launching = self.launching
  if launching then
    while not launching.done do core.wait_for({ launching }) end
    if launching.err then return nil, launching.err end
  end
  return true
end

function Dap:read_loop(proc)
  local buffer = ""
  while true do
    local chunk = proc:read_stdout(65536)
    if not chunk then break end
    if chunk == "" then
      local source = proc:watch_source(process.STREAM_STDOUT)
      if not source then break end
      core.wait_for(core.watch_readable(source))
    else
      buffer = buffer .. chunk
      while true do
        local header_end = buffer:find("\r\n\r\n", 1, true)
        if not header_end then break end
        local length = tonumber(buffer:sub(1, header_end):match("Content%-Length:%s*(%d+)"))
        if not length then
          -- not a message: skip the header
          buffer = buffer:sub(header_end + 4)
        else
          if #buffer < header_end + 3 + length then break end
          local body = buffer:sub(header_end + 4, header_end + 3 + length)
          buffer = buffer:sub(header_end + 4 + length)
          if self.log then self.log("< " .. body) end
          local ok, message = pcall(json.decode, body)
          if ok and type(message) == "table" then
            local handled, err = pcall(self.on_message, self, message)
            if not handled then core.error("debug: %s", err) end
          else
            core.error("debug: bad message from %s: %s", self.adapter_name, message)
          end
        end
      end
    end
  end
  self.proc = nil
  core.wake(self)
  -- requests waiting for responses won't get any
  local pending = self.pending
  self.pending = {}
  for _, callback in pairs(pending) do
    if callback then callback(false, nil, self.adapter_name .. " exited") end
  end
  -- (the program run in the terminal ends with the adapter)
  for _, p in ipairs(self.terminal_procs) do
    if p:running() then p:terminate() end
  end
  self.on_event("ended", { code = proc:returncode() })
end

function Dap:read_stderr(proc)
  while true do
    local chunk = proc:read_stderr(65536)
    if not chunk then break end
    if chunk == "" then
      local source = proc:watch_source(process.STREAM_STDERR)
      if not source then break end
      core.wait_for(core.watch_readable(source))
    else
      self.stderr = (self.stderr .. chunk):sub(-4096)
      self.on_event("output", { category = "log", text = chunk })
    end
  end
end

function Dap:on_message(message)
  if message.type == "response" then
    local callback = self.pending[message.request_seq]
    self.pending[message.request_seq] = nil
    if callback then callback(message.success, message.body, message.message) end
  elseif message.type == "event" then
    self:on_dap_event(message.event, message.body or {})
  elseif message.type == "request" then
    self:on_reverse_request(message)
  end
end

-- what a stop is called, from its reason
local DESCRIPTIONS = {
  step = "Step", breakpoint = "Breakpoint", pause = "Paused", entry = "Entry", ["goto"] = "Goto",
  ["function breakpoint"] = "Function breakpoint", ["data breakpoint"] = "Watchpoint",
  ["instruction breakpoint"] = "Instruction breakpoint",
}

-- DAP's reasons as gdb's (session.lua's)
local REASONS = { step = "end-stepping-range", breakpoint = "breakpoint-hit", ["function breakpoint"] = "breakpoint-hit" }

function Dap:on_dap_event(event, body)
  if event == "initialized" then
    self.initialized = true
    core.wake(self)
  elseif event == "stopped" then
    self.stopped_once = true
    self.thread_id = body.threadId or self.thread_id
    self:on_stopped(body)
  elseif event == "continued" then
    self.on_event("running", { thread_id = body.threadId })
  elseif event == "exited" then
    -- (killed by the disconnect of terminate(): stopped, not exited)
    if self.disconnecting then return end
    self.exited = true
    self.on_event("exited", { code = body.exitCode or 0 })
  elseif event == "terminated" then
    -- the program ended (without an exited event, when killed): end the adapter
    if not self.exited and not self.disconnecting then
      self.exited = true
      self.on_event("exited", { code = 0, description = "ended" })
    end
  elseif event == "output" then
    local category = body.category or "console"
    if category == "telemetry" then return end
    -- the program's (without a terminal) as gdb's target output
    if category == "stdout" or category == "stderr" then category = "target" end
    self.on_event("output", { category = category, text = body.output or "" })
  elseif event == "breakpoint" then
    local bp = body.breakpoint or {}
    local at = bp.id and self.breakpoint_ids[bp.id]
    if at and body.reason ~= "removed" then
      self.on_event("breakpoint", { file = at[1], line = at[2], actual = bp.line or at[2],
        verified = bp.verified, message = bp.message })
    end
  end
end

---A stop: passed on as the session takes it, except the steps of a step out
---of several frames (continued), and after a step out, once the function's
---return value is known (an adapter's "(return) f" variable: debugpy's).
function Dap:on_stopped(body)
  local reason = body.reason or "pause"
  local data = {
    reason = REASONS[reason] or reason,
    description = body.description or DESCRIPTIONS[reason] or (reason:sub(1, 1):upper() .. reason:sub(2)),
    thread_id = self.thread_id,
  }
  if reason == "exception" then
    data.description = body.text and ("Exception: " .. body.text) or body.description or "Exception"
    data.signal = body.text
  end
  local temp = self.temp
  if temp then
    self.temp = nil
    for _, id in ipairs(body.hitBreakpointIds or {}) do
      if id == temp.id then data.description = "Reached line" end
    end
    -- the file's breakpoints without it
    core.add_thread(function() self:set_breakpoints(temp[1], self.specs[temp[1]] or {}) end)
  end
  local stepping_out = self.stepping_out
  self.stepping_out = nil
  if reason == "step" and stepping_out then
    if self.steps_out_left > 0 then
      self.steps_out_left = self.steps_out_left - 1
      self.stepping_out = true
      self:send("stepOut", { threadId = self.thread_id })
      return
    end
    data.reason = "function-finished"
    data.description = "Stepped out"
    core.add_thread(function()
      local value = self:return_value(data.thread_id)
      if value then
        data.return_value = value
        data.description = "Returned " .. value
      end
      self.on_event("stopped", data)
    end)
    return
  end
  self.steps_out_left = 0
  self.on_event("stopped", data)
end

---The return value an adapter shows among the innermost frame's variables
---after a step out: debugpy's "(return) f", lldb's and gdb's return values.
function Dap:return_value(thread_id)
  local body = self:request("stackTrace", { threadId = thread_id, startFrame = 0, levels = 1 })
  local frame = body and body.stackFrames and body.stackFrames[1]
  if not frame then return nil end
  local scopes = self:request("scopes", { frameId = frame.id })
  for _, scope in ipairs(scopes and scopes.scopes or {}) do
    if not scope.expensive and (scope.variablesReference or 0) > 0 then
      local vars = self:request("variables", { variablesReference = scope.variablesReference })
      for _, v in ipairs(vars and vars.variables or {}) do
        local name = (v.name or ""):lower()
        if name:find("^%(return%)") or name:find("^return value") or name:find("^%(return value%)") then
          return v.value
        end
      end
    end
  end
end

---Reverse requests: runInTerminal (the program on the Program tab's pty).
function Dap:on_reverse_request(request)
  if request.command == "runInTerminal" then
    local args = request.arguments or {}
    local tty = self.opts.tty
    if not tty then return self:respond(request, false, nil, "no terminal") end
    -- on the pty as its stdin, out and err, and its controlling terminal
    -- (setsid -c), so Ctrl-C reaches it
    local cmd = { "sh", "-c", 'exec setsid -c "$@" <"$0" >"$0" 2>&1', tty }
    for _, a in ipairs(args.args or {}) do table.insert(cmd, a) end
    local env = {}
    for k, v in pairs(args.env or {}) do
      if type(v) == "string" then env[k] = v end
    end
    local ok, proc = pcall(process.start, cmd, { cwd = args.cwd, env = env,
      stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD })
    if not ok then return self:respond(request, false, nil, tostring(proc)) end
    table.insert(self.terminal_procs, proc)
    self:respond(request, true, { processId = proc:pid() })
  else
    self:respond(request, false, nil, "not supported: " .. tostring(request.command))
  end
end

---Makes the file's breakpoints these (all at once: DAP's setBreakpoints
---replaces a file's), with run_to's temporary one if it's in the file.
---@param file string absolute
---@param specs { line: integer, condition?: string, hit_count?: integer }[]
---@return debug.breakpoint_result[]
function Dap:set_breakpoints(file, specs)
  self.specs[file] = specs
  local wanted = {}
  local temp = self.temp
  local temp_index
  for _, spec in ipairs(specs) do
    if temp and temp[1] == file and temp[2] == spec.line then temp = nil end
    table.insert(wanted, {
      line = spec.line, condition = spec.condition,
      hitCondition = spec.hit_count and self.adapter.hit_condition(spec.hit_count) or nil,
    })
  end
  if temp and temp[1] == file then
    table.insert(wanted, { line = temp[2] })
    temp_index = #wanted
  end
  local body, err = self:request("setBreakpoints", { source = { path = file }, breakpoints = wanted })
  local results = {}
  local got = body and body.breakpoints or {}
  for i, spec in ipairs(specs) do
    local bp = got[i] or {}
    if bp.id then self.breakpoint_ids[bp.id] = { file, spec.line } end
    table.insert(results, { line = spec.line, actual = bp.line or spec.line,
      verified = bp.verified == true, message = bp.message or (not body and err or nil) })
  end
  if temp_index and got[temp_index] and self.temp then self.temp.id = got[temp_index].id end
  return results
end

-- a request making the program run: "running" as its response comes (before
-- the stop it may be followed by)
function Dap:resume(command, arguments)
  return self:request(command, arguments, function() self.on_event("running", {}) end)
end

function Dap:continue() return self:resume("continue", { threadId = self.thread_id or 0 }) end

function Dap:pause()
  local thread_id = self.thread_id
  if not thread_id then
    local threads = self:threads()
    thread_id = threads and threads[1] and threads[1].id or 0
  end
  return self:request("pause", { threadId = thread_id })
end

function Dap:step_over(thread_id) return self:resume("next", { threadId = thread_id or self.thread_id }) end
function Dap:step_into(thread_id) return self:resume("stepIn", { threadId = thread_id or self.thread_id }) end

---Runs until the frame at `level` returns: a step out, and as many more as
---there are frames inside it.
function Dap:step_out(thread_id, level)
  self.steps_out_left = level or 0
  self.stepping_out = true
  local ok, err = self:resume("stepOut", { threadId = thread_id or self.thread_id })
  if not ok then self.stepping_out, self.steps_out_left = nil, 0 end
  return ok, err
end

---Before run: a temporary breakpoint to run to.
function Dap:run_to_start(file, line)
  self.temp = { file, line }
  self:set_breakpoints(file, self.specs[file] or {})
  return true
end

function Dap:run_to(file, line)
  self.temp = { file, line }
  self:set_breakpoints(file, self.specs[file] or {})
  return self:continue()
end

---Ends the adapter and the program.
function Dap:terminate()
  if not self.proc then return false end
  local proc = self.proc
  core.add_thread(function()
    if self.initialized or self.launching then
      self.disconnecting = not self.exited
      self:request("disconnect", { terminateDebuggee = true })
    end
    local deadline = system.get_time() + 2
    while proc:running() and system.get_time() < deadline do coroutine.yield(0.05) end
    if proc:running() then proc:kill() end
  end)
  return true
end

---The thread's frames, innermost first.
---@param thread_id integer
---@param limit integer
---@return debug.frame[]?
---@return string? error
function Dap:stack(thread_id, limit)
  local body, err = self:request("stackTrace", { threadId = thread_id, startFrame = 0, levels = limit })
  if not body then return nil, err end
  local ids = {}
  self.frame_ids[thread_id] = ids
  local frames = {}
  for i, f in ipairs(body.stackFrames or {}) do
    local path = f.source and f.source.path
    ids[i - 1] = f.id
    table.insert(frames, {
      level = i - 1, name = f.name or "??",
      file = path, line = path and f.line and f.line > 0 and f.line or nil,
      addr = f.instructionPointerReference,
      -- (a module's, or a source the adapter only has by reference)
      from = not path and f.source and f.source.name or nil,
    })
  end
  return frames
end

-- the DAP frame id of a thread's frame, its stack fetched if it wasn't
function Dap:frame_id(thread_id, level)
  if not thread_id or not level then return nil end
  local ids = self.frame_ids[thread_id]
  if not ids or not ids[level] then
    self:stack(thread_id, level + 1)
    ids = self.frame_ids[thread_id]
  end
  return ids and ids[level]
end

---Forgets the frames of the stop before (the session calls it as it stops again).
function Dap:new_stop()
  self.frame_ids = {}
end

---A frame's scopes: { name, ref }.
function Dap:scopes(thread_id, level)
  local frame_id = self:frame_id(thread_id, level)
  if not frame_id then return {} end
  local body = self:request("scopes", { frameId = frame_id })
  local scopes = {}
  for _, s in ipairs(body and body.scopes or {}) do
    if (s.variablesReference or 0) > 0 then table.insert(scopes, { name = s.name, ref = s.variablesReference }) end
  end
  return scopes
end

local function variable_of(name, v)
  return { name = name, value = v.value or v.result, type = v.type ~= "" and v.type or nil,
    ref = (v.variablesReference or 0) > 0 and v.variablesReference or nil }
end

---A scope's or a variable's variables.
---@param ref integer
---@return debug.variable[]?
---@return string? error
function Dap:variables(ref)
  local body, err = self:request("variables", { variablesReference = ref })
  if not body then return nil, err end
  local vars = {}
  for i, v in ipairs(body.variables or {}) do
    if i > MAX_CHILDREN then
      table.insert(vars, { name = "...", value = "more not shown" })
      break
    end
    table.insert(vars, variable_of(v.name, v))
  end
  return vars
end

---The threads.
---@return debug.thread[]?
function Dap:threads()
  local body, err = self:request("threads")
  if not body then return nil, err end
  local threads = {}
  for _, t in ipairs(body.threads or {}) do table.insert(threads, { id = t.id, name = t.name }) end
  return threads
end

function Dap:eval(expression, thread_id, level)
  return self:request("evaluate", { expression = expression, context = "watch",
    frameId = self:frame_id(thread_id, level) })
end

---An expression's value in a frame.
function Dap:evaluate(expression, thread_id, level)
  local body, err = self:eval(expression, thread_id, level)
  if not body then return nil, err end
  return body.result
end

---An expression to watch, as a variable that unfolds.
function Dap:watch(expression, thread_id, level)
  local body, err = self:eval(expression, thread_id, level)
  if not body then return nil, err end
  return variable_of(expression, body)
end

return Dap
