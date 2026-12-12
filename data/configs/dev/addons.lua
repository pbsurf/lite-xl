-- The add-ons configs.dev uses (its config.addons), by id: ours, shipped with lite-xl in
-- data/addons; and upstream's (language_diff, nerdicons' font), which the plugin manager
-- installs.
return {
  "lsp", "lintplus", "widget", "shapes", "json", "build", "debug", "cells", "repl",
  "language_yaml", "language_make", "language_diff", "hexview", "tab_switcher", "tab_overflow",
  "menubar", "headerbar", "breadcrumbs", "highlight_selection", "search_ui", "navigate", "bookmarks",
  "nerdicons", "terminal", "spellcheck", "openurl", "gitfiles", "gitkit", "qtcreator", "autoinsert",
  "lfautoinsert", "unsaved_lines", "paste_indent", "bracketmatch",
}
