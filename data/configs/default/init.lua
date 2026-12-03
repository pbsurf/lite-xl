-- lite-xl's recommended setup (the fork's): our add-ons it turns on (config.addons), the
-- Qt Creator theme with a borderless window and header bar, key bindings and plugin
-- settings. Not loaded unless a user module asks for it, as the default one suggests:
--
--   core.reload_module("configs.default")
--
-- (reload_module, so that it runs again with the user module: when that's saved, and on
-- changing project). Settings for one machine go in the user module, after that line.

local core = require "core"
local keymap = require "core.keymap"
local config = require "core.config"
local style = require "core.style"
local common = require "core.common"

------------------------------ Plugins ---------------------------------------

-- the add-ons this config uses: ours (shipped with lite-xl in data/addons, where
-- none is on unless listed here) are turned on; upstream ones found nowhere are
-- installed by the plugin manager at the start, after asking. The others of ours
-- stay off; plugin-manager:show lists them all, to turn on and off.
config.addons = {
  -- ours
  "lsp", "lintplus", "widget", "shapes", "build", "debug", "cells", "repl",
  "language_yaml", "hexview", "tab_switcher", "tab_overflow", "menubar", "headerbar",
  "breadcrumbs", "highlight_selection", "search_ui", "navigate", "nerdicons",
  "terminal", "spellcheck", "openurl", "gitfiles", "gitkit", "qtcreator", "autoinsert",
  "lfautoinsert", "unsaved_lines", "paste_indent", "bracketmatch",
  -- upstream's (and nerdicons' font, which it needs)
  "language_make", "json",
}

-- no toolbars under the file browser: the main one's buttons are in the menus,
-- the build one's in the status bar's build menu
config.plugins.toolbarview = false
config.plugins.build = { toolbar = false }

-- no OS title bar: the header bar (headerbar plugin) is the title bar, with the
-- menu button, file browser toggle, back/forward and the window controls
config.borderless = true

-- plugins' key bindings to keep (false: none); unlisted plugins keep them all
config.plugin_keys = {
  -- none of build's shortcuts: its commands are in the status bar's build menu
  -- and the menubar; but clicking and escape in Build Messages stay
  build = { "lclick", "escape" },
}

------------------------------ Themes ----------------------------------------

-- light theme, matching Qt Creator (addons/colors/qtcreator.lua in lite-xl):
core.reload_module("colors.qtcreator")
-- the header bar (the title bar, borderless) as xfwm4 draws the other windows'
-- (~/.themes/Default-dark-active): Breeze Dark's window colors while focused,
-- Breeze's (the GTK theme's) while not
style.headerbar = { common.color "#31363b" }
style.headerbar_text = { common.color "#fcfcfc" }
style.headerbar_dim = { common.color "#a1a9b1" }
style.headerbar_inactive = { common.color "#eff0f1" }
-- text closer to the gutter's fill than the default half padding
style.gutter_gap = math.floor(style.padding.x / 4)

--------------------------- Key bindings -------------------------------------

-- key binding:
-- keymap.add { ["ctrl+escape"] = "core:quit" }

-- pass 'true' for second parameter to overwrite an existing binding

-- ctrl+tab cycles the current split's tabs in most-recently-used order
-- (tab_switcher plugin), as in VS Code: each tab press switches one tab further
-- back, and releasing ctrl ends it (only the tab you end on counts as visited).
-- ctrl+` does the same through every split's tabs, showing them in a list while
-- ctrl is held and switching on release. Moving between splits is alt+j/l/i/k.
-- ctrl+pageup/pagedown cycle in displayed order, as in browsers; moving tabs goes
-- to ctrl+shift+pageup/pagedown.
keymap.add({
  ["ctrl+tab"] = { "tab-switcher:previous-tab", "tab-switcher:switch-to-last-tab-in-current-split" },
  ["ctrl+shift+tab"] = { "tab-switcher:next-tab", "tab-switcher:switch-to-oldest-tab-in-current-split" },
  ["ctrl+`"] = { "tab-switcher:previous-tab", "tab-switcher:switch-to-last-tab" },
  ["ctrl+shift+`"] = { "tab-switcher:next-tab", "tab-switcher:switch-to-oldest-tab" },
  ["ctrl+pageup"] = "root:switch-to-previous-tab",
  ["ctrl+pagedown"] = "root:switch-to-next-tab",
  ["ctrl+shift+pageup"] = "root:move-tab-left",
  ["ctrl+shift+pagedown"] = "root:move-tab-right",
}, true)

