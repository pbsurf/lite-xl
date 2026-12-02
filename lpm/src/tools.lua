-- What lpm.lua gets from lpm.c's git, networking and archive code (libgit2, mbedtls, zlib,
-- liblzma, libzip), when lpm runs in lite-xl (`lite-xl lpm ...`, lpm.c built with LPM_LITE_XL):
-- the system's curl, git and tar instead, run with lite-xl's process API (no console windows
-- on Windows). Without git, a GitHub repository is downloaded as an archive of the commit,
-- branch or tag wanted (no incremental updates); other repositories need git.
--
-- Called by src/main.c with the data directory, the executable, and lite-xl's user dir when
-- it's EXEDIR/user (else nil: lpm's own default, as lite-xl's), before lpm.lua runs. Replaces system.request, init, fetch, reset,
-- extract and certs, and adds lpm's --datadir, --binary and --userdir for this lite-xl unless
-- given.
--
-- Environment: LPM_CURL, LPM_GIT and LPM_TAR name the programs (LPM_GIT empty: never git).

local datadir, exefile, default_userdir = ...
local process, system = process, system
local windows = PLATFORM == "windows"

---------------------------------------------------------------------------------------------
-- Arguments: this lite-xl's, unless given

local function has_option(name)
  for _, arg in ipairs(ARGV) do
    if arg == "--" .. name or arg:find("^%-%-" .. name:gsub("%-", "%%-") .. "=") then return true end
  end
  return false
end
if not has_option("datadir") then table.insert(ARGV, "--datadir=" .. datadir) end
if not has_option("binary") then table.insert(ARGV, "--binary=" .. exefile) end
if default_userdir and not has_option("userdir") then -- as lite-xl, before LITE_USERDIR
  table.insert(ARGV, "--userdir=" .. default_userdir)
end

---------------------------------------------------------------------------------------------
-- Running programs

-- On Windows, its own curl and tar (bsdtar) rather than whichever is first on PATH: Git for
-- Windows' tar is GNU tar, which takes C:\... for a remote host.
local function system_program(name)
  if windows then
    local path = (os.getenv("SystemRoot") or "C:\\Windows") .. "\\System32\\" .. name .. ".exe"
    if system.stat(path) then return path end
  end
  return name
end

local programs = {
  curl = os.getenv("LPM_CURL") or system_program("curl"),
  tar = os.getenv("LPM_TAR") or system_program("tar"),
  git = os.getenv("LPM_GIT") or "git",
  unzip = "unzip", -- for zip files where tar is GNU tar
  gzip = "gzip",   -- for a .gz of one file
}

