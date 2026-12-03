-- mod-version:3
-- Plugin manager: installs, uninstalls and upgrades add-ons with lpm, and turns plugins
-- on and off (core.set_plugin_enabled). lpm is lite-xl's own (`lite-xl lpm`, with the
-- system's curl, tar and git) unless config.plugins.plugin_manager.lpm names an lpm
-- executable. Commands: plugin-manager:show (the list), :install, :uninstall, :enable,
-- :disable, :upgrade, :refresh, :add-repository, :remove-repository.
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

local function lpm_command(args)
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
  for _, arg in ipairs({ "--json", "--quiet", "--progress", "--assume-yes", "--userdir=" .. USERDIR,
                         "--configdir=" .. USERDIR .. PATHSEP .. "lpm" }) do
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

---Runs lpm with `args` (in a core thread), showing `label` as a task with lpm's progress.
---Returns lpm's JSON output, decoded, or nil and the error.
---@param args string[]
---@param label string
---@return table? result
---@return string? error
function PluginManager.run(args, label)
  while busy do core.wait_for("plugin_manager:idle") end
  busy = true
  local task = core.add_task(label)
  local ok, result, err = pcall(function()
    local cmd = lpm_command(args)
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

-- Reads our source's "compatibility" (the first repository whose manifest has one).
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
  if source == "" or source == "local" or source == "built in" or source == compat.source then return nil end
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
function PluginManager.dependents(id)
  local found = {}
  for other_id, addon in pairs(PluginManager.addons or {}) do
    if type(addon.dependencies) == "table" and addon.dependencies[id]
       and (addon.status == "installed" or package.loaded["plugins." .. other_id]) then
      table.insert(found, other_id)
    end
  end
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

---The color themes found on disk, by name: { name, dir, builtin }. Searched as
---require("colors.<name>") finds them: the data dir's, the added add-on directories', the
---user dir's (a later one replaces an earlier one of the same name).
function PluginManager.local_colors()
  local colors = {}
  local function scan(root, builtin)
    local dir = root .. PATHSEP .. "colors"
    for _, file in ipairs(system.list_dir(dir) or {}) do
      local path = dir .. PATHSEP .. file
      local name = file:match("^(.+)%.lua$")
      if not name then
        local info = system.get_file_info(path)
        if info and info.type == "dir" and system.get_file_info(path .. PATHSEP .. "init.lua") then name = file end
      end
      if name then colors[name] = { name = name, dir = dir, builtin = builtin } end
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
    end)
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
    -- on is the default, except in an opt-in add-on directory
    core.set_plugin_enabled(name, core.plugin_opt_in(name) or nil)
  else
    core.set_plugin_enabled(name, false)
    local dependents = PluginManager.dependents(name)
    if #dependents > 0 then
      core.warn("%s still loads while these need it: %s", name, table.concat(dependents, ", "))
    end
  end
  local loaded = package.loaded["plugins." .. name] ~= nil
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