-- ctrl+b toggles the file browser, as in VS Code, instead of building (build
-- plugin); in a terminal it still goes to the shell. Bindings made here come
-- before those plugins add; config.plugin_keys chooses which of theirs to keep.
keymap.add { ["ctrl+b"] = { "terminal:start-of-text", "treeview:toggle" } }

-- f9 toggles spell checking (as in SciTE)
keymap.add { ["f9"] = "spell-check:toggle" }

------------------------------- Fonts ----------------------------------------

-- The first of these that's installed (Menlo isn't free, so it's not part of this config;
-- Meslo LG XS is its Windows stand-in, in the system or the user's fonts), else the default
local code_fonts = {
  (os.getenv("XDG_DATA_HOME") or HOME .. "/.local/share") .. "/fonts/Menlo-Regular.ttf",
  HOME .. "/.fonts/Menlo-Regular.ttf",
  (os.getenv("WINDIR") or "C:\\Windows") .. "\\Fonts\\MesloLGXS-Regular.ttf",
  (os.getenv("LOCALAPPDATA") or "") .. "\\Microsoft\\Windows\\Fonts\\MesloLGXS-Regular.ttf",
}
for _, path in ipairs(code_fonts) do
  if system.get_file_info(path) then
    style.code_font = renderer.font.load(path, 12)
    break
  end
end

