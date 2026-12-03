-- Language servers configs.dev uses (clangd, ty, ruff): found (LITE_<NAME>, the user dir's
-- tools/, PATH), else offered for download into the user dir's tools/ the first time a
-- file one would handle opens (once a session; ty and ruff together), at fixed releases
-- from their GitHub pages, x86_64 Windows and Linux. A module (loaded once), so its hook on
-- opening files is added once, however often configs.dev runs.
local core = require "core"
local common = require "core.common"
local RootView = require "core.rootview"

local tools = {}

local EXE = PLATFORM == "Windows" and ".exe" or ""

-- what each is downloaded as, by platform: the archive's URL and size, the directory or
-- file it unpacks (renamed to <name> in tools/), and the executable in that
local RELEASES = {
  clangd = {
    version = "23.1.0",
    Windows = { url = "https://github.com/clangd/clangd/releases/download/23.1.0/clangd-windows-23.1.0.zip", size = "30 MB" },
    Linux = { url = "https://github.com/clangd/clangd/releases/download/23.1.0/clangd-linux-23.1.0.zip", size = "118 MB" },
    unpacked = "clangd_23.1.0", exe = "bin/clangd",
  },
  ruff = {
    version = "0.17.6",
    Windows = { url = "https://github.com/astral-sh/ruff/releases/download/0.17.6/ruff-x86_64-pc-windows-msvc.zip", size = "10 MB" },
    Linux = { url = "https://github.com/astral-sh/ruff/releases/download/0.17.6/ruff-x86_64-unknown-linux-gnu.tar.gz", size = "10 MB", unpacked = "ruff-x86_64-unknown-linux-gnu" },
    exe = "ruff",
  },
  ty = {
    version = "1.1.0",
    Windows = { url = "https://github.com/astral-sh/ty/releases/download/1.1.0/ty-x86_64-pc-windows-msvc.zip", size = "15 MB" },
    Linux = { url = "https://github.com/astral-sh/ty/releases/download/1.1.0/ty-x86_64-unknown-linux-gnu.tar.gz", size = "18 MB", unpacked = "ty-x86_64-unknown-linux-gnu" },
    exe = "ty",
  },
}

local function tools_dir() return USERDIR .. PATHSEP .. "tools" end

local function release(name)
  local r = RELEASES[name]
  if not r or not ARCH:find("^x86_64") then return nil end
  return r[PLATFORM], r
end

---Where a downloaded `name` is: <user dir>/tools/<name>/<exe>.
function tools.path(name)
  local r = RELEASES[name]
  local exe = r and r.exe or name
  return tools_dir() .. PATHSEP .. name .. PATHSEP .. exe:gsub("/", PATHSEP) .. EXE
end

---The executable `name`: LITE_<NAME> if set, else a downloaded one, else from PATH; nil if
---none.
function tools.find(name)
  local candidates = { os.getenv("LITE_" .. name:upper()) or false, tools.path(name) }
  local sep = PLATFORM == "Windows" and ";" or ":"
  for dir in (os.getenv("PATH") or ""):gmatch("[^" .. sep .. "]+") do
    table.insert(candidates, dir .. PATHSEP .. name .. EXE)
  end
  for _, path in ipairs(candidates) do
    if path and system.get_file_info(path) then return path end
  end
  return nil
end

-- Runs a command to its end (in a core thread): true, or nil and its error output.
local function run(cmd)
  local ok, proc = pcall(process.start, cmd)
  if not ok then return nil, "can't run " .. cmd[1] .. ": " .. tostring(proc) end
  local err = {}
  while proc:running() do
    local s = proc:read_stderr(4096)
    if s and s ~= "" then table.insert(err, s) end
    coroutine.yield(0.1)
  end
  table.insert(err, proc:read_stderr(4096) or "")
  if proc:returncode() ~= 0 then
    return nil, (table.concat(err):gsub("%s+$", "")) .. " (" .. cmd[1] .. " exit code " .. tostring(proc:returncode()) .. ")"
  end
  return true
