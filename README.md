# Lite XL

[![CI]](https://github.com/lite-xl/lite-xl/actions/workflows/build.yml)
[![Discord Badge Image]](https://discord.gg/RWzqC3nx7K)

![screenshot-dark]

A lightweight text editor written in Lua, adapted from [lite].

* **[Get Lite XL]** — Download for Windows, Linux and Mac OS.
* **[Get plugins]** — Add additional functionality, adapted for Lite XL.
* **[Get color themes]** — Add additional colors themes.

Please refer to our [website] for the user and developer documentation,
including [build] instructions details. A quick build guide is described below.

Lite XL has support for high DPI display on Windows and Linux and,
since 1.16.7 release, it supports **retina displays** on macOS.

Please note that Lite XL is compatible with lite for most plugins and all color themes.
We provide a separate lite-xl-plugins repository for Lite XL, because in some cases
some adaptations may be needed to make them work better with Lite XL.
The repository with modified plugins is https://github.com/lite-xl/lite-xl-plugins.

The changes and differences between Lite XL and rxi/lite are listed in the
[changelog].

## This fork

Lite XL 2.1 (plugin API mod-version 3) with our changes on top, merged from
upstream's `release/v2.1.x`. Additions to the editor:

* **Tab overflow:** tabs scroll when they don't fit, with scroll buttons and a menu
  of all tabs at the end of the tab bar. Optionally (`config.fit_tab_width`), each
  tab is as wide as its name.
* **Tab tooltips and menu:** hovering a tab shows the file's full path, size and
  age (and git state, with gitfiles); right clicking it offers close others / to
  the right / all and copy path.
* **Bottom panel** (`core.panel`): tool views (project search and lsp results,
  build output and Problems, the terminal) are tabs in one split below the editor,
  rather than drawers and panels of their own. A tab's title is the view's status
  (`Search "foo": 42`, `Build lite-xl: failed, 3 errors` in red), with progress
  drawn behind it and details in its tooltip. A new search reuses its kind's
  italic tab; double-clicking that tab keeps it. Files never open there, and its
  tabs can be dragged or moved (tab menu) to the editor and back. It can be split
  like the editor. ctrl+j (`root:toggle-panel`; join lines moves to
  ctrl+shift+j), or the icon at the right end of the status bar, hides it with all
  its tabs, their programs running on, and shows it again (empty if it had none,
  to drag tabs to). The workspace saves it
  (the tabs that can be restored, like the debugger's) and restores it hidden.
* **Outer splits:** a split can span more than the split it's made from: a full
  height column beside a split of the editor above and below, or beside the
  bottom panel. ctrl+alt+shift+j/l/i/k (`root:split-<dir>-outer`) splits the
  outermost node sharing the active split's edge; a tab dropped within a few
  pixels of a split's edge does the same (the drop preview shows it).
  `root:move-to-edge-<dir>` moves the active tab to a new split along that edge
  of the editor area, above the panel (Vim's ctrl+w H/J/K/L).
* **Preview tabs** (`core.reusable`, from the ephemeral_tabs plugin, which this
  replaces): a file opened while browsing (a click in the tree, go to definition,
  a search result, ...; callers pass `{ preview = true }` to `RootView:open_doc`)
  replaces its split's previous preview tab until it's kept: by an edit, a double
  click on its tab or on the file in the tree, or dragging the tab. ctrl+p and
  ctrl+o open normal tabs. Previews show their name in italic and aren't restored
  with the workspace or listed in File > Open Recent until kept. The bottom
  panel's reused tabs and gitkit's commit view work the same way.
  `config.preview_tabs = false` turns file previews off.
* **Reopen closed tab:** ctrl+shift+t reopens the file whose tab was closed last
  (again for the one before), beside the tab that was next to it, at the cursor
  and scroll it had. Recent files (`core.recent_files`, kept between sessions)
  are ordered by when they were closed.
* **Open several files from ctrl+p:** tab marks the selected file and moves down
  (shift+tab up), as in fzf, or ctrl+click marks one;
  marks stay while you type to find others, and enter opens all the marked files.
* **Save All:** ctrl+shift+s (`core:save-all`, in place of Save As, which stays
  in the File menu) saves every modified file (unnamed ones aren't files yet).
* **Reloaded files:** a file reloaded from disk (autoreload) gets a status bar
  message and a dot on its tab's icon until the next input while it's active
  (`View:get_icon_badge`, drawn by icon plugins with `common.draw_icon_badge`).
* **Tooltips** behave alike and as usual elsewhere (`core.tooltip`): shown after
  `config.tooltip_delay`, kept while the pointer stays on their target, and shown
  at once when moving from one to another.
* **One gutter menu:** a right-click anywhere in the gutter (line numbers, the
  debugger's breakpoint column, ...) gives one menu for that line, add-ons' items
  first (breakpoint, bookmark, git), then Copy Reference.
* **Popups** (context menus, tooltips, autocomplete, ...) share theme colors
  (`style.popup_background`, `style.popup_border`) and can cast a soft shadow
  (`style.popup_shadow`).
* **Status bar:** items that don't fit are dropped by priority, and items can open
  menus (e.g. indentation and line endings).
* **Idle means idle:** background work (language servers, terminals, file watching)
  wakes the editor only when there's data, so an idle editor uses no CPU.
* **Key bindings:** those made in the user module come before plugins'
  (no matter that plugins load later), and `config.plugin_keys` chooses which
  of a plugin's bindings to keep (`{ build = { "f6" }, debug = false }`);
  `keymap.origin` records which plugin added each.
* **Plugins on and off** apart from the config: `core.set_plugin_enabled(name,
  true|false|nil)` (for a plugin manager) is kept in the user dir's storage, a
  machine's state like the plugins lpm installs there. A plugin loads only if
  neither that nor the config (`config.plugins.<name> = false`) turns it off;
  `core.plugin_enabled(name)` says which did.
* **Opt-in add-on directories:** `core.add_addon_dir(dir, { opt_in = true })`
  adds a directory whose plugins load only when turned on: listed in
  `config.addons` (the add-ons a config uses, by id) or on in the plugin manager.
  lite-xl adds its own `data/addons` (the add-ons a package ships; in a build's
  run tree, links to `addons/`) that way, before the user module (which can then
  require them), as a fallback: directories the user module adds come first. The
  plugin manager lists their plugins and color themes as "included" (turned on
  and off, never installed; descriptions from the directory's `manifest.json`),
  and at the start installs `config.addons` ids found nowhere (upstream's) after
  asking once (`plugin-manager:install-config-addons` asks again).
* **Lua from the command line:** `--eval CODE` and `--run FILE` (also
  `--eval=CODE`, `--run=FILE`) run Lua once lite-xl has started (plugins loaded,
  project open), in the order given, in a thread (so the code can wait), with
  `core`, `command`, `common`, `config`, `keymap` and `style` at hand, e.g.
  `lite-xl --eval "core.status_view:hide()" --run terminal.lua PROJECT`: one
  shortcut's instance set up for one role, with the same user dir. A relative
  `--run` path is from the working directory at startup. An error is logged and
  opens the log; the rest still run. They run again on `core:restart`, not in
  windows opened from this one (`core.open_new_window`).
* **A setup for C/C++ and Python development** (`data/configs/dev/init.lua`):
  code intelligence (clangd, ty, ruff), build and debug (make/CMake, gdb),
  terminal tabs, git, Python cells and spell check, with VS Code-style tab keys
  and a Qt Creator-like look: the add-ons it uses (`data/configs/dev/addons.lua`,
  its `config.addons`) and their settings. A user module loads it with
  `core.reload_module("configs.dev")`, then changes or adds to it.
* **First start:** when lite-xl creates its user dir, it asks whether to set up
  for C/C++ and Python development (that line in the new user module, and the
  upstream add-on it needs, nerdicons' font, installed with lpm) or keep it
  minimal, and, when lite-xl's folder is writable and no user dir was given
  (`--userdir`, `LITE_USERDIR`), whether to keep the settings there (`user/`,
  portable) or in `~/.config/lite-xl`; then offers a restart. A user dir it
  replaced with a portable one is removed at the next start if it holds only
  what lite-xl wrote.
* **Language servers on demand** (`data/configs/dev/tools.lua`): with the setup,
  clangd, ty and ruff are found as `LITE_CLANGD` (`LITE_TY`, `LITE_RUFF`), in the
  user dir's `tools/`, or on PATH; else, the first time a C/C++ or Python file
  opens, offered for download into `tools/` (fixed releases from their GitHub
  pages, x86_64 Windows and Linux) and started at once. The spellcheck plugin
  offers its en_US dictionary the same way.
* **Plugin manager** (`data/plugins/plugin_manager`): `plugin-manager:show` lists
  the add-ons lpm knows and the plugins and color themes found, with their status
  (and whether a plugin is on) and source (Enter or a right click on one: Install,
  Uninstall, Reinstall, Turn On/Off, and Show Only From its source / its type), and
  there are commands for each (`plugin-manager:install`, `:uninstall`, `:enable`,
  `:disable`, `:upgrade`, `:refresh`, `:add-repository`, `:remove-repository`). The
  header's buttons filter the list, each with a menu of its values: Type, Status,
  On (a plugin that loads, the color theme in use), Tested (one value, or all) and
  Source (any of them, ticked); typed words keep the add-ons whose names or
  descriptions have them. The sources are lpm's repositories, or exactly those in
  `config.plugins.plugin_manager.repositories` (first first, with the repositories
  their manifests pull in) when it's set. Add-ons from other sources are marked
  untested unless our `manifest.json`'s `compatibility` lists them as tested;
  installing the first one asks first, one listed as broken always does, and one
  it says core replaces (as ephemeral_tabs) isn't installed. Color themes and fonts
  aren't marked. It runs
  `lite-xl lpm` (or the lpm executable in `config.plugins.plugin_manager.lpm`) in
  the background, and offers a restart when a change needs one.
* **Ctrl+P modes**, as in VS Code: `>` runs a command, `:` goes to a line, and
  with lsp `@` finds a symbol in the file (listed in document order, nested,
  with signatures, from the one at the cursor; `@@` A–Z) and `#` one in the
  workspace (`command.find_file_modes`). The empty box lists them.
* **Touch:** tap to click, drag to scroll.
* **A macOS app:** `cmake --build build --target mac_app` makes a development
  `Lite XL.app` (in `~/Applications`, so Spotlight and the Dock find it;
  `LITE_MACOS_APP_DIR`) whose `Contents/Resources` follow the build's `data/`, so
  Lua edits need only a restart (run it again after a C change). Its settings are in
  the user dir next to the repository (`LITE_MACOS_APP_USERDIR`), and its PATH has
  Homebrew's, as an app started from Finder gets none from a shell. Not a release
  bundle (`scripts/release-macos.sh` makes that).
* **Borderless window** (`config.borderless`): the title strip moves the window
  (but not the buttons on it, `system.set_window_hit_test`'s rects), a double-click
  on it maximizes or restores, and every edge resizes.
* **File browser:** keeps its width and visibility between sessions, and
  dragging its divider narrower than `config.plugins.treeview.collapse_size`
  collapses it (toggling reopens it at the width it had before the drag).
  Hovering an entry shows its path, size and age (a folder's entry count); while
  it's focused, the status bar shows the selected entry and the project's file
  count, warning when it's over `config.max_project_files`. Delete moves the
  entry to the trash (after asking; the context menu's Move to Trash doesn't
  ask), and Shift+Delete, or the menu item with Shift held, deletes it for good.
* **Project indexing in the background:** opening a project lists its top level
  and indexes the rest in a thread, so a large or slow tree no longer stops at a
  time limit ("Filesystem is too slow"); Find File searches what's found so far.
  A project over `config.max_project_files` is indexed anyway after
  `core:index-project` (or a click on the file count), remembered per folder.
* **Command view:** clicking a suggestion (ctrl+p, Do Command, ...) submits it.
* **System file dialogs:** `core:open-file-picker`, `doc:save-as-picker` and the
  folder commands' `-picker` versions (from upstream master's SDL3 dialogs); the
  menubar's File menu uses them, while key bindings keep the command view.
* **Block select:** `doc:select-block`, bound to a click (e.g.
  `keymap.add { ["alt+1lclick"] = "doc:select-block" }`), selects a rectangle
  while dragging.
* **Final newline:** as in VS Code, a file's final newline is followed by an
  empty last line, where the cursor can go, and files are saved byte for byte.
  Saving adds a missing final newline unless `config.insert_final_newline` is
  false (or the doc's own `insert_final_newline`). Line endings are CRLF only if
  all are; a file with mixed endings keeps them as they were.
* **Text that isn't UTF-8** (Latin-1, binary): each invalid byte is one
  character, drawn as U+FFFD, and the caret, selections and clicks line up with
  what's drawn; highlighting and regex search work on such lines.
* **Errors don't end the editor:** an error while updating or drawing (an
  add-on's hook, typically) is logged once, naming the add-on, rather than
  exiting; unsaved files are backed up as `<file>~` (`<file>.~N~` if that
  exists) and can still be saved.
* **For plugins:** antialiased vector drawing (`renderer.draw_path`,
  `renderer.draw_glyph`), per-font letter spacing (`font:set_letter_spacing`),
  background marks on lines
  (`DocView:get_line_marks`), `command.hidden` for commands that exist only
  for key bindings (not listed by Do Command or menus),
  `View:get_name_style` (the font of a view's name in tabs and tab lists),
  a tab's status (`View:get_progress`, `View:get_name_color`,
  `View:get_tab_tooltip_info`),
  `View:get_icon` (the icon shown with it; the treeview gives docs their file's),
  `View:is_transient` (views the workspace doesn't restore),
  facts in tooltips (`TreeView:get_item_info`, `RootView:get_tab_tooltip_info`),
  multi-line status bar tooltips,
  `core.get_doc_view_class` (the view a doc opens in) and `Doc:read_file`
  (how a doc reads its file),
  `system.open_url` (opens a URL with the system's default handler), context
  menu items built when the menu opens (`ContextMenu:register` with a function), and
  results lists' keyboard stepping and peeking for any view (`core.resultslist`,
  used by project search, lsp's Symbols Search and References, and build's
  Problems), a view of places in files (`core.resultsview`: project search's
  results and lsp's references, grouped by file, the code syntax highlighted
  and the match marked), threads that wait for events rather than time (`core.wait_for`, `core.wake`,
  `core.watch_readable` with `process:watch_source`).

### Add-ons

`addons/` holds the add-ons we changed or wrote, as an [lpm] repository (listed in
`manifest.json`, each entry saying what we changed). `scripts/lpm` runs our fork of
lpm (`lpm/`, built with the editor), which fixes installs replacing an add-on with
another repository's version, uninstalls removing dependents under `--assume-yes`,
2.1's mod-version, symlinked installs across filesystems, and Windows paths as
repositories. lpm is also built into the editor: `lite-xl lpm <command>` runs it for that
lite-xl (its data directory and executable; `EXEDIR/user` as the user dir when there's one),
with the system's curl, tar and git instead of lpm's libraries (`lpm/src/tools.lua`), on every
platform. Without git, GitHub repositories are downloaded as archives of the branch, tag or
commit wanted. Ours:

* **menubar:** a menu bar of commands, toggled by tapping Alt (on macOS the menus
  are in the system menu bar instead, with their shortcuts as key equivalents, and
  Alt does nothing; the header bar's menu button still drops them down). Menus are
  `config.plugins.menubar.menus`; commands from plugins not placed in a menu are
  listed per plugin under Tools. File > Open Recent lists recent files that aren't
  open, the one closed last first, and projects.
* **headerbar:** one strip at the top in place of the title bar and toolbars: a
  menu button (menubar's menus as one dropdown), a file browser toggle,
  back/forward (navigate, dimmed when there's nowhere to go) and, with
  `config.borderless`, the title and the window controls. Its colors
  (`style.headerbar`, `_text`, `_dim`, `_inactive`, `_inactive_text`) can match
  the OS's title bars, focused and not.
* **breadcrumbs:** a bar at the top of each editor with the file's path and, from
  lsp, the symbols around the cursor (`proj > src > widget.cpp > Widget > draw`);
  in Markdown, the sections around it, from the headings.
  Each part drops down its siblings, filtered by typing: files to open (directories
  as submenus), symbols to jump to (members as submenus). ctrl+shift+. opens the
  last part's from the keyboard.
* **hexview:** binary files (a NUL in their first 8000 bytes) open in a
  read-only hex view: offsets, hex and ASCII columns, a byte caret and selection
  (keys and mouse), ctrl+c copying the selection as hex, ctrl+g going to an
  offset, and the value at the caret in the status bar's tooltip. Rows are as
  many bytes as fit (8, 16 or 32). search_ui searches it as text or, with its
  Hex option, as bytes (`89 50 ?? 47`). Such files can't be saved, and project
  search skips them. "Open as Hex" (File menu, `hexview:open-as-hex`) shows any
  file's bytes. "Open as Text" (tab and file browser menus,
  `hexview:open-as-text`) edits a binary file as text, saved byte for byte (asking first above
  `config.plugins.hexview.text_max_size`, 5 MB); files matching
  `config.plugins.hexview.text_files` always open as text.
* **highlight_selection:** marks the other occurrences of the selected text (whole
  words only when a whole word is selected), in `style.selection_match`.
* **paste_indent:** pasting several lines re-indents them as a block to where they
  go (one level deeper after an opening bracket or colon), converting their
  indentation levels to the file's tabs or spaces; ctrl+shift+v pastes them as
  they are.
* **unsaved_lines:** a red bar in the gutter beside lines changed since the file
  was saved (`style.unsaved_line`); lines edited or undone back to how they were
  aren't marked.
* **bookmarks:** lines to come back to, kept per project: ctrl+f2, a ctrl+click in
  the gutter or its context menu sets or removes one (a tag behind the line
  number); f2 / shift+f2 go to the next / previous in the file, alt+f2 /
  alt+shift+f2 across the project's files. They follow edits, and a file changed
  outside the editor (a git checkout) has each go to the nearest line with its
  text. `bookmarks:list` shows them all in a bottom panel tab.
* **lsp** (imported from lite-xl-lsp, with our changes): code actions on ctrl+.
  (quick fixes for the diagnostics at the cursor or on its line, such as clangd's
  "Include <vector>", and refactorings of the selection); rename (alt+r) across
  files; signature help that follows the caret through a call, above the line so
  completions show below; diagnostics in the hover popup, with the server's notes
  (why each overload candidate doesn't fit, with the types).
* **search_ui** (imported, with our changes): a "Highlight All" option marking every
  match in `style.search_match`; the replace row shows only when wanted (ctrl+r,
  or the chevron left of the search box).
* **terminal** (imported from lite-xl-terminal, with our changes): an integrated
  terminal: alt+t opens one as a tab in the split with the focus (the bottom panel
  too: ctrl+j, then alt+t), with the default profile; shift+alt+t picks the
  profile; File > New Terminal lists them. Profiles (`profiles`) are cmd,
  PowerShell and WSL on Windows, the user's shell (`$SHELL`) elsewhere. ctrl+f
  searches it in search_ui's pane, newest output first (`search_backward`). At the
  shell prompt ctrl+b, ctrl+p and ctrl+n are the editor's (tree view, find file,
  new document); full-screen programs (vim, less, tmux) get them. alt+letter sends
  Meta unless the editor uses it in a terminal (alt+t, alt+i/j/k/l). Keys no
  command takes there go to the program as xterm sends them (shift/alt/ctrl with the
  cursor, editing and function keys, ctrl+space...); shift+enter and alt+enter send
  Esc Enter (a new line in Claude Code's prompt). `all_keys` sends the program the
  editor's shortcuts too, but ctrl+shift+<key>, alt+t and shift+alt+t (`editor_keys`). ctrl+click
  opens links: hyperlinks programs mark (OSC 8), and with openurl the URLs,
  files' paths (`path:line:col`) and directories' in the output. Right click for Copy, Paste, Find
  and Clear; the tab's menu has Rename and Duplicate. Its C
  module is built by our CMake build, into the build's `addons/`. On Windows
  the build puts Windows Terminal's ConPTY (`conpty.dll`, `OpenConsole.exe`)
  beside it, which it uses instead of Windows' own (`-DLITE_CONPTY=OFF`: not):
  Windows 10's drops the mouse, so programs such as vim never see the wheel or clicks.
* **spellcheck:** spell checking with hunspell (en_US by default: the user dir's
  `dictionaries/`, offered for download when it's missing, else the system's
  `/usr/share/hunspell`), off until `spell-check:toggle` turns it on for a document. Identifiers
  are checked by their camelCase / snake_case parts; the syntax's keywords, ALL
  CAPS words and URLs or paths are skipped. Right click a marked word for
  suggestions or "Add to Dictionary" (`spellcheck_words.txt` in the user dir).
  "Spell" on the status bar shows whether it's on and toggles it. Its
  C module is built by our CMake build, with hunspell compiled in.
* **openurl:** ctrl+click opens the URL or DOI under the mouse in the browser
  (DOIs via `config.plugins.openurl.doi_url`), or a `[[wiki link]]` to a local file
  (`name`, `name.md`, ... in the file's directory or a parent; `[[name#Heading]]`
  jumps to the heading), or the path of an existing file, with an optional
  `:line:col` (relative to the file's directory or a project directory); a binary
  file opens in the system's program for it, unless it's a program (an
  executable, or on Windows a script or shortcut), which opens in the editor; a
  directory's path (with a `/` in it) opens in the file manager. Right click on
  a link for Open in Editor (or in Default App, except for programs) and Copy.
  Links are
  underlined unless `underline = false`. With ctrl held, what ctrl+click would open
  is underlined, including lsp's go-to-definition targets. "Search Web" in the
  context menu searches for the selection (`search_url`).
* **gitfiles:** in a git repository, the project's files (tree view, ctrl+p,
  project search) are those git doesn't ignore, hidden ones included, rather than
  what `config.ignore_files` lets through; untracked files are green in the tree
  view. "Show All Files" in the tree view's context menu shows everything but
  `.git` (ignored files dimmed), per project. Tooltips show a file's git
  state. Submodules and a project folder at the
  top of a repository have a git badge on their folder icon; a submodule's
  tooltip shows its branch (or commit) and origin URL.
* **gitkit:** git history. "Git: Log" and "Git: File History" (also in the tree
  view's context menu) list commits in a bottom panel tab, uncommitted changes
  first; stepping through them shows each as `git show` would, with colored
  patch lines, old and new line numbers and the code syntax highlighted. Enter or
  ctrl+click on a patch line opens the file at that line as it was at that
  commit, read-only, or the working copy if it's the same now. Right-clicking a
  commit compares it with the working tree (or just the file) or with the
  selected commit; the commit view's menu does the same for its commit. The
  commit view is reused like a preview tab; double-click its tab to keep it.
  "Git: Toggle Blame" shows, as GitHub's blame page does, the commit that last
  changed each line in a column left of the line numbers, following unsaved
  edits; a click shows the commit, and its context menu blames the file as it
  was before that commit. The status bar shows the current file's branch: its
  tooltip has the upstream, ahead/behind, counts of changes, the file's state
  and last commit; its menu, blame, the file's and repository's history and
  uncommitted changes (`status_colors` colors its icon by the repository's
  state).
* **navigate** (imported, rewritten): alt+left / alt+right go back and forward
  through the places the cursor jumped from (another file, or a move that took
  the view away from where it was, other than with the cursor keys),
  alt+shift+left / alt+shift+right within the current file only.
* **build** (imported from lite-xl-ide, with our changes): builds and runs in a
  terminal in the bottom panel (f6), so output has its colors and progress lines,
  ctrl+c works, and a program run reads the keyboard; each build stays in the
  scrollback above the next, ending with a line saying how it went. Compilers'
  `file:line:col` messages are found in it: click one to open the file there,
  f4 / shift+f4 go to the next / previous error or warning, and the status bar
  counts them; clicking the count opens Problems, a panel listing them, to step
  through as project search's results. The internal backend writes a makefile for make. In a
  project with VS Code's `.vscode/tasks.json` and `launch.json`, a target per launch
  configuration (building with its preLaunchTask, running or debugging its
  program in its `cwd` with its `args` and environment) and per task; re-read
  when saved, and the targets are found again on changing project.
  In a Python project, targets running the current file (saved first, in the
  project's directory, with the arguments last used with that file), each
  package with a `__main__.py` (`python -m`), and `ruff check` / `ty check`;
  the interpreter is found as ty finds it (`VIRTUAL_ENV`, the project's `.venv`,
  `python3`). A traceback's innermost frame in the project is an error, with
  the exception as its message, the other frames notes; f4 goes there, as for
  ruff's and ty's messages. VS Code's `debugpy` launch configurations run the
  same way.
* **debug:** a debugger (gdb; on Windows, Windows' debugger engine, dbgeng, as
  in cdb and WinDbg, for programs built with MSVC or clang-cl), written for
  following what code does as much as for finding bugs. The program runs in a
  terminal tab of its own (a pty from the terminal plugin; on Windows its
  output and a line at a time of input go through pipes), so it reads the
  keyboard; f5 builds the target and starts it,
  f10 / f11 / f12 step over / into / out, ctrl+f8 runs to the cursor, f9 or a
  click in the gutter sets a breakpoint (kept per project, following edits;
  a right-click there or in Breakpoints gives one a condition or hit count).
  Call Stack lists the frames with their arguments, those outside the project
  folded; Variables is a tree of the frame's arguments and locals, values
  changed since last shown highlighted, and what a function returned first,
  after stepping out of it or over its end. Watches evaluates expressions (kept
  per project; "Add Watch" in the editor's context menu) the same way; Threads
  lists the threads, each where it is in the project, to switch to; Breakpoints
  lists them with their code, to disable or remove, and says which the
  debugger couldn't place. While stopped, hovering a variable in the editor
  shows its value (members and subscripts leading to it included,
  `head->next->value`; a selection as is), in place of the language server's
  hover popups. The views are ordinary tabs: in the bottom panel at first, kept
  where they're dragged. Scriptable from
  Lua (`require("plugins.debug").session`). Python programs are debugged by
  debugpy (installed in the project's interpreter), through the Debug Adapter
  Protocol, which takes other adapters too (`config.plugins.debug.backend =
  "dap"`: gdb's own, `gdb -i=dap`, or lldb-dap); the build add-on's Python
  targets (the current file, `-m` packages, VS Code `debugpy` configurations)
  are debugged as they run. With dbgeng, values come from the
  debugger data model (dx's), so natvis views show (the STL's containers), and
  symbols for Windows' DLLs from Microsoft's symbol server (cached in
  `%LOCALAPPDATA%\dbg\sym`; `config.plugins.debug.symbol_path` sets another).
* **cells:** Python `# %%` cells run in a REPL in a bottom panel tab, one per
  project, keeping its state: IPython if the interpreter has it, else python
  (as build finds it). ctrl+enter runs
  the cell at the caret (or the selected lines), shift+enter runs it and moves to
  the next, ctrl+alt+enter runs the whole file; also run cells above, interrupt
  and restart. Code runs under the file's name and line numbers, so tracebacks
  point into it, and a cell's last expression is shown as at the prompt. Cells
  sent while one runs wait their turn. A rule marks each cell's start, in the
  accent color for the caret's cell.
* **shapes:** antialiased shape helpers (squiggly underlines, circles, arrows) for plugins.
* **qtcreator:** a light color theme matching Qt Creator's.

Also imported with changes: lsp and lintplus (squiggly diagnostics, diagnostics in
hover popups; kind icons in completions, Find Symbol and Symbols Search, as VS
Code's, from nerdicons), tab_switcher, tab_overflow, minimap, nerdicons, language_yaml, the
widget library, and repl (evaluates Lua in a running editor).

## Overview

Lite XL is derived from [lite].
It is a lightweight text editor written mostly in Lua — it aims to provide
something practical, pretty, *small* and fast easy to modify and extend,
or to use without doing either.

The aim of Lite XL compared to lite is to be more user friendly,
improve the quality of font rendering, and reduce CPU usage.

## Customization

Additional functionality can be added through plugins which are available in
the [plugins repository] or in the [Lite XL plugins repository].

Additional color themes can be found in the [colors repository].
These color themes are bundled with all releases of Lite XL by default.

## Quick Build Guide

Lite XL builds with CMake (3.20+) and a C and C++ compiler. The dependencies are
downloaded and built by the build itself; on Linux the system's SDL3, FreeType and
PCRE2 are used instead (e.g. Debian's `libsdl3-dev libfreetype-dev libpcre2-dev`).
The options are described at the top of `CMakeLists.txt`.

```sh
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build
cmake --install build --prefix <prefix>
```

where `<prefix>` might be `/usr/local`, `/usr` or `/opt/lite-xl`. Add
`-DLITE_PORTABLE=ON` for a portable layout (the executable with `data/` beside it,
as on Windows), or on macOS `-DLITE_MACOS_BUNDLE=ON` with `--prefix "<dir>/Lite XL.app"`
for an app bundle. The install is relocatable: it finds its data relative to the
executable.

To work on Lite XL, `scripts/run.sh` (Windows: `scripts\run.bat`) builds it and runs it
from the source tree. The release packages are made by:

* `scripts/release-linux.sh`: the portable `.tar.gz` and the AppImage;
* `scripts/release-macos.sh`: `Lite XL.app`, zipped (`--arch arm64|x86_64|universal`);
* on Windows, the steps of `.github/workflows/release.yml`'s `build_windows_msvc` job
  (a portable `.zip` and an Inno Setup installer).

## Installing Prebuilt

Head over to [releases](https://github.com/lite-xl/lite-xl/releases) and download the version for your operating system.

### Windows

Lite XL comes with installers on Windows for typical installations.
Alternatively, we provide ZIP archives that you can download and extract anywhere and run directly.

To make Lite XL portable (e.g. running Lite XL from a thumb drive),
simply create a `user` folder where `lite-xl.exe` is located.
Lite XL will load and store all your configurations and plugins in the folder.

### macOS

We provide ZIP files for macOS (Apple Silicon, Intel and Universal). Unzip and drag
`Lite XL.app` into your Applications folder.

> **Important**
> Lite XL is not signed with an Apple Developer ID,
> so you'll have to follow these steps when running Lite XL for the first time.
>
> 1. Find Lite XL in Finder (do not open it in Launchpad).
> 2. Control-click Lite XL, then choose `Open` from the shortcut menu.
> 3. Click `Open` in the popup menu.
>
> The correct steps may vary between macOS versions, so you should refer to
> the [macOS User Guide](https://support.apple.com/en-my/guide/mac-help/mh40616/mac).
>
> If that doesn't work (e.g. on an older version of Lite XL), run this command instead:
> 
> ```sh
> # clears attributes from the directory
> xattr -cr /Applications/Lite\ XL.app
> ```
>
> Otherwise, macOS will display a **very misleading error** saying that the application is damaged.

### Linux

Unzip the file and `cd` into the `lite-xl` directory:

```sh
tar -xzf <file>
cd lite-xl
```

To run lite-xl without installing:
```sh
./lite-xl
```

To install lite-xl copy files over into appropriate directories:

```sh
rm -rf  $HOME/.local/share/lite-xl $HOME/.local/bin/lite-xl
mkdir -p $HOME/.local/bin && cp lite-xl $HOME/.local/bin/
mkdir -p $HOME/.local/share/lite-xl && cp -r data/* $HOME/.local/share/lite-xl/
```

If `$HOME/.local/bin` is not in PATH:

```sh
echo -e 'export PATH=$PATH:$HOME/.local/bin' >> $HOME/.bashrc
```

To get the icon to show up in app launcher:

```sh
xdg-desktop-menu forceupdate
```

You may need to logout and login again to see icon in app launcher.

To make Lite XL the default program for text files (its desktop file lists the
types it can open; this makes it the default for them):

```sh
xdg-mime default org.lite_xl.lite_xl.desktop text/plain text/markdown \
  text/x-csrc text/x-chdr text/x-c++src text/x-c++hdr text/x-python text/x-lua \
  text/css text/javascript application/json application/x-shellscript
```

To uninstall just run:

```sh
rm -f $HOME/.local/bin/lite-xl
rm -rf $HOME/.local/share/icons/hicolor/scalable/apps/lite-xl.svg \
          $HOME/.local/share/applications/org.lite_xl.lite_xl.desktop \
          $HOME/.local/share/metainfo/org.lite_xl.lite_xl.appdata.xml \
          $HOME/.local/share/lite-xl
```


## Contributing

Any additional functionality that can be added through a plugin should be done
as a plugin, after which a pull request to the [Lite XL plugins repository] can be made.

Pull requests to improve or modify the editor itself are welcome.

## Licenses

This project is free software; you can redistribute it and/or modify it under
the terms of the MIT license. See [LICENSE] for details.

See the [licenses] file for details on licenses used by the required dependencies.


[CI]:                         https://github.com/lite-xl/lite-xl/actions/workflows/build.yml/badge.svg
[Discord Badge Image]:        https://img.shields.io/discord/847122429742809208?label=discord&logo=discord
[screenshot-dark]:            https://user-images.githubusercontent.com/433545/111063905-66943980-84b1-11eb-9040-3876f1133b20.png
[lite]:                       https://github.com/rxi/lite
[lpm]:                        https://github.com/lite-xl/lite-xl-plugin-manager
[website]:                    https://lite-xl.com
[build]:                      https://lite-xl.com/en/documentation/build
[Get Lite XL]:                https://github.com/lite-xl/lite-xl/releases/latest
[Get plugins]:                https://github.com/lite-xl/lite-xl-plugins
[Get color themes]:           https://github.com/lite-xl/lite-xl-colors
[changelog]:                  https://github.com/lite-xl/lite-xl/blob/master/changelog.md
[Lite XL plugins repository]: https://github.com/lite-xl/lite-xl-plugins
[plugins repository]:         https://github.com/rxi/lite-plugins
[colors repository]:          https://github.com/lite-xl/lite-xl-colors
[LICENSE]:                    LICENSE
[licenses]:                   licenses/licenses.md