-- Fallbacks for characters a font lacks (Claude Code's ✳ spinner in a terminal
-- tab's title, other dingbats, braille, arrows, ...), drawn as a box otherwise: the
-- installed ones join the font's group, tried in order for each missing character.
-- DejaVu on Linux (Debian's path; Sans after Sans Mono for code, which lacks braille),
-- Segoe UI Symbol on Windows.
local function with_fallbacks(font, paths)
  -- on a reload of this file, the font may already be a group: start from its first
  if type(font) == "table" then font = font[1] end
  local group = { font }
  for _, path in ipairs(paths) do
    if system.get_file_info(path) then
      table.insert(group, renderer.font.load(path, font:get_size()))
    end
  end
  return #group > 1 and renderer.font.group(group) or font
end
local windows_fonts = (os.getenv("WINDIR") or "C:\\Windows") .. "\\Fonts\\"
style.font = with_fallbacks(style.font, {
  "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
  windows_fonts .. "seguisym.ttf",
})
style.big_font = style.font:copy(style.big_font:get_size())
style.code_font = with_fallbacks(style.code_font, {
  "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
  "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
  windows_fonts .. "seguisym.ttf",
})

-- customize fonts:
-- style.font = renderer.font.load(DATADIR .. "/fonts/FiraSans-Regular.ttf", 14)
-- style.code_font = renderer.font.load(DATADIR .. "/fonts/JetBrainsMono-Regular.ttf", 14)
--
-- DATADIR is the location of the installed Lite XL Lua code, default color
-- schemes and fonts.
-- USERDIR is the location of the Lite XL configuration directory.
--
-- font names used by lite:
-- style.font          : user interface
-- style.big_font      : big text in welcome screen
-- style.icon_font     : icons
-- style.icon_big_font : toolbar icons
-- style.code_font     : code
--
-- the function to load the font accept a 3rd optional argument like:
--
-- {antialiasing="grayscale", hinting="full", bold=true, italic=true, underline=true, smoothing=true, strikethrough=true}
--
-- possible values are:
-- antialiasing: grayscale, subpixel
-- hinting: none, slight, full
-- bold: true, false
-- italic: true, false
-- underline: true, false
-- smoothing: true, false
-- strikethrough: true, false

------------------------------ Plugins ----------------------------------------

-- disable plugin loading setting config entries:

-- disable plugin detectindent, otherwise it is enabled by default:
-- config.plugins.detectindent = false

-- The scale is the desktop's (its scale setting), or LITE_SCALE; set one here with
-- config.scale = 2.0
-- no ctrl+wheel zoom
config.plugins.scale.use_mousewheel = false

config.plugins.lineguide.enabled = true

-- strip trailing whitespace on save, the caret's line included; files always
-- end with a newline anyway
config.plugins.trimwhitespace.enabled = true
config.plugins.trimwhitespace.trim_caret_line = true

-- ctrl+`: true shows the list of tabs while ctrl is held; false switches
-- immediately, each further press going one tab further back in history
config.plugins.tab_switcher = { show_list = true }

-- lintplus (LSP diagnostics): squiggly underline under each problem's range;
-- the message shows on mouse hover (lsp plugin) and in the status bar
config.lint = { lens_style = "squiggle", inline_messages = false }
-- hover shows errors and warnings; ctrl+hover also symbol info and hints
config.plugins.lsp = { mouse_hover_mode = "important" }
-- debug: no f5 / f8 (start) or f9 (breakpoint) outside a debug session;
-- start from the menu or Do Command (ctrl+f8 runs to the cursor, starting if
-- need be), click the gutter for breakpoints
config.plugins.debug = { idle_keys = false }
-- word completions only on ctrl+space; LSP's still pop up while typing
config.plugins.autocomplete.symbols_on_typing = false

-- Qt Creator style matching parens: red on green (colors from the theme)
config.plugins.bracketmatch.style = "block"
config.plugins.bracketmatch.color_char = true

-- terminal plugin: colors of the system terminal (urxvt: white on black, its
-- default palette), shown as given (no contrast adjustment)
config.plugins.terminal.background = { common.color "#000000" }
config.plugins.terminal.text = { common.color "#ffffff" }
config.plugins.terminal.minimum_contrast_ratio = 0
-- compact like urxvt: 13 px cells for the same 24 px Menlo, whose advance is 14.45 px
-- (urxvt's letterSpace -3 applies to cells sized by the widest ASCII glyph, 16 px)
config.plugins.terminal.letter_spacing = (13 - 14.45) / 24
-- and 29 px rows (Menlo's line height here is 27 px)
config.plugins.terminal.line_spacing = 2 / 24
-- ANSI colors 0-15 (black red green yellow blue magenta cyan white, then bright),
-- changed in place once the plugin has loaded: setting `colors` would replace all
-- 256 (16-255 are the standard xterm cube and grays)
core.add_thread(function()
  local palette = {
    "#000000", "#cd0000", "#00cd00", "#cdcd00", "#0000cd", "#cd00cd", "#00cdcd", "#faebd7",
    "#404040", "#ff0000", "#00ff00", "#ffff00", "#0000ff", "#ff00ff", "#00ffff", "#ffffff",
  }
  for i, hex in ipairs(palette) do
    config.plugins.terminal.colors[i - 1] = { common.color(hex) }
  end
end)

-- path of the executable name: the first of candidates that exists, else from PATH
local function find_exe(name, candidates)
  local exe = PLATFORM == "Windows" and name .. ".exe" or name
  candidates = candidates or {}
  local sep = PLATFORM == "Windows" and ";" or ":"
  for dir in (os.getenv("PATH") or ""):gmatch("[^" .. sep .. "]+") do
    table.insert(candidates, dir .. PATHSEP .. exe)
  end
  for _, path in ipairs(candidates) do
    if path and system.get_file_info(path) then return path end
  end
end

-- clangd for C/C++ (lsp plugin): LITE_CLANGD if set, else one unzipped into the
-- user dir's tools/clangd (see lite-xl's README), else clangd from PATH; none: no
-- setup, rather than the lsp plugin retrying a missing server.
-- Limited for this 2-core, swapless machine: one worker thread (background
-- indexing ran two in parallel and exhausted memory on ~/maps/explore),
-- low-priority indexing, and preambles on disk rather than in memory.
-- No #include added when accepting a completion: missing includes are added on
-- request, with the "Add #include" fix (ctrl+. on the error, lsp:code-actions).
local clangd = find_exe("clangd", {
  os.getenv("LITE_CLANGD") or false,
  USERDIR .. PATHSEP .. "tools" .. PATHSEP .. "clangd" .. PATHSEP .. "bin"
    .. PATHSEP .. (PLATFORM == "Windows" and "clangd.exe" or "clangd"),
})
if clangd then
  local lspconfig = require "plugins.lsp.config"
  local command = {
    clangd,
    "--background-index", "--background-index-priority=low",
    "-j=1", "--pch-storage=disk", "--header-insertion=never"
  }
  if PLATFORM == "Linux" then
    -- glibc builds only: clangd elsewhere (Windows) rejects it and exits
    table.insert(command, "--malloc-trim")
    -- lets clangd ask g++ for its include paths: ~/.config/clangd/config.yaml
    -- makes g++ the compiler for C++ files, so clangd sees the libstdc++ the
    -- build uses rather than the newest GCC's, which clang picks
    table.insert(command, "--query-driver=/usr/bin/*g++*")
  end
  -- one malloc arena: with glibc's default (one per thread, up to 8 per core),
  -- memory each thread's parsing and indexing freed stays in its arena, and
  -- clangd on ~/maps/explore held 1.15 GB for 300 MB in use; with one, 510 MB,
  -- as fast (-j=1: one busy thread). Other allocators ignore it.
  lspconfig.clangd.setup { command = command, env = { MALLOC_ARENA_MAX = "1" } }
end

-- Python (pip install ty ruff): ty for types, completion and navigation, ruff for
-- lint diagnostics and formatting; the lsp plugin runs both on .py files. Set up
-- only if found, as clangd.
-- ty finds packages from VIRTUAL_ENV or the project's .venv, else python3 on PATH.
for _, name in ipairs({ "ty", "ruff" }) do
  if find_exe(name) then require("plugins.lsp.config")[name].setup {} end
end

---------------------------- Miscellaneous -------------------------------------

-- modify list of files to ignore when indexing the project:
-- config.ignore_files = {
--   -- folders
--   "^%.svn/",        "^%.git/",   "^%.hg/",        "^CVS/", "^%.Trash/", "^%.Trash%-.*/",
--   "^node_modules/", "^%.cache/", "^__pycache__/",
--   -- files
--   "%.pyc$",         "%.pyo$",       "%.exe$",        "%.dll$",   "%.obj$", "%.o$",
--   "%.a$",           "%.lib$",       "%.so$",         "%.dylib$", "%.ncb$", "%.sdf$",
--   "%.suo$",         "%.pdb$",       "%.idb$",        "%.class$", "%.psd$", "%.db$",
--   "^desktop%.ini$", "^%.DS_Store$", "^%.directory$",
-- }

config.max_project_files = 20000
config.ignore_files = { "^build$", "^%." }

config.line_limit = 110
config.highlight_current_line = false

-- tabs as wide as their names, up to config.max_tab_width
config.fit_tab_width = true

config.force_scrollbar_status = "expanded"
config.disabled_transitions.scroll = true  -- scroll instantly, no ease-out

-- Remaining issues --
-- * Markers (Bookmarks) needs a view showing all bookmarks in project
--  * maybe start from https://github.com/drmargarido/TodoTreeView/blob/master/todotreeview-xl.lua
-- * Build:
--  * wrap text in Build Messages; allow viewing even if successful
