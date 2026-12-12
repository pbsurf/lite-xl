-- Python: in a project that looks like one (pyproject.toml, setup.py, a .venv,
-- requirements.txt, a .py file at its top, ...), targets running the current
-- file, each package with a __main__.py (`python -m package`), and checking the
-- project with ruff and ty if they're installed.
--
-- The interpreter is found as ty finds it, so that what runs is what was
-- checked: VIRTUAL_ENV, else the project's .venv, else python3 on PATH
-- (config.plugins.build.python overrides it); a venv's runs as if activated.
-- The cells add-on uses the same (python.interpreter, python.environment).
--
-- A file runs in the project's directory, with the arguments last used with
-- that file (ctrl+shift+e). Tracebacks are found as they're written: each
-- `File "...", line N` a location, the innermost one in the project the error,
-- with the exception as its message; runs' errors are the Problems list's, so
-- f4 goes to them. ruff's and ty's concise output (`file:line:col: ...`) is
-- read as warnings (ruff) and as ty says (`error[rule]`, `warning[rule]`).
local core = require "core"
local config = require "core.config"
local common = require "core.common"
local build = require "plugins.build"

local python = { priority = 1, run_problems = true }

local WINDOWS = PLATFORM == "Windows"
local PATH_SEP = WINDOWS and ";" or ":"

local function is_file(path)
  local info = system.get_file_info(path)
  return info ~= nil and info.type == "file"
end

---A program on PATH (with .exe on Windows), else nil.
function python.find_on_path(name)
  for dir in (os.getenv("PATH") or ""):gmatch("[^" .. PATH_SEP .. "]+") do
    for _, ext in ipairs(WINDOWS and { ".exe", "" } or { "" }) do
      local path = dir .. PATHSEP .. name .. ext
      if is_file(path) then return path end
    end
  end
end

local function venv_python(venv)
  local path = venv .. PATHSEP .. (WINDOWS and "Scripts\\python.exe" or "bin/python")
  return is_file(path) and path or nil
end

