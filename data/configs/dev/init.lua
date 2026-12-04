-- lite-xl set up for C/C++ and Python development: code intelligence (clangd, ty, ruff),
-- build and debug (make/CMake, gdb), terminal tabs, git, Python cells and spell check,
-- with VS Code-style tab keys and a Qt Creator-like look (the add-ons it turns on,
-- config.addons, and their settings). Not loaded unless a user module asks for it, as
-- the first start offers and the default user module suggests:
--
--   core.reload_module("configs.dev")
--
-- (reload_module, so that it runs again with the user module: when that's saved, and on
-- changing project). Settings for one machine go in the user module, after that line.

local core = require "core"
local keymap = require "core.keymap"
local config = require "core.config"
local style = require "core.style"
local common = require "core.common"

------------------------------ Plugins ---------------------------------------

-- the add-ons this config uses (configs/dev/addons.lua, which the first start reads to
-- install what's missing before its restart): ours (shipped with lite-xl in data/addons,
-- where none is on unless listed) are turned on; upstream ones found nowhere (nerdicons'
-- font) are installed by the plugin manager, after asking. The others of ours stay off;
-- plugin-manager:show lists them all, to turn on and off.
-- (a copy: a user module adding to config.addons leaves the list as it is)
config.addons = { table.unpack((require "configs.dev.addons")) }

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
-- the header bar (the title bar, borderless): Breeze Dark's window colors while
-- focused, Breeze's while not
style.headerbar = { common.color "#31363b" }
style.headerbar_text = { common.color "#fcfcfc" }
style.headerbar_dim = { common.color "#a1a9b1" }
style.headerbar_inactive = { common.color "#eff0f1" }
-- text closer to the gutter's fill than the default half padding
style.gutter_gap = math.floor(style.padding.x / 4)

--------------------------- Key bindings -------------------------------------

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
local menlo
local code_fonts = {
  (os.getenv("XDG_DATA_HOME") or HOME .. "/.local/share") .. "/fonts/Menlo-Regular.ttf",
  HOME .. "/.fonts/Menlo-Regular.ttf",
  (os.getenv("WINDIR") or "C:\\Windows") .. "\\Fonts\\MesloLGXS-Regular.ttf",
  (os.getenv("LOCALAPPDATA") or "") .. "\\Microsoft\\Windows\\Fonts\\MesloLGXS-Regular.ttf",
}
for _, path in ipairs(code_fonts) do
  if system.get_file_info(path) then
    style.code_font = renderer.font.load(path, 12)
    menlo = true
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

------------------------------ Settings ---------------------------------------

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

-- terminal plugin: an xterm's colors (white on black, its palette), shown as given
-- (no contrast adjustment)
config.plugins.terminal.background = { common.color "#000000" }
config.plugins.terminal.text = { common.color "#ffffff" }
config.plugins.terminal.minimum_contrast_ratio = 0
if menlo then
  -- compact, as urxvt's letterSpace -3: 13 px cells for Menlo at 24 px, whose advance
  -- is 14.40625 px (7 px at 12 px, where cells round up); and 29 px rows (its line
  -- height is 27 px)
  config.plugins.terminal.letter_spacing = (13 - 14.40625) / 24
  config.plugins.terminal.line_spacing = 2 / 24
end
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

-- Language servers: found as LITE_CLANGD (LITE_TY, LITE_RUFF), the user dir's tools/, or
-- on PATH; else offered for download into tools/ the first time a file they'd handle
-- opens (configs/dev/tools.lua), and set up when it's there.
local tools = require "configs.dev.tools"
local function server(name, setup)
  local exe = tools.find(name)
  if exe then return setup(exe) end
  local lspconfig = require "plugins.lsp.config"
  tools.watch(name, lspconfig[name].get_options().file_patterns, function(downloaded)
    setup(downloaded)
    require("plugins.lsp").start_servers()
  end)
end

-- clangd for C/C++ (lsp plugin).
-- Easy on memory, for small machines and large projects: one worker thread
-- (background indexing with two exhausted 8 GB on a 2-core machine without
-- swap), low-priority indexing, and preambles on disk rather than in memory.
-- No #include added when accepting a completion: missing includes are added on
-- request, with the "Add #include" fix (ctrl+. on the error, lsp:code-actions).
server("clangd", function(clangd)
  local lspconfig = require "plugins.lsp.config"
  local command = {
    clangd,
    "--background-index", "--background-index-priority=low",
    "-j=1", "--pch-storage=disk", "--header-insertion=never"
  }
  if PLATFORM == "Linux" then
    -- glibc builds only: clangd elsewhere (Windows) rejects it and exits
    table.insert(command, "--malloc-trim")
    -- lets clangd ask g++ for its include paths, where the compile commands (or a
    -- clangd config's CompileFlags.Compiler) say g++, so that it sees the libstdc++
    -- the build uses rather than the newest GCC's, which clang picks
    table.insert(command, "--query-driver=/usr/bin/*g++*")
  end
  -- one malloc arena: with glibc's default (one per thread, up to 8 per core),
  -- memory each thread's parsing and indexing freed stays in its arena (clangd held
  -- 1.15 GB for 300 MB in use; with one, 510 MB, as fast: -j=1 is one busy
  -- thread). Other allocators ignore it.
  lspconfig.clangd.setup { command = command, env = { MALLOC_ARENA_MAX = "1" } }
end)

-- Python: ty for types, completion and navigation, ruff for lint diagnostics and
-- formatting; the lsp plugin runs both on .py files.
-- ty finds packages from VIRTUAL_ENV or the project's .venv, else python3 on PATH.
for _, name in ipairs({ "ty", "ruff" }) do
  server(name, function(exe)
    local lspconfig = require "plugins.lsp.config"
    local command = { table.unpack(lspconfig[name].get_options().command) }
    command[1] = exe
    lspconfig[name].setup { command = command }
  end)
end

---------------------------- Miscellaneous -------------------------------------

config.max_project_files = 20000
-- not in the project's files: build directories and dotfiles (.git, .venv, ...), as
-- well as the defaults (once: this runs again on a reload)
for _, pattern in ipairs({ "^build$", "^%." }) do
  local found = false
  for _, p in ipairs(config.ignore_files) do found = found or p == pattern end
  if not found then table.insert(config.ignore_files, pattern) end
end

config.line_limit = 110
config.highlight_current_line = false

-- tabs as wide as their names, up to config.max_tab_width
config.fit_tab_width = true

config.force_scrollbar_status = "expanded"
config.disabled_transitions.scroll = true  -- scroll instantly, no ease-out
