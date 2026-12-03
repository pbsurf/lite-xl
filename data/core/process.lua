local function env_key(str)
  if PLATFORM == "Windows" then return str:upper() else return str end
end

---Sorts the environment variable by its key, converted to uppercase.
---This is only needed on Windows.
local function compare_env(a, b)
  return env_key(a:match("([^=]*)=")) < env_key(b:match("([^=]*)="))
end

local old_start = process.start
function process.start(command, options)
  assert(type(command) == "table" or type(command) == "string", "invalid argument #1 to process.start(), expected string or table, got "..type(command))
  assert(type(options) == "table" or type(options) == "nil", "invalid argument #2 to process.start(), expected table or nil, got "..type(options))
  if PLATFORM == "Windows" then
    if type(command) == "table" then
      -- escape the arguments into a command line string
      -- https://github.com/python/cpython/blob/48f9d3e3faec5faaa4f7c9849fecd27eae4da213/Lib/subprocess.py#L531
      local arglist = {}
      for _, v in ipairs(command) do
        local quote = #v == 0 or v:find("[\t\v\r\n ]")
        local backslash, arg = 0, {}
        for c in v:gmatch(".") do
          if     c == "\\" then backslash = backslash + 1
          elseif c == '"'  then arg[#arg+1] = string.rep("\\", backslash * 2 + 1)..'"'; backslash = 0
          else                  arg[#arg+1] = string.rep("\\", backslash) .. c;         backslash = 0 end
        end
        -- the remaining backslashes: doubled before the closing quote, else they'd escape it
        arg[#arg+1] = string.rep("\\", quote and backslash * 2 or backslash)
        if quote then arglist[#arglist+1] = '"'..table.concat(arg, "")..'"'
        else          arglist[#arglist+1] = table.concat(arg, "") end
      end
      command = table.concat(arglist, " ")
    end
  else
    command = type(command) == "table" and command or { command }
  end
  if type(options) == "table" and options.env then
    local user_env = options.env --[[@as table]]
    options.env = function(system_env)
      local final_env, envlist = {}, {}
      for k, v in pairs(system_env) do final_env[env_key(k)] = k.."="..v end
      for k, v in pairs(user_env)   do final_env[env_key(k)] = k.."="..v end
      for _, v in pairs(final_env)  do envlist[#envlist+1] = v end
      if PLATFORM == "Windows" then table.sort(envlist, compare_env) end
      return table.concat(envlist, "\0").."\0\0"
    end
  end
  return old_start(command, options)
end

---Runs `command` to its end, in a core thread, without blocking the editor: it waits for
---the output (both streams as they come, so that neither fills up and blocks the
---program), not polling where the platform can watch them. `options`: process.start's,
---and `on_stdout(chunk)` to take the output as it comes (it isn't returned then).
---@param command table|string
---@param options? process.options|{ on_stdout: fun(chunk: string) }
---@return integer? code the exit code; nil if it couldn't start (stderr says why)
---@return string stdout
---@return string stderr
function process.run(command, options)
  local core = require "core"
  local ok, proc = pcall(process.start, command, options)
  if not ok then
    return nil, "", "can't run " .. tostring(type(command) == "table" and command[1] or command) .. ": " .. tostring(proc)
  end
  local out, err = {}, {}
  local on_stdout = options and options.on_stdout or function(s) table.insert(out, s) end
  -- only a stream's own pipe is read (discarded, the parent's or the other's: reading it
  -- would fail, and a failed read terminates the process)
  local function piped(name, id) return not options or options[name] == nil or options[name] == id end
  local streams = {
    { id = process.STREAM_STDOUT, read = proc.read_stdout, take = on_stdout,
      closed = not piped("stdout", process.STREAM_STDOUT) },
    { id = process.STREAM_STDERR, read = proc.read_stderr, take = function(s) table.insert(err, s) end,
      closed = not piped("stderr", process.STREAM_STDERR) },
  }
  while not (streams[1].closed and streams[2].closed) do
    local got, waiting, unwatchable = false, {}, false
    for _, stream in ipairs(streams) do
      if not stream.closed then
        local s = stream.read(proc, 65536)
        if not s then
          stream.closed = true
        elseif s ~= "" then
          stream.take(s)
          got = true
        else
          stream.source = stream.source or proc:watch_source(stream.id)
          if stream.source then table.insert(waiting, core.watch_readable(stream.source))
          else unwatchable = true end
        end
      end
    end
    -- nothing yet: until either has some (or ends)
    if not got and #waiting + (unwatchable and 1 or 0) > 0 then
      if unwatchable then coroutine.yield(0.05) else core.wait_for(waiting) end
    end
  end
  for _, stream in ipairs(streams) do
    if stream.source then core.unwatch_readable(stream.source) end
  end
  while proc:running() do coroutine.yield(0.01) end
  return proc:returncode(), table.concat(out), table.concat(err)
end

return process