---The Python interpreter for a project directory (default: the project's):
---config.plugins.build.python (a path, or a name on PATH), else VIRTUAL_ENV's,
---else the directory's .venv's, else python3 (python on Windows) on PATH.
---@param dir? string
---@return string?
function python.interpreter(dir)
  dir = dir or core.root_project().path
  local configured = config.plugins.build.python
  if configured then
    return common.is_absolute_path(configured) and configured or python.find_on_path(configured)
  end
  local venv = os.getenv("VIRTUAL_ENV")
  return venv and venv_python(venv)
    or venv_python(dir .. PATHSEP .. ".venv")
    or python.find_on_path(WINDOWS and "python" or "python3")
end

---The variables to run an interpreter with: a venv's (one with pyvenv.cfg)
---as if activated, VIRTUAL_ENV and PATH; else none.
---@param interpreter string
---@return table<string, string>
function python.environment(interpreter)
  local bin = common.dirname(interpreter)
  local venv = bin and common.dirname(bin)
  if venv and is_file(venv .. PATHSEP .. "pyvenv.cfg") then
    return { VIRTUAL_ENV = venv, PATH = bin .. PATH_SEP .. (os.getenv("PATH") or "") }
  end
  return {}
end

---A tool beside the interpreter (a venv's), else on PATH.
local function find_tool(name)
  local interpreter = python.interpreter()
  local bin = interpreter and common.dirname(interpreter)
  local path = bin and bin .. PATHSEP .. name .. (WINDOWS and ".exe" or "")
  if path and is_file(path) then return path end
  return python.find_on_path(name)
end

local MARKERS = { "pyproject.toml", "setup.py", "setup.cfg", "requirements.txt", "Pipfile", ".venv" }

local function is_python_project(root)
  for _, name in ipairs(MARKERS) do
    if system.get_file_info(root .. PATHSEP .. name) then return true end
  end
  for _, name in ipairs(system.list_dir(root) or {}) do
    if name:find("%.py$") then return true end
  end
  return false
end

-- packages with a __main__.py, at the top or in src/ (src/ added to PYTHONPATH)
local function find_main_packages(root)
  local found = {}
  for _, base in ipairs({ "", "src" }) do
    local dir = base == "" and root or root .. PATHSEP .. base
    for _, name in ipairs(system.list_dir(dir) or {}) do
      if name:find("^[%a_][%w_]*$") and is_file(dir .. PATHSEP .. name .. PATHSEP .. "__main__.py") then
        table.insert(found, { name = name, src = base ~= "" and base or nil })
      end
    end
  end
  return found
end

function python.infer()
  local root = core.root_project().path
  if not is_python_project(root) then return nil end
  local targets = { { name = "Python file", info = "python", file = true } }
  for _, package in ipairs(find_main_packages(root)) do
    table.insert(targets, { name = "-m " .. package.name, info = "python", module = package.name, src = package.src })
  end
  if find_tool("ruff") then table.insert(targets, { name = "ruff check", info = "python", check = "ruff" }) end
  if find_tool("ty") then table.insert(targets, { name = "ty check", info = "python", check = "ty" }) end
  return targets
end

-- the file the "Python file" target runs: the active doc's if it's Python,
-- else the one active before, else the one run last
local last_file
local function is_python_doc(doc)
  return doc and doc.abs_filename and (doc.abs_filename:find("%.pyw?$") or (doc.syntax and doc.syntax.name == "Python"))
end
local function current_file()
  for _, view in ipairs({ core.active_view, core.last_active_view }) do
    if view and is_python_doc(view.doc) then return view.doc.abs_filename end
  end
  return last_file
end

---Remembered arguments are a file's own for the "Python file" target.
function python.arguments_key(target)
  if target.file then
    local file = current_file()
    return file and "python:" .. file or nil
  end
end

---What runs, as shown before the arguments when they're asked for.
function python.run_text(target)
  if target.file then
    local file = current_file()
    if not file then return "python" end
    local root = core.root_project().path
    return "python " .. (common.path_belongs_to(file, root) and common.relative_path(root, file) or common.home_encode(file))
  end
  return "python -m " .. target.module
end

function python.can_run(target) return target.check == nil end
function python.can_build(target) return target.check ~= nil end

---What a target runs, for running and debugging it: the interpreter, the
---file (absolute; saved first, so it runs as it is in the editor) or module,
---the arguments (those given, else those last used), the directory (the
---project's) and the environment (the interpreter's, with src/ on PYTHONPATH
---for a package there).
---@param arguments? string|string[]
---@return { interpreter: string, file?: string, module?: string, args: string[], cwd: string, env: table<string, string> }
function python.launch(target, arguments)
  local interpreter = python.interpreter()
  if not interpreter then error("no Python interpreter found (VIRTUAL_ENV, .venv, python3 on PATH)", 0) end
  -- (a module's are the target's: build.arguments_key's)
  local key = build.arguments_key(target)
  local text = arguments
  if text == nil and key then text = build.previous_arguments(key) end
  local launch = {
    interpreter = interpreter, cwd = core.root_project().path, env = python.environment(interpreter),
    args = type(text) == "table" and text or build.argument_string_to_table(text) or {},
  }
  if target.file then
    local file = current_file()
    if not file then error("no Python file to run", 0) end
    last_file = file
    for _, doc in ipairs(core.docs) do
      if doc.abs_filename == file and doc:is_dirty() then doc:save() end
    end
    launch.file = file
  else
    launch.module = target.module
    if target.src then
      local path = os.getenv("PYTHONPATH")
      launch.env.PYTHONPATH = target.src .. (path and path ~= "" and PATH_SEP .. path or "")
    end
  end
  return launch
end

function python.run(target, arguments)
  python.reset_parser()
  local l = python.launch(target, arguments)
  local cmd
  if l.file then
    local shown = common.path_belongs_to(l.file, l.cwd) and common.relative_path(l.cwd, l.file) or l.file
    cmd = { l.interpreter, shown, table.unpack(l.args) }
  else
    cmd = { l.interpreter, "-m", l.module, table.unpack(l.args) }
  end
  cmd.env, cmd.cwd = l.env, l.cwd
  return cmd
end

---Whether the debug add-on can debug a target: the file and module ones, under debugpy.
function python.can_debug(target) return target.check == nil end

---What the debug add-on runs for a target (its launch options): what Run
---runs, under debugpy.
function python.debug_options(target)
  local l = python.launch(target)
  return { adapter = "debugpy", python = l.interpreter, program = l.file, module = l.module,
    arguments = l.args, cwd = l.cwd, env = l.env }
end

function python.build(target, callback)
  python.reset_parser()
  local tool = find_tool(target.check)
  if not tool then error(target.check .. " isn't installed", 0) end
  local cmd = { tool, "check", "--output-format=concise" }
  local interpreter = python.interpreter()
  cmd.env = interpreter and python.environment(interpreter) or nil
  build.run_command(cmd, callback)
end

---------------------------------------------------------------- output

-- a traceback's frames so far, innermost last: their messages, whose type and
-- text are set once its exception line comes
local frames = {}

function python.reset_parser() frames = {} end

local function in_project(file)
  local root = core.root_project().path
  local path = common.is_absolute_path(file) and file or root .. PATHSEP .. file
  return common.path_belongs_to(common.normalize_path(path), root)
end

---A message in a line of output: a traceback's frame, or ruff's or ty's
---concise format, else as build.parse_compile_line finds it.
function python.parse_compile_line(line)
  -- a frame: `  File "x.py", line 12, in f` (no ", in" for a SyntaxError)
  local file, number, rest = line:match('^%s*File "(.-)", line (%d+)(.*)')
  if file then
    local where = rest:match("^, in (.*)")
    local message = { type = "info", file = file, line = tonumber(number), col = 1,
      message = where and ("in " .. where) or "" }
    table.insert(frames, message)
    return message
  end
  if #frames > 0 then
    -- the exception, at the start of a line (frames, their code and carets are
    -- indented): the innermost frame in the project is the error
    local exception = line:match("^([%a_][%w_.]*:.*)") or line:match("^([%a_][%w_.]*)%s*$")
    if exception then
      local error_frame = frames[#frames]
      for i = #frames, 1, -1 do
        if in_project(frames[i].file) then error_frame = frames[i] break end
      end
      error_frame.type = "error"
      error_frame.message = exception
      for _, frame in ipairs(frames) do
        if frame ~= error_frame then frame.message = frame.message .. (frame.message ~= "" and ": " or "") .. exception end
      end
      frames = {}
      core.redraw = true
      return nil
    end
    -- a chained exception's traceback starts afresh
    if line:find("^During handling of") or line:find("^The above exception") then frames = {} end
  end
  -- ruff (`F401 [*] message`) and ty (`error[rule] message`)
  local f, l, c, text = line:match("^%s*(%S[^:]*):(%d+):(%d+): (.*)")
  if f then
    local severity, rule, message = text:match("^(%a+)%[([%w%-]+)%] (.*)")
    if severity == "error" or severity == "warning" or severity == "info" then
      return { type = severity, file = f, line = tonumber(l), col = tonumber(c), message = rule .. ": " .. message }
    end
    local code, ruff_message = text:match("^(%u+%d+) (.*)")
    if code then
      ruff_message = ruff_message:gsub("^%[%*%] ", "")
      return { type = "warning", file = f, line = tonumber(l), col = tonumber(c), message = code .. ": " .. ruff_message }
    end
    -- ruff's syntax errors (`invalid-syntax: ...`), Python's own
    if text:find("^invalid%-syntax: ") or text:find("^SyntaxError: ") then
      return { type = "error", file = f, line = tonumber(l), col = tonumber(c), message = text }
    end
  end
  return build.parse_compile_line(line)
end

return python
