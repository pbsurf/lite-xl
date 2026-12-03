-- mod-version:3
-- Plugin manager: installs, uninstalls and upgrades add-ons with lpm, and turns plugins
-- on and off (core.set_plugin_enabled). lpm is lite-xl's own (`lite-xl lpm`, with the
-- system's curl, tar and git) unless config.plugins.plugin_manager.lpm names an lpm
-- executable. Commands: plugin-manager:show (the list), :install, :uninstall, :enable,
-- :disable, :upgrade, :refresh, :add-repository, :remove-repository,
-- :install-config-addons.
--
-- The add-ons in opt-in add-on directories (lite-xl's own data/addons: ours, shipped with
-- it) are "included": turned on and off, never installed. config.addons ids found nowhere
-- (upstream's) are installed after asking, at the start.
--
-- The sources (lpm's repositories) are lpm's own list, which add-repository and
-- remove-repository change, unless config.plugins.plugin_manager.repositories gives them:
-- then the list is made to match it at each refresh. lpm keeps its settings (the sources,
-- what it installed) in USERDIR/lpm, apart from other user dirs' and the lpm command's.
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"

config.plugins.plugin_manager = common.merge({
  -- an lpm executable to use instead of lite-xl's own (nil: `lite-xl lpm`)
  lpm = nil,
  -- libraries in the list and the install command's choices (plugins and colors always)
  show_libraries = false,
  -- the sources of add-ons, first first (an add-on in several comes from the first): lpm
  -- repositories, as `lpm repo add` takes them: "https://github.com/owner/repo.git:branch"
  -- (or :commit; without, the default branch), or a directory. nil: lpm's list as it is.
  repositories = nil,
}, config.plugins.plugin_manager)


local PluginManager = {
  ---add-ons lpm knows (`lpm list`), by id; nil until the first refresh
  ---@type table<string, table>?
  addons = nil,
  ---repositories (`lpm repo list`)
  ---@type table[]?
  repositories = nil,
  ---the error of the last refresh, if it failed
  error = nil,
  ---changes made this session that need a restart, as messages
  ---@type string[]
  pending = {},
  ---plugins turned on or off this session, by name: true
  ---@type table<string, boolean>
  changed = {},
  ---counts changes to the above (and to plugins' on/off state), for views to notice
  generation = 0,
  ---whether a refresh is running
  refreshing = false,
  ---what our source's manifest says about upstream add-ons (its "compatibility": tested,
  ---replaced, broken), and our source's name; see PluginManager.compatibility
  compat = { tested = {}, replaced = {}, broken = {}, source = nil },
}

---------------------------------------------------------------------------------------------
-- JSON (lpm's output): a decoder for what lpm writes

local decode
do
  local escapes = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
  local function err(str, i, what) error(string.format("bad JSON at %d: %s", i, what), 0) end
  local function skip(str, i) return str:find("[^ \t\r\n]", i) or #str + 1 end
  local value
  local function string_at(str, i) -- i at the opening quote
    local parts, j = {}, i + 1
    while true do
      local k = str:find('["\\]', j)
      if not k then err(str, i, "unterminated string") end
      parts[#parts + 1] = str:sub(j, k - 1)
      if str:sub(k, k) == '"' then return table.concat(parts), k + 1 end
      local c = str:sub(k + 1, k + 1)
      if c == "u" then
        local code = tonumber(str:sub(k + 2, k + 5), 16) or err(str, k, "bad \\u escape")
        local next_k = k + 6
        if code >= 0xD800 and code <= 0xDBFF and str:sub(next_k, next_k + 1) == "\\u" then
          local low = tonumber(str:sub(next_k + 2, next_k + 5), 16)
          if low and low >= 0xDC00 and low <= 0xDFFF then
            code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
            next_k = next_k + 6
          end
        end
        parts[#parts + 1] = utf8.char(code)
        j = next_k
      else
        parts[#parts + 1] = escapes[c] or err(str, k, "bad escape")
        j = k + 2
      end
    end
  end
  function value(str, i)
    i = skip(str, i)
    local c = str:sub(i, i)
    if c == "{" then
      local t = {}
      i = skip(str, i + 1)
      if str:sub(i, i) == "}" then return t, i + 1 end
      while true do
        if str:sub(i, i) ~= '"' then err(str, i, "expected a key") end
        local key
        key, i = string_at(str, i)
        i = skip(str, i)
        if str:sub(i, i) ~= ":" then err(str, i, "expected ':'") end
        t[key], i = value(str, i + 1)
        i = skip(str, i)
        c = str:sub(i, i)
        if c == "}" then return t, i + 1 end
        if c ~= "," then err(str, i, "expected ',' or '}'") end
        i = skip(str, i + 1)
      end
    elseif c == "[" then
      local t = {}
      i = skip(str, i + 1)
      if str:sub(i, i) == "]" then return t, i + 1 end
      while true do
        t[#t + 1], i = value(str, i)
        i = skip(str, i)
        c = str:sub(i, i)
        if c == "]" then return t, i + 1 end
        if c ~= "," then err(str, i, "expected ',' or ']'") end
        i = i + 1
      end
    elseif c == '"' then
      return string_at(str, i)
    elseif str:find("^true", i) then return true, i + 4
    elseif str:find("^false", i) then return false, i + 5
    elseif str:find("^null", i) then return nil, i + 4
    else
      local number = str:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
      if not number or number == "" then err(str, i, "unexpected character") end
      return tonumber(number), i + #number
    end
  end
  function decode(str)
    local result, i = value(str, 1)
    if skip(str, i) <= #str then err(str, i, "trailing characters") end
    return result
  end
end
PluginManager.decode = decode

---------------------------------------------------------------------------------------------
-- Running lpm: one at a time (lpm locks its state; and results come back in order)

local busy = false

local function lpm_command(args, userdir)
  userdir = userdir or USERDIR
  local cmd
  local lpm = config.plugins.plugin_manager.lpm
  if lpm then
    cmd = { lpm }
  elseif rawget(_G, "BUILTIN_LPM") then
    cmd = { EXEFILE, "lpm" }
  else
    error("this lite-xl has no lpm of its own: set config.plugins.plugin_manager.lpm to an lpm executable", 0)
  end
  for _, arg in ipairs(args) do table.insert(cmd, arg) end
  -- lpm's settings (its repositories, what it installed) in the user dir, as what it
  -- installs is: its default, ~/.config/lpm, is one for every user dir
  for _, arg in ipairs({ "--json", "--quiet", "--progress", "--assume-yes", "--userdir=" .. userdir,
                         "--configdir=" .. userdir .. PATHSEP .. "lpm" }) do
    table.insert(cmd, arg)
  end
  if lpm then -- lite-xl's own lpm adds these for itself
    for _, arg in ipairs({ "--datadir=" .. DATADIR, "--binary=" .. EXEFILE, "--mod-version=" .. MOD_VERSION }) do
      table.insert(cmd, arg)
    end
  end
  return cmd
end

-- Reads a stream of `proc` until it ends, waiting for it without polling where the
-- platform can watch it. `on_data` gets each chunk.
local function read_stream(proc, stream, on_data)
  local read = stream == process.STREAM_STDOUT and proc.read_stdout or proc.read_stderr
  local watched
  while true do
    local s = read(proc, 65536)
    if not s then break end
    if s == "" then
      watched = watched or proc:watch_source(stream)
      if watched then core.wait_for(core.watch_readable(watched), 1) else coroutine.yield(0.05) end
    else
      on_data(s)
    end
  end
  if watched then core.unwatch_readable(watched) end
end

---Runs lpm with `args` (in a core thread), showing `label` as a task with lpm's progress,
---for `userdir` (default: USERDIR). Returns lpm's JSON output, decoded, or nil and the error.
---@param args string[]
---@param label string
---@param userdir? string
---@return table? result
---@return string? error
function PluginManager.run(args, label, userdir)
  while busy do core.wait_for("plugin_manager:idle") end
  busy = true
  local task = core.add_task(label)
  local ok, result, err = pcall(function()
    local cmd = lpm_command(args, userdir)
    local started, proc = pcall(process.start, cmd)
    if not started then return nil, "can't run lpm: " .. tostring(proc) end
    local out, pending = {}, ""
    -- stdout: {"progress": ...} lines while working, then the result
    read_stream(proc, process.STREAM_STDOUT, function(s)
      pending = pending .. s
      while true do
        local line, rest = pending:match("^([^\n]*)\n(.*)$")
        if not line then break end
        pending = rest
        if line:find('^{"progress"') then
          local p = select(2, pcall(decode, line))
          if type(p) == "table" and type(p.progress) == "table" and p.progress.percent then
            task:update(string.format("%d%%", math.floor(p.progress.percent * 100)))
          end
        else
          table.insert(out, line)
        end
      end
    end)
    table.insert(out, pending)
    local errors = {}
    read_stream(proc, process.STREAM_STDERR, function(s) table.insert(errors, s) end)
    while proc:running() do coroutine.yield(0.02) end
    local code = proc:returncode()
    local text = table.concat(out, "\n")
    if code ~= 0 then
      local message = table.concat(errors):gsub("%s+$", "")
      local decoded_ok, decoded = pcall(decode, message)
      if decoded_ok and type(decoded) == "table" and decoded.error then message = tostring(decoded.error) end
      if message == "" then message = "lpm failed (exit code " .. tostring(code) .. ")" end
      return nil, message
    end
    if text:find("^%s*$") then return {} end
    local decoded_ok, decoded = pcall(decode, text)
    if not decoded_ok then return nil, "can't read lpm's output: " .. tostring(decoded) end
    return decoded
  end)
  task:done()
  busy = false
  core.wake("plugin_manager:idle")
  if not ok then return nil, tostring(result) end
  return result, err
end

---------------------------------------------------------------------------------------------
-- Sources

---A repository's address as `lpm repo add` takes it (from `lpm repo list --json`).
function PluginManager.repository_url(repo)
  if repo.remote then return repo.remote .. ((repo.commit or repo.branch) and (":" .. (repo.commit or repo.branch)) or "") end
  return repo.path
end

---A short name for a source (a repository's address, or a directory): its last part,
---without .git and the branch.
function PluginManager.source_name(url)
  if not url then return "" end
  local remote = url:match("^(%a[%w+.-]+://.+)$") and url:gsub(":[^:/]*$", "") or url
  remote = remote:gsub("[/\\]+$", "")
  return ((remote:match("([^/\\]+)$") or remote):gsub("%.git$", ""))
end

-- How addresses compare: a configured remote without a branch matches any branch of it;
-- directories by their absolute path (case-insensitively on Windows).
local function same_repository(wanted, url)
  local function norm(u)
    if not u:find("^%a[%w+.-]+://") then
      local abs = system.absolute_path(u) or u
      abs = abs:gsub("[/\\]+$", "")
      return PLATFORM == "Windows" and abs:lower() or abs
    end
    return u
  end
  wanted, url = norm(wanted), norm(url)
  if wanted == url then return true end
  local remote_only = wanted:find("^%a[%w+.-]+://") and not wanted:find(":[^:/]*$", #wanted:match("^%a[%w+.-]+://") + 1)
  return remote_only and url:sub(1, #wanted + 1) == wanted .. ":" or false
end

-- Makes lpm's repositories config.plugins.plugin_manager.repositories, in its order, if it's
-- set and they differ, keeping the repositories a configured one's manifest pulls in (its
-- remotes, as lite-xl-plugins' lite-xl-lsp-servers). `current` is `lpm repo list`'s.
-- Returns the list now.
local function sync_repositories(current)
  local configured = config.plugins.plugin_manager.repositories
  if type(configured) ~= "table" then return current end
  local wanted = {}
  local function want(url)
    for _, w in ipairs(wanted) do if same_repository(w, url) then return end end
    table.insert(wanted, url)
  end
  for _, c in ipairs(configured) do
    want(c)
    for _, repo in ipairs(current) do
      if same_repository(c, PluginManager.repository_url(repo)) then
        for _, remote in ipairs(repo.remotes or {}) do want(remote) end
      end
    end
  end
  local urls = {}
  for _, repo in ipairs(current) do table.insert(urls, PluginManager.repository_url(repo)) end
  -- the same set, and the configured ones in their order (lpm places remotes itself)
  local matches = #urls == #wanted
  for _, w in ipairs(wanted) do
    local found = false
    for _, url in ipairs(urls) do if same_repository(w, url) then found = true end end
    if not found then matches = false end
  end
  local order = {}
  for _, url in ipairs(urls) do
    for i, c in ipairs(configured) do
      if same_repository(c, url) then table.insert(order, i) break end
    end
  end
  for i = 2, #order do if order[i] < order[i - 1] then matches = false end end
  if matches then return current end
  -- repo add puts each first: added last to first, they end up in order
  local to_add = {}
  for i = #wanted, 1, -1 do
    local existing
    for _, url in ipairs(urls) do if same_repository(wanted[i], url) then existing = url end end
    table.insert(to_add, existing or wanted[i])
  end
  local added, err = PluginManager.run({ "repo", "add", table.unpack(to_add) }, "Setting the sources")
  if not added then core.error("Plugin manager: can't set the sources: %s", err) return current end
  local to_remove = {}
  for _, url in ipairs(urls) do
    local keep = false
    for _, w in ipairs(wanted) do if same_repository(w, url) then keep = true end end
    if not keep then table.insert(to_remove, url) end
  end
  if #to_remove > 0 then
    local removed
    removed, err = PluginManager.run({ "repo", "rm", table.unpack(to_remove) }, "Setting the sources")
    if not removed then core.error("Plugin manager: can't remove sources: %s", err) end
  end
  core.log("Plugin manager: sources set from config.plugins.plugin_manager.repositories")
  local repos = PluginManager.run({ "repo", "list" }, "Listing sources")
  return repos and repos.repositories or current
end

---------------------------------------------------------------------------------------------
-- State

local function notify()
  PluginManager.generation = PluginManager.generation + 1
  core.redraw = true
end

-- Compares versions such as "1.10" and "1.9.2" by their numbers: true if a is newer.
local function newer(a, b)
  local na, nb = {}, {}
  for n in tostring(a):gmatch("%d+") do na[#na + 1] = tonumber(n) end
  for n in tostring(b):gmatch("%d+") do nb[#nb + 1] = tonumber(n) end
  for i = 1, math.max(#na, #nb) do
    if (na[i] or 0) ~= (nb[i] or 0) then return (na[i] or 0) > (nb[i] or 0) end
  end
  return false
end

local function read_manifest(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  local ok, manifest = pcall(decode, text)
  return ok and type(manifest) == "table" and manifest or nil
end

local local_manifests
---What the add-on directories' manifests (DIR/manifest.json, or the one above DIR, as a
---checkout's) say: { addons = { [id] = manifest entry }, compatibility = table? }. Read
---once.
function PluginManager.local_manifests()
  if local_manifests then return local_manifests end
  local_manifests = { addons = {} }
  for _, dir in ipairs(core.addon_dirs) do
    local manifest = read_manifest(dir .. PATHSEP .. "manifest.json")
      or read_manifest(common.dirname(dir) .. PATHSEP .. "manifest.json")
    if manifest then
      for _, addon in ipairs(type(manifest.addons) == "table" and manifest.addons or {}) do
        if type(addon) == "table" and addon.id and not local_manifests.addons[addon.id] then
          local_manifests.addons[addon.id] = addon
        end
      end
      if type(manifest.compatibility) == "table" and not local_manifests.compatibility then
        local_manifests.compatibility = manifest.compatibility
      end
    end
  end
  return local_manifests
end

-- Reads our "compatibility": from the first repository whose manifest has one (ours, by
-- its name), else from an add-on directory's (a package's data/addons).
local function load_compatibility()
  local compat = { tested = {}, replaced = {}, broken = {}, source = nil }
  for _, repo in ipairs(PluginManager.repositories or {}) do
    local f = repo.path and io.open(repo.path .. PATHSEP .. "manifest.json", "rb")
    if f then
      local text = f:read("*a")
      f:close()
      local ok, manifest = pcall(decode, text)
      local c = ok and type(manifest) == "table" and manifest.compatibility
      if type(c) == "table" then
        for _, id in ipairs(type(c.tested) == "table" and c.tested or {}) do compat.tested[id] = true end
        compat.replaced = type(c.replaced) == "table" and c.replaced or {}
        compat.broken = type(c.broken) == "table" and c.broken or {}
        compat.source = PluginManager.source_name(PluginManager.repository_url(repo))
        break
      end
    end
  end
  local c = not compat.source and PluginManager.local_manifests().compatibility
  if c then
    for _, id in ipairs(type(c.tested) == "table" and c.tested or {}) do compat.tested[id] = true end
    compat.replaced = type(c.replaced) == "table" and c.replaced or {}
    compat.broken = type(c.broken) == "table" and c.broken or {}
  end
  PluginManager.compat = compat
end

---How an add-on of `type` from `source` (a source's short name, "local" or "built in")
---stands with this fork's core: nil (ours, local, built in, or a color theme or font,
---which only set style and fonts), "tested", "untested", "replaced" or "broken" (with the
---manifest's note for those two).
---@return string? status
---@return string? note
function PluginManager.compatibility(id, source, type)
  local compat = PluginManager.compat
  if source == "" or source == "local" or source == "included" or source == "built in"
     or source == compat.source then return nil end
  if type == "color" or type == "font" then return nil end
  if compat.replaced[id] then return "replaced", tostring(compat.replaced[id]) end
  if compat.broken[id] then return "broken", tostring(compat.broken[id]) end
  if compat.tested[id] then return "tested" end
  return "untested"
end

---Reads the add-ons and repositories from lpm (in a core thread). Returns true, or nil
---and the error.
function PluginManager.refresh()
  PluginManager.refreshing = true
  notify()
  local repos = PluginManager.run({ "repo", "list" }, "Listing sources")
  if repos and repos.repositories then
    PluginManager.repositories = sync_repositories(repos.repositories)
  end
  load_compatibility()
  local result, err = PluginManager.run({ "list" }, "Listing add-ons")
  if not result then
    PluginManager.refreshing = false
    PluginManager.error = err
    notify()
    return nil, err
  end
  local addons = {}
  for _, addon in ipairs(result.addons or {}) do
    -- the newest compatible version of each (lpm lists every version it knows)
    local current = addons[addon.id]
    if addon.status ~= "incompatible" or not current then
      if not current or current.status == "incompatible" or addon.status == "installed"
         or (current.status ~= "installed" and newer(addon.version, current.version)) then
        addons[addon.id] = addon
      end
    end
  end
  PluginManager.addons = addons
  PluginManager.error = nil
  PluginManager.refreshing = false
  notify()
  return true
end

---Runs `f` in a core thread after making sure the add-ons are listed.
local function with_addons(f)
  core.add_thread(function()
    if not PluginManager.addons then
      local ok, err = PluginManager.refresh()
      if not ok then core.error("Plugin manager: %s", err) return end
    end
    f()
  end)
end

---Plugins installed (in the user dir) that depend on `id`, and loaded plugins that do.
---(From lpm's manifests and the add-on directories'.) With `loaded_only`, only loaded ones.
function PluginManager.dependents(id, loaded_only)
  local found, seen = {}, {}
  local function check(other_id, addon)
    if seen[other_id] or type(addon.dependencies) ~= "table" or not addon.dependencies[id] then return end
    local loaded = package.loaded["plugins." .. other_id] ~= nil
    if loaded or (not loaded_only and addon.status == "installed") then
      seen[other_id] = true
      table.insert(found, other_id)
    end
  end
  for other_id, addon in pairs(PluginManager.addons or {}) do check(other_id, addon) end
  for other_id, addon in pairs(PluginManager.local_manifests().addons) do check(other_id, addon) end
  table.sort(found)
  return found
end

---Every plugin core found, and those turned on or off here though not found (since
---uninstalled), by name: { name, dir?, loaded }.
function PluginManager.local_plugins()
  local plugins = {}
  for _, entry in ipairs(core.plugin_list) do plugins[entry.name] = entry end
  for name in pairs(core.plugin_state) do
    plugins[name] = plugins[name] or { name = name, loaded = false }
  end
  return plugins
end

---The color themes found on disk, by name: { name, dir, builtin, opt_in }. Searched as
---require("colors.<name>") finds them: the data dir's, the added add-on directories', the
---user dir's (a later one replaces an earlier one of the same name).
function PluginManager.local_colors()
  local colors = {}
  local function scan(root, builtin)
    local opt_in = core.opt_in_addon_dirs[root] == true
    local dir = root .. PATHSEP .. "colors"
    for _, file in ipairs(system.list_dir(dir) or {}) do
      local path = dir .. PATHSEP .. file
      local name = file:match("^(.+)%.lua$")
      if not name then
        local info = system.get_file_info(path)
        if info and info.type == "dir" and system.get_file_info(path .. PATHSEP .. "init.lua") then name = file end
      end
      if name then colors[name] = { name = name, dir = dir, builtin = builtin, opt_in = opt_in } end
    end
  end
  scan(DATADIR, true)
  for i = #core.addon_dirs, 1, -1 do scan(core.addon_dirs[i], false) end
  scan(USERDIR, false)
  return colors
end

local function offer_restart(message)
  table.insert(PluginManager.pending, message)
  notify()
  core.nag_view:show("Plugin Manager",
    message .. "\n\nRestart lite-xl to apply it? (Unsaved changes are asked about first.)", {
      { text = "Restart", default_yes = true },
      { text = "Later", default_no = true },
    }, function(item)
      if item.text == "Restart" then command.perform("core:restart") end
    end, "info")
end

---------------------------------------------------------------------------------------------
-- Actions (in core threads)

-- Asks before installing an add-on that isn't known to work with this fork: a known broken
-- one each time, an untested one the first time only (then never). Calls `install` if
-- it's to go ahead; refuses one core replaces.
local function check_install(id, install)
  local addon = PluginManager.addons and PluginManager.addons[id]
  local source = addon and PluginManager.source_name(addon.repository) or ""
  local status, note = PluginManager.compatibility(id, source, addon and addon.type)
  if status == "replaced" then
    core.error("Not installing %s: replaced by %s", id, note)
    return
  end
  local storage = require "core.storage"
  local message
  if status == "broken" then
    message = string.format("%s is known not to work with this lite-xl: %s\n\nInstall it anyway?", id, note)
  elseif status == "untested" and not storage.load("plugin_manager", "untested_warned") then
    message = string.format("%s (from %s) hasn't been tested with this lite-xl, whose core differs "
      .. "from upstream's (tabs, the bottom panel, splits, font scaling): add-ons from sources other "
      .. "than ours may not work. If one misbehaves, turn it off or uninstall it in the Plugins list "
      .. "(plugin-manager:show).\n\nThis is only asked once.", id, source)
  end
  if not message then return install() end
  -- the nag view breaks lines only at \n
  local lines = {}
  for paragraph in (message .. "\n"):gmatch("(.-)\n") do
    local line = ""
    for word in paragraph:gmatch("%S+") do
      if #line + #word + 1 > 100 and line ~= "" then table.insert(lines, line) line = word
      else line = line == "" and word or line .. " " .. word end
    end
    table.insert(lines, line)
  end
  core.nag_view:show("Plugin Manager", table.concat(lines, "\n"), {
    { text = "Install", default_yes = true },
    { text = "Cancel", default_no = true },
  }, function(item)
    if item.text ~= "Install" then return end
    if status == "untested" then storage.save("plugin_manager", "untested_warned", true) end
    install()
  end)
end

function PluginManager.install(id)
  check_install(id, function() PluginManager.install_now(id) end)
end

---Installs `id` without asking (see PluginManager.install).
function PluginManager.install_now(id)
  core.add_thread(function()
    local result, err = PluginManager.run({ "install", id }, "Installing " .. id)
    if not result then core.error("Can't install %s: %s", id, err) return end
    core.log("Installed %s", id)
    PluginManager.refresh()
    offer_restart("Installed " .. id .. ".")
  end)
end

function PluginManager.uninstall(id)
  core.add_thread(function()
    local result, err = PluginManager.run({ "uninstall", id }, "Uninstalling " .. id)
    if not result then core.error("Can't uninstall %s: %s", id, err) return end
    core.log("Uninstalled %s", id)
    if core.plugin_state[id] ~= nil then core.set_plugin_enabled(id, nil) end
    PluginManager.refresh()
    offer_restart("Uninstalled " .. id .. ".")
  end)
end

function PluginManager.reinstall(id)
  core.add_thread(function()
    local result, err = PluginManager.run({ "install", id, "--reinstall" }, "Reinstalling " .. id)
    if not result then core.error("Can't reinstall %s: %s", id, err) return end
    core.log("Reinstalled %s", id)
    PluginManager.refresh()
    offer_restart("Reinstalled " .. id .. ".")
  end)
end

function PluginManager.upgrade()
  core.add_thread(function()
    local updated, err = PluginManager.run({ "update" }, "Updating repositories")
    if not updated then core.error("Can't update the repositories: %s", err) return end
    local result
    result, err = PluginManager.run({ "upgrade" }, "Upgrading add-ons")
    if not result then core.error("Can't upgrade: %s", err) return end
    core.log("Upgraded the installed add-ons")
    PluginManager.refresh()
    offer_restart("Upgraded the installed add-ons.")
  end)
end

---Turns plugin `name` on or off (from the next start).
function PluginManager.set_enabled(name, enabled)
  local was, by = core.plugin_enabled(name)
  if enabled then
    if by == "config" then
      core.error("%s is turned off in the user module (config.plugins.%s = false)", name, name)
      return
    end
    -- on is the default, except in an opt-in add-on directory and not in config.addons
    core.set_plugin_enabled(name, (core.plugin_opt_in(name) and not PluginManager.in_config(name)) or nil)
  else
    core.set_plugin_enabled(name, false)
    local dependents = PluginManager.dependents(name)
    if #dependents > 0 then
      core.warn("%s still loads while these need it: %s", name, table.concat(dependents, ", "))
    end
  end
  local loaded = package.loaded["plugins." .. name] ~= nil
  PluginManager.changed[name] = true
  notify()
  if (enabled and not loaded) or (not enabled and loaded) then
    offer_restart(string.format("Turned %s %s.", name, enabled and "on" or "off"))
  elseif was ~= enabled then
    core.log("Turned %s %s", name, enabled and "on" or "off")
  end
end

function PluginManager.add_repository(url)
  core.add_thread(function()
    local result, err = PluginManager.run({ "repo", "add", url }, "Adding " .. url)
    if not result then core.error("Can't add %s: %s", url, err) return end
    core.log("Added repository %s", url)
    PluginManager.refresh()
  end)
end

function PluginManager.remove_repository(url)
  core.add_thread(function()
    local result, err = PluginManager.run({ "repo", "rm", url }, "Removing " .. url)
    if not result then core.error("Can't remove %s: %s", url, err) return end
    core.log("Removed repository %s", url)
    PluginManager.refresh()
  end)
end

---------------------------------------------------------------------------------------------
-- config.addons: installing those found nowhere

---Whether config.addons lists `id`.
function PluginManager.in_config(id)
  for _, v in ipairs(type(config.addons) == "table" and config.addons or {}) do
    if v == id then return true end
  end
  return false
end

-- Whether add-on `id` is on disk: a plugin core found, a color theme, or a library or font
-- in a plugins/libraries/colors/fonts directory of the data dir, an add-on dir or the user
-- dir (a file or directory named after it).
local function on_disk(id)
  for _, entry in ipairs(core.plugin_list) do if entry.name == id then return true end end
  if PluginManager.local_colors()[id] then return true end
  local roots = { DATADIR, USERDIR }
  for _, dir in ipairs(core.addon_dirs) do table.insert(roots, dir) end
  for _, root in ipairs(roots) do
    for _, kind in ipairs({ "libraries", "fonts", "plugins" }) do
      local base = root .. PATHSEP .. kind .. PATHSEP .. id
      if system.get_file_info(base) or system.get_file_info(base .. ".lua") then return true end
    end
  end
  return false
end

---Of the add-ons `ids` and those they need (dependencies not marked optional, in the
---add-on directories' manifests: an included add-on's upstream dependency, as nerdicons'
---font), those found nowhere on disk, sorted. (lpm installs an upstream add-on's own.)
function PluginManager.missing_addons(ids)
  local missing, seen = {}, {}
  local manifests = PluginManager.local_manifests().addons
  local function want(id)
    if type(id) ~= "string" or seen[id] then return end
    seen[id] = true
    if not on_disk(id) then table.insert(missing, id) end
    local deps = manifests[id] and manifests[id].dependencies
    for dep, opts in pairs(type(deps) == "table" and deps or {}) do
      if not (type(opts) == "table" and opts.optional) then want(dep) end
    end
  end
  for _, id in ipairs(type(ids) == "table" and ids or {}) do want(id) end
  table.sort(missing)
  return missing
end

---config.addons' add-ons (and those they need) found nowhere on disk, sorted.
function PluginManager.config_addons_missing()
  return PluginManager.missing_addons(config.addons)
end

---Installs config.addons' add-ons found nowhere (upstream's), after asking; in a core
---thread. Unless `always`, a set of them the user put off (Not now) isn't asked about again.
function PluginManager.install_config_addons(always)
  local missing = PluginManager.config_addons_missing()
  if #missing == 0 then
    if always then core.log("Plugin manager: the config's add-ons are all here") end
    return
  end
  local storage = require "core.storage"
  local key = table.concat(missing, ",")
  if not always and storage.load("plugin_manager", "config_addons_declined") == key then
    core.log_quiet("Plugin manager: not installing the config's %s (put off; plugin-manager:install-config-addons)", key)
    return
  end
  if not PluginManager.addons then
    local ok, err = PluginManager.refresh()
    if not ok then core.error("Plugin manager: can't list add-ons for the config's %s: %s", key, err) return end
  end
  local to_install, unknown, refused, lines = {}, {}, {}, {}
  for _, id in ipairs(missing) do
    local addon = PluginManager.addons[id]
    if not addon or addon.status == "incompatible" then
      table.insert(unknown, id)
    elseif addon.status == "available" then
      local source = PluginManager.source_name(addon.repository)
      local status, note = PluginManager.compatibility(id, source, addon.type)
      if status == "replaced" then
        table.insert(refused, id .. " (replaced by " .. note .. ")")
      else
        table.insert(to_install, id)
        table.insert(lines, string.format("  %s (%s from %s%s)", id, addon.type or "plugin", source,
          status == "untested" and ", untested" or status == "broken" and ", known broken" or ""))
      end
    end -- else lpm has it (installed): nothing to do
  end
  if #unknown > 0 then
    core.warn("Plugin manager: config.addons lists add-ons no source has: %s", table.concat(unknown, ", "))
  end
  if #refused > 0 then
    core.warn("Plugin manager: not installing the config's %s", table.concat(refused, ", "))
  end
  if #to_install == 0 then return end
  core.nag_view:show("Plugin Manager",
    string.format("This config (config.addons) uses %d add-on%s that %s installed:\n%s\n\nInstall %s?",
      #to_install, #to_install == 1 and "" or "s", #to_install == 1 and "isn't" or "aren't",
      table.concat(lines, "\n"), #to_install == 1 and "it" or "them"), {
    { text = "Install", default_yes = true },
    { text = "Not now", default_no = true },
  }, function(item)
    if item.text ~= "Install" then
      storage.save("plugin_manager", "config_addons_declined", key)
      core.log("Plugin manager: not now; plugin-manager:install-config-addons installs them later")
      return
    end
    storage.clear("plugin_manager", "config_addons_declined")
    core.add_thread(function()
      local result, err = PluginManager.run({ "install", table.unpack(to_install) }, "Installing the config's add-ons")
      if not result then core.error("Can't install the config's add-ons: %s", err) return end
      core.log("Installed %s", table.concat(to_install, ", "))
      PluginManager.refresh()
      offer_restart("Installed the config's " .. table.concat(to_install, ", ") .. ".")
    end)
  end, "info")
end

---------------------------------------------------------------------------------------------
-- The first start (core.first_start: this start created the user dir): set up for C/C++
-- and Python development (configs.dev) or kept minimal, and where the settings are.

-- Shows a nag and waits for its answer (in a core thread): the option's text.
local function ask(title, message, options)
  local answer
  core.nag_view:show(title, message, options, function(item) answer = item and item.text or "" end, "info")
  while answer == nil do coroutine.yield(0.1) end
  return answer
end

-- Where a portable user dir would be (lite-xl's folder's user/), if one can be made there
-- and lite-xl wasn't given a user dir (--userdir, LITE_USERDIR).
local function portable_dir()
  if rawget(_G, "USERDIR_ARG") or os.getenv("LITE_USERDIR") then return nil end
  local dir = EXEDIR .. PATHSEP .. "user"
  if common.normalize_path(dir) == common.normalize_path(USERDIR) then return nil end
  if system.get_file_info(dir) then return nil end
  -- writable? (Program Files isn't): made, then removed again
  if not system.mkdir(dir) then return nil end
  system.rmdir(dir)
  return dir
end

-- A user dir the first start replaced with a portable one is removed at the next start
-- (this one still uses it: the session and the workspace are saved there on quitting), if
-- it holds only what lite-xl writes itself: init.lua, session.lua, ws/, storage/ and empty
-- directories. The portable one names it in this file.
local MOVED_FROM = "moved-from.txt"

local function only_editor_files(dir, top)
  for _, name in ipairs(system.list_dir(dir) or {}) do
    local path = dir .. PATHSEP .. name
    local info = system.get_file_info(path)
    if not info then return false end
    local editor_own = top and (name == "init.lua" or name == "session.lua" or name == "ws" or name == "storage")
    if not editor_own then
      if info.type ~= "dir" or not only_editor_files(path, false) then return false end
    end
  end
  return true
end

local function remove_moved_from()
  local marker = USERDIR .. PATHSEP .. MOVED_FROM
  local f = io.open(marker, "rb")
  if not f then return end
  local old = f:read("*l")
  f:close()
  os.remove(marker)
  if not old or not system.get_file_info(old) then return end
  if only_editor_files(old, true) then
    common.rm(old, true)
    core.log("Removed %s (lite-xl's settings are in %s now)", old, USERDIR)
  else
    core.log("%s, lite-xl's user dir before it was portable, holds more than lite-xl wrote: left as it is", old)
  end
end

local DEV_LINE = 'core.reload_module("configs.dev")'

function PluginManager.first_start()
  local dev = ask("Welcome to lite-xl",
    "Set up lite-xl for C/C++ and Python development?\n"
    .. "Code intelligence (clangd, ty, ruff), build and debug (make/CMake, gdb), terminal tabs, git,\n"
    .. "Python cells and spell check, with VS Code-style tab keys and a Qt Creator-like look.\n"
    .. "Change it any time in the plugin manager or your user module.", {
      { text = "Set up for development", default_yes = true },
      { text = "Keep it minimal", default_no = true },
    }) == "Set up for development"
  local portable = portable_dir()
  if portable then
    portable = ask("Welcome to lite-xl",
      "Keep your settings in lite-xl's folder (portable)?\n"
      .. "  " .. portable .. "\n"
      .. "or in your user folder:\n"
      .. "  " .. common.home_encode(USERDIR), {
        { text = "Portable", default_yes = true },
        { text = "In my user folder", default_no = true },
      }) == "Portable" and portable or nil
  end
  local userdir = portable or USERDIR
  if not dev and not portable then return end

  -- the user module: the default one, with configs.dev on for development
  local f = io.open(USERDIR .. PATHSEP .. "init.lua", "rb")
  local text = f and f:read("*a") or ""
  if f then f:close() end
  if dev then
    local on, n = text:gsub("%-%- " .. DEV_LINE:gsub("%p", "%%%0"), DEV_LINE, 1)
    text = n == 1 and on or (text .. "\nlocal core = require \"core\"\n" .. DEV_LINE .. "\n")
  end
  if portable then
    common.mkdirp(portable)
    for _, d in ipairs({ "plugins", "colors", "fonts" }) do system.mkdir(portable .. PATHSEP .. d) end
  end
  f = io.open(userdir .. PATHSEP .. "init.lua", "wb")
  if not f then core.error("Can't write %s", userdir .. PATHSEP .. "init.lua") return end
  f:write(text)
  f:close()
  if portable then
    f = io.open(portable .. PATHSEP .. MOVED_FROM, "wb")
    if f then f:write(USERDIR, "\n") f:close() end
  end

  -- what the setup needs from upstream (nerdicons' font), before the restart
  if dev then
    local ok, ids = pcall(require, "configs.dev.addons")
    local missing = ok and PluginManager.missing_addons(ids) or {}
    if #missing > 0 then
      local result, err = PluginManager.run({ "install", table.unpack(missing) },
        "Installing " .. table.concat(missing, ", "), userdir)
      if result then
        core.log("Installed %s", table.concat(missing, ", "))
      else
        core.warn("Can't install %s now (%s): asked again at the next start", table.concat(missing, ", "), err)
      end
    end
  end

  local done = dev and portable and "set up for development, with its settings in " .. portable
    or dev and "set up for development" or "made portable, with its settings in " .. portable
  if ask("Welcome to lite-xl", "lite-xl is " .. done .. ".\nRestart it to start with that?", {
    { text = "Restart", default_yes = true },
    { text = "Later", default_no = true },
  }) == "Restart" then
    command.perform("core:restart")
  end
end

-- at the start, once the plugins have loaded: the first start's questions, else config.addons
-- (only lpm if something's missing)
core.add_thread(function()
  if core.first_start then
    PluginManager.first_start()
  else
    remove_moved_from()
    PluginManager.install_config_addons(false)
  end
end)

---------------------------------------------------------------------------------------------
-- Commands

-- a command view item: shown and matched by its text
local item_meta = { __tostring = function(item) return item.text end }
local function item(t) return setmetatable(t, item_meta) end

local function shown_type(addon)
  return addon.type ~= "library" or config.plugins.plugin_manager.show_libraries
end
PluginManager.shown_type = shown_type

local function addon_items(filter)
  return function(text)
    local items = {}
    for id, addon in pairs(PluginManager.addons or {}) do
      if shown_type(addon) and filter(addon) then
        table.insert(items, item({ text = id, info = addon.type .. " " .. tostring(addon.version), id = id }))
      end
    end
    table.sort(items, function(a, b) return a.text < b.text end)
    return common.fuzzy_match(items, text)
  end
end

local function local_items(filter)
  return function(text)
    local items = {}
    for name in pairs(PluginManager.local_plugins()) do
      local enabled, by = core.plugin_enabled(name)
      if filter(name, enabled, by) then
        table.insert(items, item({
          text = name,
          info = enabled and "on" or (by == "config" and "off in the user module" or "off"),
          name = name,
        }))
      end
    end
    table.sort(items, function(a, b) return a.text < b.text end)
    return common.fuzzy_match(items, text)
  end
end

local function pick(label, suggest, action)
  core.command_view:enter(label, {
    submit = function(text, item)
      local name = item and (item.id or item.name) or text
      if name ~= "" then action(name) end
    end,
    suggest = suggest,
  })
end

command.add(nil, {
  ["plugin-manager:show"] = function()
    local View = require "plugins.plugin_manager.view"
    View.open()
  end,
  ["plugin-manager:install"] = function()
    with_addons(function()
      pick("Install add-on", addon_items(function(a) return a.status == "available" end), PluginManager.install)
    end)
  end,
  ["plugin-manager:uninstall"] = function()
    with_addons(function()
      pick("Uninstall add-on", addon_items(function(a) return a.status == "installed" or a.status == "orphan" end),
        PluginManager.uninstall)
    end)
  end,
  ["plugin-manager:enable"] = function()
    pick("Turn on plugin", local_items(function(_, enabled) return not enabled end),
      function(name) PluginManager.set_enabled(name, true) end)
  end,
  ["plugin-manager:disable"] = function()
    pick("Turn off plugin", local_items(function(_, enabled) return enabled end),
      function(name) PluginManager.set_enabled(name, false) end)
  end,
  ["plugin-manager:upgrade"] = function() PluginManager.upgrade() end,
  ["plugin-manager:install-config-addons"] = function()
    core.add_thread(function() PluginManager.install_config_addons(true) end)
  end,
  ["plugin-manager:refresh"] = function()
    core.add_thread(function()
      local ok, err = PluginManager.refresh()
      if ok then core.log("Listed the add-ons") else core.error("Plugin manager: %s", err) end
    end)
  end,
  ["plugin-manager:add-repository"] = function()
    core.command_view:enter("Add repository (URL[:branch] or a directory)", {
      submit = function(text) if text ~= "" then PluginManager.add_repository(text) end end,
    })
  end,
  ["plugin-manager:remove-repository"] = function()
    with_addons(function()
      pick("Remove repository", function(text)
        local items = {}
        for _, repo in ipairs(PluginManager.repositories or {}) do
          local url = PluginManager.repository_url(repo)
          if url then table.insert(items, item({ text = url, id = url })) end
        end
        return common.fuzzy_match(items, text)
      end, PluginManager.remove_repository)
    end)
  end,
})


return PluginManager
