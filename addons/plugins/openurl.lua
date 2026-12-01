-- mod-version:3
-- Ctrl+click opens the link under the mouse: a URL (with or without a protocol) or a
-- DOI in the browser, a [[wiki link]] or the path of an existing file (optionally
-- with :line[:col]) in the editor. Links can be underlined; paths are underlined
-- only under the mouse while ctrl is held. "Search Web" in the context menu
-- searches for the selection. Ported from a SciTE script (url.lua).
--
-- A binary file's path opens in the system's program for it (an image in the
-- image viewer), a directory's (with a '/' in it) in the file manager; right click on a link for the other ways to open it, and to
-- copy it. Other views find and open links with the module this returns (the
-- terminal's).
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"
local keymap = require "core.keymap"
local DocView = require "core.docview"
local ContextMenu = require "core.contextmenu"

config.plugins.openurl = common.merge({
  -- underline links in documents
  underline = true,
  -- DOIs open as doi_url .. doi
  doi_url = "https://sci-hub.box/",
  -- the selection is searched for at search_url .. query
  search_url = "https://www.google.com/search?q=",
  -- command that opens URLs, given the URL as its argument; empty for the
  -- system's default handler (system.open_url)
  launcher = "",
  config_spec = {
    name = "Open URL",
    {
      label = "Underline Links",
      description = "Underline URLs, DOIs and [[wiki links]] in documents.",
      path = "underline",
      type = "toggle",
      default = true,
    },
    {
      label = "DOI URL",
      description = "URL a DOI is appended to when opened.",
      path = "doi_url",
      type = "string",
      default = "https://sci-hub.box/",
    },
    {
      label = "Search URL",
      description = "URL the selection is appended to by Search Web.",
      path = "search_url",
      type = "string",
      default = "https://www.google.com/search?q=",
    },
    {
      label = "Launcher",
      description = "Command that opens URLs; empty for the system's default.",
      path = "launcher",
      type = "string",
      default = "",
    },
  }
}, config.plugins.openurl)


local URL_TAIL = "/[^%s'\"<>]+"

-- in priority order: a match overlapping an earlier one is dropped (e.g. the host of
-- a URL as a URL without protocol, or a DOI inside a doi.org URL)
local link_patterns = {
  { kind = "wiki", prefix = "%[%[([^%]]+)%]%]" },
  { kind = "url", prefix = "[a-z]+://[%w%-%.]+", suffix = URL_TAIL },
  { kind = "host", prefix = "[%w%-%.]+%.com%f[^%w]", suffix = URL_TAIL },
  { kind = "host", prefix = "[%w%-%.]+%.org%f[^%w]", suffix = URL_TAIL },
  { kind = "host", prefix = "[%w%-%.]+%.edu%f[^%w]", suffix = URL_TAIL },
  { kind = "host", prefix = "[%w%-%.]+%.net%f[^%w]", suffix = URL_TAIL },
  { kind = "host", prefix = "www%.[%w%-%.]+", suffix = URL_TAIL },
  -- registrants have 4+ digits; fewer would match divisions like 10.5/2 in code
  { kind = "doi", prefix = "%f[%w]10%.%d%d%d%d+/[%w%-%.%(%)/:_;]+" },
}

local function overlaps(links, s, e)
  for _, l in ipairs(links) do
    if s <= l.stop and e >= l.start then return true end
  end
  return false
end

-- all matches of prefix (+ optional suffix) in text, without trailing punctuation
-- and without a trailing ')' that has no '(' in the link (the link is in parentheses)
local function find_matches(text, p, links)
  local init = 1
  while true do
    local s, e, capture = text:find(p.prefix, init)
    if not s then break end
    if p.suffix then
      local _, se = text:find("^" .. p.suffix, e + 1)
      e = se or e
    end
    init = e + 1
    -- open parentheses in the link; can't use %b() since URLs can have unbalanced ones
    local _, opens = text:sub(s, e):gsub("%(", "")
    local _, closes = text:sub(s, e):gsub("%)", "")
    while e >= s do
      local last = text:sub(e, e)
      if last == "," or last == "." or last == ":" or last == ";" then
        e = e - 1
      elseif last == ")" and closes > opens then
        e, closes = e - 1, closes - 1
      else
        break
      end
    end
    if e >= s and not overlaps(links, s, e) then
      table.insert(links, { start = s, stop = e, kind = p.kind, target = capture or text:sub(s, e) })
    end
  end
end

-- links by line text; cleared when large, as lines change
local cache, cache_size = {}, 0

local function get_links(text)
  local links = cache[text]
  if links then return links end
  links = {}
  -- every pattern needs one of these
  if text:find("[%.:%[]") then
    for _, p in ipairs(link_patterns) do find_matches(text, p, links) end
  end
  if cache_size >= 2000 then cache, cache_size = {}, 0 end
  cache[text], cache_size = links, cache_size + 1
  return links
end

-- characters of file paths; a path is a run of them with a '/' or a '.' in it
local PATH_CHAR = "[%w_%-%.~+@/]"

-- the path of an existing file or directory, absolute (or ~/) or relative to one
-- of dirs, and its type ("file" or "dir")
local function resolve_path(dirs, name)
  name = common.home_expand(name)
  local candidates = {}
  if common.is_absolute_path(name) then
    candidates[1] = name
  else
    for _, dir in ipairs(dirs) do
      table.insert(candidates, dir .. PATHSEP .. name)
    end
  end
  for _, path in ipairs(candidates) do
    local info = system.get_file_info(path)
    if info and (info.type == "file" or info.type == "dir") then
      return common.normalize_path(path), info.type
    end
  end
end

-- the last path looked up: paths are looked up under the mouse as it moves and
-- each frame while ctrl is held
local last_key, last_path

-- a link to the existing file or directory whose path contains byte col of
-- text, if any. A directory's needs a '/' and a name: not a sentence's period or
-- a lone slash.
local function path_at(text, col, dirs)
  if not text:sub(col, col):find(PATH_CHAR) then return end
  local s, e = col, col
  while s > 1 and text:sub(s - 1, s - 1):find(PATH_CHAR) do s = s - 1 end
  while text:sub(e + 1, e + 1):find(PATH_CHAR) do e = e + 1 end
  -- a sentence's period after it
  while e > s and text:sub(e, e) == "." do e = e - 1 end
  if col > e then return end
  local name = text:sub(s, e)
  if not name:find("[/.]") then return end
  local key = table.concat({ table.concat(dirs, "\1"), s, e, text }, "\0")
  if key ~= last_key then
    last_key, last_path = key, nil
    local target, type = resolve_path(dirs, name)
    if type == "dir" and (not name:find("/") or name:find("^[./~]*$")) then target = nil end
    if type == "dir" and target then
      last_path = { start = s, stop = e, kind = "dir", target = target }
    elseif target then
      last_path = { start = s, stop = e, kind = "path", target = target }
      -- compilers' and debuggers' file:line:col
      local suffix, l, c = text:match("^(:(%d+):?(%d*))", e + 1)
      if suffix then
        last_path.stop = e + #suffix
        last_path.line, last_path.col = tonumber(l), tonumber(c)
      end
    end
  end
  return last_path
end

local openurl = {}

---A link in a text: `kind` is "url", "host" (a URL without protocol), "doi",
---"wiki", "path" (a file's) or "dir" (a directory's); `target` is what it opens
---(for a path or dir, the absolute path); `start` and `stop` are its first and last bytes; a path's `line` and
---`col` are where to go in the file (path:line:col), if given.
---@class plugins.openurl.link
---@field kind "url"|"host"|"doi"|"wiki"|"path"|"dir"
---@field target string
---@field start integer
---@field stop integer
---@field line integer?
---@field col integer?

---The link containing byte col of text, if any. A path is a link if it's an
---existing file's or directory's (with a '/' in it): absolute (or ~/), or relative to one of dirs.
---@param text string
---@param col integer
---@param dirs string[]
---@return plugins.openurl.link?
function openurl.link_at(text, col, dirs)
  for _, l in ipairs(get_links(text)) do
    if l.start <= col and col <= l.stop then return l end
  end
  return path_at(text, col, dirs)
end

-- where a doc's relative paths are looked for: its directory, then the projects'
local function doc_dirs(doc)
  local dirs = {}
  if doc.abs_filename then dirs[1] = common.dirname(doc.abs_filename) end
  for _, dir in ipairs(core.project_directories) do table.insert(dirs, dir.name) end
  return dirs
end

-- the link containing byte col of line, if any
local function link_at(doc, line, col)
  return openurl.link_at(doc.lines[line], col, doc_dirs(doc))
end

-- the link under the screen position x, y of dv, if any, and its line
local function link_at_point(dv, x, y)
  if dv.hovering_gutter then return end
  local line, col = dv:resolve_screen_position(x, y)
  local lx, ly = dv:get_line_screen_position(line, col)
  if y < ly or y >= ly + dv:get_line_height() then return end
  -- col is the nearest character boundary: left of it is the previous character
  if x < lx then col = col - 1 end
  return link_at(dv.doc, line, col), line
end


local function launch(url)
  core.log("Opening %s", url)
  local launcher = config.plugins.openurl.launcher
  if launcher and launcher ~= "" then
    process.start({ launcher, url }, { detach = true })
  else
    local ok, err = system.open_url(url)
    if not ok then core.error("Can't open %s: %s", url, err) end
  end
end

local function escape_pattern(s)
  return s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
end

local function open_wiki(dir, target)
  local name, section = target:match("^([^#]*)#?(.*)$")
  -- look in the doc's directory, then its parents
  while dir do
    for _, ext in ipairs({ "", ".md", ".mdwn", ".txt" }) do
      local path = dir .. PATHSEP .. name .. ext
      local info = system.get_file_info(path)
      if info and info.type == "file" then
        local dv = core.root_view:open_doc(core.open_doc(path), { preview = true })
        if section ~= "" then
          local heading = "^#+%s*" .. escape_pattern(section) .. "%s*#*%s*$"
          for i, text in ipairs(dv.doc.lines) do
            if text:match(heading) then
              dv.doc:set_selection(i, 1)
              dv:scroll_to_line(i, true, true)
              break
            end
          end
        end
        return
      end
    end
    dir = common.dirname(dir)
  end
  core.error("No file found for [[%s]]", target)
end

---Opens a file, at line and col if given.
---@param path string
---@param line integer?
---@param col integer?
function openurl.open_file(path, line, col)
  local dv = core.root_view:open_doc(core.open_doc(core.normalize_to_project_dir(path)),
    { preview = true })
  if line then
    dv.doc:set_selection(line, col or 1)
    dv:scroll_to_line(line, true, true)
  end
end

---Opens a URL in the browser (or the configured launcher).
openurl.launch = launch

---Whether a file is binary, as hexview tells (a NUL in its first bytes, unless
---it's one of its text_files): such a file opens in the system's program for it.
---@param path string
---@return boolean
function openurl.is_binary_file(path)
  local hexview = type(config.plugins.hexview) == "table" and config.plugins.hexview or {}
  for _, pattern in ipairs(hexview.text_files or {}) do
    if path:find(pattern) then return false end
  end
  local fp = io.open(path, "rb")
  if not fp then return false end
  local head = fp:read(hexview.detect_bytes or 8000) or ""
  fp:close()
  return head:find("\0", 1, true) ~= nil
end

-- what Windows' "open" runs rather than shows: programs, installers, shortcuts
-- and scripts (by extension; lowercase)
local RUN_EXTENSIONS = {}
for ext in ([[exe com bat cmd msi msp mst scr pif lnk url cpl ps1 psm1 vbs vbe js jse
    wsf wsh hta reg inf appref-ms application gadget msc jar]]):gmatch("%S+") do
  RUN_EXTENSIONS[ext] = true
end

---Whether a file is a program the system's "open" would run rather than show:
---an executable by its first bytes (ELF, Mach-O, Windows' MZ; on any platform:
---Wine runs those), or on Windows by its extension (scripts, shortcuts...).
---@param path string
---@return boolean
function openurl.is_executable(path)
  if PLATFORM == "Windows" then
    local ext = path:match("%.([^.\\/]+)$")
    if ext and RUN_EXTENSIONS[ext:lower()] then return true end
  end
  local fp = io.open(path, "rb")
  if not fp then return false end
  local head = fp:read(4) or ""
  fp:close()
  return head == "\127ELF" or head:sub(1, 2) == "MZ"
    or head == "\xFE\xED\xFA\xCE" or head == "\xFE\xED\xFA\xCF"
    or head == "\xCE\xFA\xED\xFE" or head == "\xCF\xFA\xED\xFE"
    or head == "\xCA\xFE\xBA\xBE" -- universal binary (also Java classes)
end

---Whether a link's file opens in the system's program for it by default: a
---binary file, unless it's a program (which that would run: it opens in the
---editor), or the link has a line to go to.
---@param link plugins.openurl.link
---@return boolean
function openurl.opens_externally(link)
  return link.kind == "path" and not link.line and openurl.is_binary_file(link.target)
    and not openurl.is_executable(link.target)
end

-- a path as a file:// URL, its bytes other than unreserved ones and / encoded
local function file_url(path)
  return "file://" .. path:gsub("[^%w%-%._~/]", function(c)
    return string.format("%%%02X", c:byte())
  end)
end

---Opens a file in the system's program for it. A program is run.
---@param path string
function openurl.open_external(path)
  core.log("Opening %s", path)
  -- macOS opens URLs only: a path has no scheme
  local ok, err = system.open_url(PLATFORM == "Mac OS X" and file_url(path) or path)
  if not ok then core.error("Can't open %s: %s", path, err) end
end

-- whether a program is on PATH
local function on_path(name)
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    if system.get_file_info(dir .. "/" .. name) then return true end
  end
  return false
end

---Opens a directory in the system's file manager. On Linux, through the
---FileManager1 D-Bus interface (Thunar, Nautilus, Dolphin, Nemo...): the
---default program for directories may be an editor whose desktop file claims
---them; else, or if that fails, the system's default (xdg-open).
---@param path string
function openurl.open_folder(path)
  core.log("Opening %s", path)
  if PLATFORM == "Linux" and on_path("dbus-send") then
    core.add_thread(function()
      local proc = process.start({ "dbus-send", "--session", "--print-reply",
        "--dest=org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
        "org.freedesktop.FileManager1.ShowFolders",
        -- file_url encodes ',' (array:string's separator)
        "array:string:" .. file_url(path), "string:" }, {
        stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD })
      while proc:running() do coroutine.yield(0.05) end
      if proc:returncode() ~= 0 then openurl.open_external(path) end
    end)
  else
    openurl.open_external(path)
  end
end

---Opens a link: a file in the editor (a binary one, without a line to go to,
---in the system's program for it, unless it's a program), the rest in the
---browser, a directory in the file manager; `how` overrides where a file opens. A wiki link's file is looked for in dir (default: the
---project's), then its parents.
---@param link plugins.openurl.link
---@param dir string?
---@param how? "editor"|"external"
function openurl.open(link, dir, how)
  if link.kind == "path" then
    if how == "external" or (how == nil and openurl.opens_externally(link)) then
      openurl.open_external(link.target)
    else
      openurl.open_file(link.target, link.line, link.col)
    end
  elseif link.kind == "dir" then
    openurl.open_folder(link.target)
  elseif link.kind == "wiki" then
    open_wiki(dir or core.project_dir, link.target)
  elseif link.kind == "url" then
    launch(link.target)
  elseif link.kind == "host" then
    launch("http://" .. link.target)
  elseif link.kind == "doi" then
    launch(config.plugins.openurl.doi_url .. link.target)
  end
end

---The context menu's rows for a link, ending in a divider: Open (a directory's:
---in the file manager), for a file the other
---way to open a file (the editor for one Open gives the system's program,
---else that program, but not for a program, which it would run), and Copy.
---@param link plugins.openurl.link
---@param dir string?
---@return core.contextmenu.item[]
function openurl.menu_items(link, dir)
  local rows = { { text = link.kind == "dir" and "Open in File Manager" or "Open",
    command = function() openurl.open(link, dir) end } }
  if link.kind == "dir" then
    table.insert(rows, { text = "Copy Path",
      command = function() system.set_clipboard(link.target) end })
  elseif link.kind == "path" then
    if openurl.opens_externally(link) then
      table.insert(rows, { text = "Open in Editor",
        command = function() openurl.open(link, dir, "editor") end })
    elseif not openurl.is_executable(link.target) then
      -- (a program's default app runs it)
      table.insert(rows, { text = "Open in Default App",
        command = function() openurl.open(link, dir, "external") end })
    end
    local reference = link.target .. (link.line and ":" .. link.line or "")
      .. (link.line and link.col and ":" .. link.col or "")
    table.insert(rows, { text = "Copy Path",
      command = function() system.set_clipboard(reference) end })
  elseif link.kind ~= "wiki" then
    local url = link.kind == "host" and "http://" .. link.target
      or link.kind == "doi" and config.plugins.openurl.doi_url .. link.target
      or link.target
    table.insert(rows, { text = "Copy Link", command = function() system.set_clipboard(url) end })
  end
  table.insert(rows, ContextMenu.DIVIDER)
  return rows
end

local function open_link(dv, link)
  openurl.open(link, dv.doc.abs_filename and common.dirname(dv.doc.abs_filename))
end


command.add(function(x, y)
  local dv = core.active_view
  if not (x and y and dv:extends(DocView)) then return false end
  local link = link_at_point(dv, x, y)
  return link ~= nil, dv, link
end, {
  ["open-url:open-at-mouse"] = open_link,
})
command.hidden["open-url:open-at-mouse"] = true

command.add(function()
  local dv = core.active_view
  if not dv:extends(DocView) then return false end
  local line, col = dv.doc:get_selection()
  -- the caret may be just after the link
  local link = link_at(dv.doc, line, col) or link_at(dv.doc, line, col - 1)
  return link ~= nil, dv, link
end, {
  ["open-url:open-at-caret"] = open_link,
})

-- query string encoding: whitespace runs as +, all but unreserved bytes as %XX
local function encode_query(text)
  text = text:match("^%s*(.-)%s*$"):gsub("%s+", " ")
  return (text:gsub("[^%w%-%._~ ]", function(c)
    return string.format("%%%02X", c:byte())
  end):gsub(" ", "+"))
end

local function has_selection()
  local dv = core.active_view
  return dv:extends(DocView) and dv.doc:has_selection(), dv
end

command.add(has_selection, {
  ["open-url:search-selection"] = function(dv)
    local text = dv.doc:get_text(dv.doc:get_selection())
    if text:find("%S") then
      launch(config.plugins.openurl.search_url .. encode_query(text))
    end
  end,
})

local menu_found, menu = pcall(require, "plugins.contextmenu")
if menu_found then
  -- a link's rows, first in the menu (the right click put the caret there)
  menu:register(function(x, y)
    local dv = core.active_view
    return x and y and dv:extends(DocView) and link_at_point(dv, x, y) ~= nil
  end, function(x, y)
    local dv = core.active_view
    local link = link_at_point(dv, x, y)
    return link and openurl.menu_items(link,
      dv.doc.abs_filename and common.dirname(dv.doc.abs_filename))
  end)
  table.insert(menu.itemset, 1, table.remove(menu.itemset))
  -- with its divider, only while there's a selection
  menu:register(has_selection, {
    menu.DIVIDER,
    { text = "Search Web", command = "open-url:search-selection" },
  })
end

-- added after lsp (plugins load by name), so links win over its ctrl+click
keymap.add { ["ctrl+1lclick"] = "open-url:open-at-mouse" }


local DocView_draw_line_text = DocView.draw_line_text
function DocView:draw_line_text(line, x, y)
  local lh = DocView_draw_line_text(self, line, x, y)
  local underline = config.plugins.openurl.underline
  if underline then
    for _, l in ipairs(get_links(self.doc.lines[line])) do
      self:draw_underline(line, x, y, l.start, l.stop + 1)
    end
  end
  -- the link ctrl+click would open (its underline drawn twice if underlined already)
  local hx, hy = self:get_ctrl_hover()
  if hx and self:resolve_screen_position(hx, hy) == line then
    local link = link_at_point(self, hx, hy)
    if link then
      self:draw_ctrl_hover(line, x, y, link.start, link.stop + 1)
    end
  end
  return lh
end


return openurl