end

-- Downloads and unpacks `name` into tools/<name> (in a core thread): its path, or nil and
-- the error.
local function download(name)
  local rel, r = release(name)
  local dir = tools_dir()
  common.mkdirp(dir)
  local archive = dir .. PATHSEP .. rel.url:match("[^/]+$")
  local ok, err = run({ "curl", "-fsSL", "--retry", "2", "-o", archive, rel.url })
  if not ok then os.remove(archive) return nil, err end
  -- unpacked into a directory of its own, then that (or what it holds) becomes tools/<name>
  local tmp = dir .. PATHSEP .. name .. ".unpacking"
  common.rm(tmp, true)
  common.mkdirp(tmp)
  if archive:find("%.zip$") and PLATFORM ~= "Windows" then
    ok, err = run({ "unzip", "-q", "-o", archive, "-d", tmp })
    if not ok then ok, err = run({ "python3", "-m", "zipfile", "-e", archive, tmp }) end
  else
    -- Windows' tar (bsdtar) reads zip too
    ok, err = run({ "tar", "-xf", archive, "-C", tmp })
  end
  os.remove(archive)
  if not ok then common.rm(tmp, true) return nil, "can't unpack: " .. err end
  local unpacked = rel.unpacked or r.unpacked
  local dest = dir .. PATHSEP .. name
  common.rm(dest, true)
  local renamed, rename_err = os.rename(unpacked and (tmp .. PATHSEP .. unpacked) or tmp, dest)
  common.rm(tmp, true)
  if not renamed then return nil, rename_err end
  local exe = tools.path(name)
  if PLATFORM ~= "Windows" then run({ "chmod", "+x", exe }) end
  if not system.get_file_info(exe) then return nil, "no " .. exe .. " in it" end
  return exe
end

-- name -> { patterns, on_ready(exe) } of servers missing: offered when a file opens that
-- matches; declined or offered ones aren't again this session
local watched, offered = {}, {}

---Offers to download `name` when a file matching one of `patterns` opens (unless found by
---then); `on_ready(exe)` once it's there. Again with the same name: replaces the last.
function tools.watch(name, patterns, on_ready)
  if not release(name) then return end
  watched[name] = { patterns = patterns, on_ready = on_ready }
end

local function offer(names)
  local lines = {}
  for _, name in ipairs(names) do
    offered[name] = true
    local rel, r = release(name)
    table.insert(lines, string.format("  %s %s (%s)", name, r.version, rel.size))
  end
  core.nag_view:show("Language servers",
    "Code intelligence for this file needs " .. table.concat(names, " and ") .. ", which "
      .. (#names == 1 and "isn't" or "aren't") .. " installed. Download from GitHub into\n"
      .. "  " .. common.home_encode(tools_dir()) .. "?\n" .. table.concat(lines, "\n"), {
    { text = "Download", default_yes = true },
    { text = "Not now", default_no = true },
  }, function(item)
    if item.text ~= "Download" then return end
    core.add_thread(function()
      for _, name in ipairs(names) do
        local task = core.add_task("Downloading " .. name)
        local exe, err = download(name)
        task:done()
        if exe then
          core.log("Downloaded %s into %s", name, common.home_encode(tools_dir()))
          local w = watched[name]
          watched[name] = nil
          if w then w.on_ready(exe) end
        else
          core.error("Can't download %s: %s", name, err)
        end
      end
    end)
  end, "info")
end

local function check(doc)
  if not doc or not doc.filename then return end
  local names = {}
  for name, w in pairs(watched) do
    if not offered[name] and not tools.find(name) then
      for _, pattern in ipairs(w.patterns) do
        if doc.filename:find(pattern) then table.insert(names, name) break end
      end
    end
  end
  if #names > 0 then
    table.sort(names)
    offer(names)
  end
end

local open_doc = RootView.open_doc
function RootView:open_doc(doc, ...)
  local view = open_doc(self, doc, ...)
  check(doc)
  return view
end

return tools