-- On Windows the process API takes a command line: arguments quoted as the C runtime parses
-- them (backslashes are literal except before a quote, where they're doubled).
local function command_line(command)
  local args = {}
  for _, arg in ipairs(command) do
    if arg ~= "" and not arg:find('[%s"]') then
      args[#args + 1] = arg
    else
      local quoted = arg:gsub('(\\*)"', function(slashes) return slashes .. slashes .. '\\"' end)
      quoted = quoted:gsub("(\\+)$", "%1%1")
      args[#args + 1] = '"' .. quoted .. '"'
    end
  end
  return table.concat(args, " ")
end

-- Runs `command` (a table) to its end. Returns its exit code (nil if it couldn't start, with
-- the reason as the third value), its output and its error output.
local function run(command, options)
  local ok, proc = pcall(process.start, windows and command_line(command) or command, {
    cwd = options and options.cwd,
    stdin = process.REDIRECT_DISCARD,
  })
  if not ok then return nil, "", tostring(proc) end
  local out, err = {}, {}
  local out_open, err_open = true, true
  while out_open or err_open do
    local got = false
    if out_open then
      local s = proc:read_stdout(65536)
      if s == nil then out_open = false elseif #s > 0 then out[#out + 1] = s got = true end
    end
    if err_open then
      local s = proc:read_stderr(65536)
      if s == nil then err_open = false elseif #s > 0 then err[#err + 1] = s got = true end
    end
    if not got and (out_open or err_open) then proc:wait(20) end
  end
  return proc:wait(process.WAIT_INFINITE), table.concat(out), table.concat(err)
end

-- Runs `command`, raising an error with its error output if it fails. Returns its output.
local function check(command, options)
  local code, out, err = run(command, options)
  if code ~= 0 then
    local message = err:gsub("%s+$", "")
    if code == nil then
      message = "can't run " .. command[1] .. (message ~= "" and (": " .. message) or "")
    elseif message == "" then
      message = command[1] .. " failed (exit code " .. tostring(code) .. ")"
    end
    error(message, 0)
  end
  return out
end

local available = {}
local function have(name)
  if available[name] == nil then
    available[name] = programs[name] ~= "" and run({ programs[name], "--version" }) == 0
  end
  return available[name]
end

---------------------------------------------------------------------------------------------
-- Files

local function join(...) return table.concat({ ... }, PATHSEP) end

local function mkdirp(path)
  if system.stat(path) then return end
  local parent = path:match("^(.+)[/\\][^/\\]+$")
  if parent then mkdirp(parent) end
  system.mkdir(path)
end

local function rmrf(path)
  local stat = system.stat(path)
  if not stat then return end
  if stat.type == "dir" and not stat.symlink then
    for _, name in ipairs(system.ls(path)) do rmrf(join(path, name)) end
    system.rmdir(path)
  elseif stat.type == "dir" then
    system.rmdir(path) -- a directory link: the link only
  else
    local ok, err = os.remove(path)
    if not ok then error(err, 0) end
  end
end

local function read_file(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local content = file:read("*a")
  file:close()
  return content
end

local function write_file(path, content)
  local file = assert(io.open(path, "wb"))
  file:write(content)
  file:close()
end

local temporary_count = 0
local function temporary_path(suffix)
  temporary_count = temporary_count + 1
  local dir = os.getenv(windows and "TEMP" or "TMPDIR") or (windows and "." or "/tmp")
  return join(dir, string.format("lpm-%d-%d%s", os.time(), temporary_count, suffix or ""))
end

---------------------------------------------------------------------------------------------
-- HTTP(S): system.request(method, protocol, hostname, port, rest, target, callback, ...)
-- Returns the body (nil when written to `target`) and the headers lpm reads, of which there
-- are none: curl follows redirects itself. A response other than 2xx is an error.

local certificates = {} -- curl options from --ssl-certs

function system.certs(type, path)
  if type == "noverify" then certificates = { "--insecure" }
  elseif type == "dir" then certificates = { "--capath", path }
  elseif type == "file" then certificates = { "--cacert", path }
  else certificates = {} end -- "system": curl's own (on Windows, the certificate store)
end

local function curl(url, options)
  options = options or {}
  local command = { programs.curl, "--silent", "--show-error", "--fail", "--location", "--proto-redir", "=http,https" }
  for _, v in ipairs(certificates) do table.insert(command, v) end
  for _, v in ipairs(options.args or {}) do table.insert(command, v) end
  if options.head then table.insert(command, "--head") end
  table.insert(command, "--output")
  table.insert(command, options.target)
  table.insert(command, url)
  check(command)
end

function system.request(method, protocol, hostname, port, rest, target, callback)
  local default_port = (protocol == "https" and 443 or 80)
  local url = protocol .. "://" .. hostname .. ((port and tonumber(port) ~= default_port) and (":" .. port) or "") .. rest
  local body
  if target then
    curl(url, { target = target, head = method == "HEAD" })
  else
    local path = temporary_path()
    local ok, err = pcall(curl, url, { target = path, head = method == "HEAD" })
    body = read_file(path)
    os.remove(path)
    if not ok then error(err, 0) end
  end
  if callback then callback(true) end
  return body, {}
end

---------------------------------------------------------------------------------------------
-- Git: system.init(path, url), system.fetch(path, progress, refspec, depth, proxy),
-- system.reset(path, ref, "soft" | "mixed" | "hard")
--
-- Without git: init notes the remote in <path>/.lpm-remote; fetch only finds the default
-- branch (all it returns, when no refspec is given); reset downloads the archive of `ref`
-- and replaces the directory's files with it.

local REMOTE_FILE = ".lpm-remote"

local function github_repository(url)
  local owner, name = url:match("^https?://github%.com/([^/]+)/([^/]+)$")
  if not owner then owner, name = url:match("^https?://github%.com/([^/]+)/([^/]+)/$") end
  if not owner then owner, name = url:match("^git@github%.com:([^/]+)/([^/]+)$") end
  if not owner then return nil end
  return owner, name:gsub("%.git$", "")
end

local function remote_of(path)
  local url = read_file(join(path, REMOTE_FILE))
  if not url then error("not a repository lpm made without git: " .. path, 0) end
  url = url:gsub("%s+$", "")
  local owner, name = github_repository(url)
  if not owner then
    error("can't fetch " .. url .. " without git: only GitHub repositories are downloaded as archives; install git", 0)
  end
  return url, owner, name
end

function system.init(path, url)
  if have("git") then
    check({ programs.git, "init", "--quiet", path })
    check({ programs.git, "-C", path, "remote", "add", "origin", url })
  else
    mkdirp(path)
    write_file(join(path, REMOTE_FILE), url .. "\n")
  end
end

function system.fetch(path, progress, refspec, depth)
  local branch
  if have("git") then
    local command = { programs.git, "-C", path, "fetch", "--quiet", "--tags" }
    -- as lpm.c: a shallow fetch only when depth is false (never, as lpm.lua calls it)
    if depth == false then table.insert(command, "--depth=1") end
    table.insert(command, "origin")
    if refspec then table.insert(command, refspec) end
    check(command)
    if not refspec then
      local out = check({ programs.git, "-C", path, "ls-remote", "--symref", "origin", "HEAD" })
      branch = out:match("ref:%s*(%S+)%s+HEAD")
    end
  else
    local _, owner, name = remote_of(path)
    if not refspec then
      local target = temporary_path(".json")
      local ok, err = pcall(curl, "https://api.github.com/repos/" .. owner .. "/" .. name, { target = target })
      local json = read_file(target) or ""
      os.remove(target)
      if not ok then error(err, 0) end
      local default = json:match('"default_branch"%s*:%s*"([^"]+)"')
      branch = default and ("refs/heads/" .. default)
    end
  end
  if progress then progress(true) end
  return branch
end

function system.reset(path, ref, type)
  if have("git") then
    check({ programs.git, "-C", path, "reset", "--quiet", "--" .. (type or "soft"), ref })
    return
  end
  local _, owner, name = remote_of(path)
  -- lpm.lua asks for refs/tags/<name>, refs/remotes/origin/<branch> or a commit hash
  local archive_ref = ref:match("^refs/remotes/origin/(.+)$")
  archive_ref = archive_ref and ("refs/heads/" .. archive_ref) or ref
  local archive = temporary_path(".tar.gz")
  local ok, err = pcall(curl, "https://codeload.github.com/" .. owner .. "/" .. name .. "/tar.gz/" .. archive_ref, { target = archive })
  if not ok then
    os.remove(archive)
    error("can't download " .. ref .. " of " .. owner .. "/" .. name .. ": " .. err, 0)
  end
  for _, entry in ipairs(system.ls(path)) do
    if entry ~= REMOTE_FILE then rmrf(join(path, entry)) end
  end
  ok, err = pcall(check, { programs.tar, "-xzf", archive, "--strip-components=1", "-C", path })
  os.remove(archive)
  if not ok then error(err, 0) end
end

---------------------------------------------------------------------------------------------
-- Archives: system.extract(src, dst), .zip, .tar.gz, .tgz, .tar.xz, .txz into the directory
-- `dst`; a .gz of one file into the file `dst`.

function system.extract(src, dst)
  local name = src:lower()
  local tarball = name:find("%.tar%.gz$") or name:find("%.tgz$") or name:find("%.tar%.xz$") or name:find("%.txz$") or name:find("%.tar$")
  if name:find("%.zip$") then
    mkdirp(dst)
    -- bsdtar (Windows' tar) reads zip files; GNU tar doesn't
    if not windows and have("unzip") then
      check({ programs.unzip, "-q", "-o", src, "-d", dst })
    else
      check({ programs.tar, "-xf", src, "-C", dst })
    end
  elseif tarball then
    mkdirp(dst)
    check({ programs.tar, "-xf", src, "-C", dst })
  elseif name:find("%.gz$") then
    if not have("gzip") then error("can't extract " .. src .. ": needs gzip", 0) end
    write_file(dst, check({ programs.gzip, "-dc", src }))
  else
    error("can't extract " .. src .. ": unknown archive type", 0)
  end
end
