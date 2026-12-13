local core = require "core"
local config = require "core.config"

---Runs git in the background, from core threads: output is read as it comes,
---the thread waiting on the pipe (core.watch_readable) in between, so the
---editor never blocks and an idle wait doesn't wake it.
local git = {}

---Options every command gets: output that's the same on every machine (paths
---unquoted, no colors, pager or external diff tools, default prefixes), and no
---optional locks: gitkit only reads, and the index.lock that diff and log take
---to refresh the index (in each submodule too, checking it for changes) are
---changes in .git, which gitfiles watches, so they set off its refresh, which
---sets off gitkit's, and so on.
local COMMON = {
  "-c", "core.quotePath=false", "-c", "color.ui=false", "--no-pager",
  "--no-optional-locks",
}

---The argument list for git with `args`, run in `dir`.
---@param dir string
---@param args string[]
---@return string[]
function git.command(dir, args)
  local cmd = { config.plugins.gitkit.git, "-C", dir }
  for _, a in ipairs(COMMON) do table.insert(cmd, a) end
  for _, a in ipairs(args) do table.insert(cmd, a) end
  return cmd
end

---@class gitkit.run_options
---@field on_data? fun(chunk: string) Gets stdout as it comes (then not returned)
---@field cancelled? fun(): boolean Checked between reads: true kills git
---@field max_bytes? integer Stops reading stdout after this much (git is killed)
---@field input? string Written to git's stdin, which is then closed (git must
---read all of it before it writes much, as `--contents -` does)

---Runs git with `args` in `dir`, in a core thread. Returns its output (all of
---stdout, unless options.on_data takes it), or nil and an error message: git's
---stderr, or why it couldn't run. `truncated` is true if max_bytes stopped it.
---@param dir string
---@param args string[]
---@param options? gitkit.run_options
---@return string? output, string? err, boolean? truncated
function git.run(dir, args, options)
  options = options or {}
  local ok, proc = pcall(process.start, git.command(dir, args))
  if not ok then return nil, tostring(proc) end
  if options.input then
    -- the pipe is non-blocking and can't be watched for room: a full one is
    -- retried shortly (while git reads it, so not for long)
    local input, pos = options.input, 1
    while pos <= #input do
      if options.cancelled and options.cancelled() then
        proc:kill()
        return nil, "cancelled"
      end
      local wrote, n = pcall(proc.write, proc, input:sub(pos, pos + 65535))
      if not wrote then break end -- git exited: its status says why
      pos = pos + n
      if n == 0 then coroutine.yield(0.01) end
    end
    proc:close_stream(process.STREAM_STDIN)
  end
  local out, err, size = {}, {}, 0
  local truncated = false
  while true do
    if options.cancelled and options.cancelled() then
      proc:kill()
      return nil, "cancelled"
    end
    local s = proc:read_stdout(65536)
    -- drained as we go, so that git never blocks writing to it
    local e = proc:read_stderr(65536)
    if e and e ~= "" then table.insert(err, e) end
    if not s then break end
    if s == "" then
      local source = proc:watch_source(process.STREAM_STDOUT)
      if not source then break end
      core.wait_for(core.watch_readable(source))
    else
      size = size + #s
      if options.on_data then options.on_data(s) else table.insert(out, s) end
      if options.max_bytes and size >= options.max_bytes then
        truncated = true
        proc:kill()
        break
      end
    end
  end
  while true do
    local e = proc:read_stderr(65536)
    if not e or e == "" then break end
    table.insert(err, e)
  end
  local code = proc:wait(process.WAIT_INFINITE)
  if code ~= 0 and not truncated then
    local msg = table.concat(err):gsub("%s+$", "")
    -- Windows can't open the symlinks WSL1 makes on its drives without Developer Mode
    if PLATFORM == "Windows" and msg:find('open%(".-"%): Invalid argument') then
      msg = msg .. "\n(a symlink made in WSL without Developer Mode, which Windows can't read?"
        .. " Turn Developer Mode on, then recreate it in WSL: rm it, git checkout -- it)"
    end
    return nil, msg ~= "" and msg or ("git exited with " .. tostring(code))
  end
  return table.concat(out), nil, truncated
end

---The top directory of the repository `path` (a file or directory) is in, or
---nil and why not. In a core thread. The root is named as `path` reaches it:
---git names its real path, which differs when `path` goes through a symlink.
---@param path string
---@return string? root, string? err
function git.get_root(path)
  local info = system.get_file_info(path)
  local dir = path
  if not info or info.type ~= "dir" then dir = path:match("^(.*)[/\\][^/\\]*$") or path end
  local out, err = git.run(dir, { "rev-parse", "--show-toplevel", "--show-prefix" })
  if not out then return nil, err end
  local top, prefix = out:match("^([^\n]+)\n([^\n]*)")
  if not top then return nil, "git rev-parse: unexpected output" end
  if PLATFORM == "Windows" then
    top, prefix = top:gsub("/", "\\"), prefix:gsub("/", "\\")
  end
  if dir == top or dir:sub(1, #top + 1) == top .. PATHSEP then return top end
  -- dir is `prefix` (empty at the top) below the root, as dir names it
  prefix = prefix:gsub("[/\\]$", "")
  if prefix == "" then
    -- git also gives an empty prefix outside the work tree: dir must be top
    if system.absolute_path(dir) == system.absolute_path(top) then return dir end
  elseif dir:sub(-#prefix - 1) == PATHSEP .. prefix then
    return dir:sub(1, -#prefix - 2)
  end
  return nil, string.format("%s is outside its repository's work tree, %s"
    .. " (core.worktree names another path?)", dir, top)
end

---`path`, an absolute path in `root`'s repository, relative to it with /
---separators, as git names it.
---@param root string
---@param path string
---@return string
function git.relative_path(root, path)
  local rel = path:sub(#root + 2)
  if PATHSEP ~= "/" then rel = rel:gsub("\\", "/") end
  return rel
end

---The absolute path of `rel`, a path in `root`'s repository as git names it.
---@param root string
---@param rel string
---@return string
function git.absolute_path(root, rel)
  if PATHSEP ~= "/" then rel = rel:gsub("/", PATHSEP) end
  return root .. PATHSEP .. rel
end

return git
