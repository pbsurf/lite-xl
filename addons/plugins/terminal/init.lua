-- mod-version:3
local core = require "core"
local config = require "core.config"
local command = require "core.command"
local style = require "core.style"
local common = require "core.common"
local View = require "core.view"
local keymap = require "core.keymap"
local StatusView = require "core.statusview"
local RootView = require "core.rootview"
local ContextMenu = require "core.contextmenu"
local panel = require "core.panel"

local terminal_native = require "plugins.terminal.libterminal"
local search = require "plugins.terminal.search"


local default_shell =  os.getenv("SHELL") or (PLATFORM == "Windows" and os.getenv("COMSPEC")) or (PLATFORM == "Windows" and "c:\\windows\\system32\\cmd.exe" or "sh")
local default_config = {
  -- outputs a terminal.log file of all the output of your shell
  debug = false,
  -- the TERM to present as.
  term = "xterm-256color",
  -- pressing this key and ctrl will allow normal commands to be run that start with ctrl (ctrl+n, ctrl+w, etc..) while using the terminal
  -- set to nil to disable entirely
  inversion_key = "shift",
  -- lua pattern for escape sequences to ignore. nil to target all escapes to terminal. example value would be "ctrl%+[nwpf]"
  omit_escapes = nil,
  -- true: every key a terminal can be sent goes to the program, the editor's shortcuts
  -- too, but the terminal's own (copy, paste, scrolling...), ctrl+shift+<letter> and
  -- tab with ctrl (no terminal has them) and those in editor_keys
  all_keys = false,
  -- with all_keys, the editor's still: to open another terminal
  editor_keys = { "alt+t", "shift+alt+t" },
  -- the default shell to boot up in
  shell = default_shell,
  -- the arguments to pass to your shell
  arguments = { },
  -- named shells to open terminals with ({ name = "WSL", shell = ..., arguments = ... }):
  -- each overrides any of the options here for its terminals (environment is merged
  -- into the one here); nil: the shells found installed (cmd, PowerShell, WSL on
  -- Windows; the user's shell, $SHELL, elsewhere)
  profiles = nil,
  -- the name of the profile terminals open with (alt+t); nil: the one running the
  -- shell above, if any, else that shell and the arguments above
  profile = nil,
  -- the environmental variable to set on shell instantiation; false unsets one
  environment = {
    PWD = function() return core.root_project and core.root_project().path or core.project_dir end,
    -- what the editor was started from isn't what its shells run in (e.g. a
    -- shell in tmux would talk to the editor's tmux session)
    TMUX = false,
    TMUX_PANE = false,
    TERM_PROGRAM = "lite-xl",
    TERM_PROGRAM_VERSION = VERSION,
    COLORTERM = "truecolor",
  },
  -- the amount of time between line scrolling when we're dragging offscreen
  scrolling_speed = 0.01,
  -- what Enter sends: `\r`, as the Return key on a real terminal. We set ICRNL, so that this is
  -- translated to `\n` at input time... but this seems to be necessary. `micro` doesn't allow
  -- you to newline if you don't set it to `\r`. On Windows too: ConPTY makes `\r` an Enter key
  -- press for cmd, and `\r\n` was two in a shell started from it (`wsl` from cmd).
  newline = "\r",
  -- the backspace character to use
  backspace = "\x7F",
  -- the delete character to use
  delete = "\x1B[3~",
  -- the amount of lines you can emit before we start cutting them off
  scrollback_limit = 10000,
  -- searching (the search_ui plugin) goes up from the bottom of what's shown:
  -- newest output first; shift+enter/shift+f3 then go down
  search_backward = true,
  -- the default console font. non-monsospace is unsupported
  font = style.code_font,
  -- extra space after each character, as a fraction of the font size; negative is
  -- more compact (e.g. -0.125: 3 px less per character at 24 px). Applied to a copy
  -- of the font, so editors sharing it are unaffected. Cells are then rounded to
  -- whole pixels (up, unless within 1/4 px of the pixel below), so all draw alike.
  letter_spacing = 0,
  -- extra height of each row, as a fraction of the font size (text is centered in it)
  line_spacing = 0,
  -- space between the edges of the view and the text, in pixels at scale 1 (multiplied
  -- by SCALE when used, so it follows the scale plugin); x is left and right
  padding = { x = 7, y = 0 },
  -- default background color if not explicitly set by the shell
  background = style.background or { common.color "#000000" },
  -- default text color if not explicitly by the shell
  text = style.syntax and style.syntax.normal or { common.color "#FFFFFF" },
  -- show bold text in bright colors
  bold_text_in_bright_colors = true,
  -- set to 0 to disable color adjustments based on background
  minimum_contrast_ratio = 3,
  colors = {
    -- You can customize these without many repercussions.
    [  0] = { common.color "#000000" }, [  1] = { common.color "#aa0000" }, [  2] = { common.color "#44aa44" }, [  3] = { common.color "#aa5500" }, [  4] = { common.color "#0039aa" },
    [  5] = { common.color "#aa22aa" }, [  6] = { common.color "#1a92aa" }, [  7] = { common.color "#aaaaaa" }, [  8] = { common.color "#777777" }, [  9] = { common.color "#ff8787" },
    [ 10] = { common.color "#4ce64c" }, [ 11] = { common.color "#ded82c" }, [ 12] = { common.color "#295fcc" }, [ 13] = { common.color "#cc58cc" }, [ 14] = { common.color "#4ccce6" },
    [ 15] = { common.color "#ffffff" },
    -- You can't customize these without repercussions.
    [ 16] = { common.color "#000000" }, [ 17] = { common.color "#00005f" }, [ 18] = { common.color "#000087" }, [ 19] = { common.color "#0000af" },
    [ 20] = { common.color "#0000d7" }, [ 21] = { common.color "#0000ff" }, [ 22] = { common.color "#005f00" }, [ 23] = { common.color "#005f5f" }, [ 24] = { common.color "#005f87" },
    [ 25] = { common.color "#005faf" }, [ 26] = { common.color "#005fd7" }, [ 27] = { common.color "#005fff" }, [ 28] = { common.color "#008700" }, [ 29] = { common.color "#00875f" },
    [ 30] = { common.color "#008787" }, [ 31] = { common.color "#0087af" }, [ 32] = { common.color "#0087d7" }, [ 33] = { common.color "#0087ff" }, [ 34] = { common.color "#00af00" },
    [ 35] = { common.color "#00af5f" }, [ 36] = { common.color "#00af87" }, [ 37] = { common.color "#00afaf" }, [ 38] = { common.color "#00afd7" }, [ 39] = { common.color "#00afff" },
    [ 40] = { common.color "#00d700" }, [ 41] = { common.color "#00d75f" }, [ 42] = { common.color "#00d787" }, [ 43] = { common.color "#00d7af" }, [ 44] = { common.color "#00d7d7" },
    [ 45] = { common.color "#00d7ff" }, [ 46] = { common.color "#00ff00" }, [ 47] = { common.color "#00ff5f" }, [ 48] = { common.color "#00ff87" }, [ 49] = { common.color "#00ffaf" },
    [ 50] = { common.color "#00ffd7" }, [ 51] = { common.color "#00ffff" }, [ 52] = { common.color "#5f0000" }, [ 53] = { common.color "#5f005f" }, [ 54] = { common.color "#5f0087" },
    [ 55] = { common.color "#5f00af" }, [ 56] = { common.color "#5f00d7" }, [ 57] = { common.color "#5f00ff" }, [ 58] = { common.color "#5f5f00" }, [ 59] = { common.color "#5f5f5f" },
    [ 60] = { common.color "#5f5f87" }, [ 61] = { common.color "#5f5faf" }, [ 62] = { common.color "#5f5fd7" }, [ 63] = { common.color "#5f5fff" }, [ 64] = { common.color "#5f8700" },
    [ 65] = { common.color "#5f875f" }, [ 66] = { common.color "#5f8787" }, [ 67] = { common.color "#5f87af" }, [ 68] = { common.color "#5f87d7" }, [ 69] = { common.color "#5f87ff" },
    [ 70] = { common.color "#5faf00" }, [ 71] = { common.color "#5faf5f" }, [ 72] = { common.color "#5faf87" }, [ 73] = { common.color "#5fafaf" }, [ 74] = { common.color "#5fafd7" },
    [ 75] = { common.color "#5fafff" }, [ 76] = { common.color "#5fd700" }, [ 77] = { common.color "#5fd75f" }, [ 78] = { common.color "#5fd787" }, [ 79] = { common.color "#5fd7af" },
    [ 80] = { common.color "#5fd7d7" }, [ 81] = { common.color "#5fd7ff" }, [ 82] = { common.color "#5fff00" }, [ 83] = { common.color "#5fff5f" }, [ 84] = { common.color "#5fff87" },
    [ 85] = { common.color "#5fffaf" }, [ 86] = { common.color "#5fffd7" }, [ 87] = { common.color "#5fffff" }, [ 88] = { common.color "#870000" }, [ 89] = { common.color "#87005f" },
    [ 90] = { common.color "#870087" }, [ 91] = { common.color "#8700af" }, [ 92] = { common.color "#8700d7" }, [ 93] = { common.color "#8700ff" }, [ 94] = { common.color "#875f00" },
    [ 95] = { common.color "#875f5f" }, [ 96] = { common.color "#875f87" }, [ 97] = { common.color "#875faf" }, [ 98] = { common.color "#875fd7" }, [ 99] = { common.color "#875fff" },
    [100] = { common.color "#878700" }, [101] = { common.color "#87875f" }, [102] = { common.color "#878787" }, [103] = { common.color "#8787af" }, [104] = { common.color "#8787d7" },
    [105] = { common.color "#8787ff" }, [106] = { common.color "#87af00" }, [107] = { common.color "#87af5f" }, [108] = { common.color "#87af87" }, [109] = { common.color "#87afaf" },
    [110] = { common.color "#87afd7" }, [111] = { common.color "#87afff" }, [112] = { common.color "#87d700" }, [113] = { common.color "#87d75f" }, [114] = { common.color "#87d787" },
    [115] = { common.color "#87d7af" }, [116] = { common.color "#87d7d7" }, [117] = { common.color "#87d7ff" }, [118] = { common.color "#87ff00" }, [119] = { common.color "#87ff5f" },
    [120] = { common.color "#87ff87" }, [121] = { common.color "#87ffaf" }, [122] = { common.color "#87ffd7" }, [123] = { common.color "#87ffff" }, [124] = { common.color "#af0000" },
    [125] = { common.color "#af005f" }, [126] = { common.color "#af0087" }, [127] = { common.color "#af00af" }, [128] = { common.color "#af00d7" }, [129] = { common.color "#af00ff" },
    [130] = { common.color "#af5f00" }, [131] = { common.color "#af5f5f" }, [132] = { common.color "#af5f87" }, [133] = { common.color "#af5faf" }, [134] = { common.color "#af5fd7" },
    [135] = { common.color "#af5fff" }, [136] = { common.color "#af8700" }, [137] = { common.color "#af875f" }, [138] = { common.color "#af8787" }, [139] = { common.color "#af87af" },
    [140] = { common.color "#af87d7" }, [141] = { common.color "#af87ff" }, [142] = { common.color "#afaf00" }, [143] = { common.color "#afaf5f" }, [144] = { common.color "#afaf87" },
    [145] = { common.color "#afafaf" }, [146] = { common.color "#afafd7" }, [147] = { common.color "#afafff" }, [148] = { common.color "#afd700" }, [149] = { common.color "#afd75f" },
    [150] = { common.color "#afd787" }, [151] = { common.color "#afd7af" }, [152] = { common.color "#afd7d7" }, [153] = { common.color "#afd7ff" }, [154] = { common.color "#afff00" },
    [155] = { common.color "#afff5f" }, [156] = { common.color "#afff87" }, [157] = { common.color "#afffaf" }, [158] = { common.color "#afffd7" }, [159] = { common.color "#afffff" },
    [160] = { common.color "#d70000" }, [161] = { common.color "#d7005f" }, [162] = { common.color "#d70087" }, [163] = { common.color "#d700af" }, [164] = { common.color "#d700d7" },
    [165] = { common.color "#d700ff" }, [166] = { common.color "#d75f00" }, [167] = { common.color "#d75f5f" }, [168] = { common.color "#d75f87" }, [169] = { common.color "#d75faf" },
    [170] = { common.color "#d75fd7" }, [171] = { common.color "#d75fff" }, [172] = { common.color "#d78700" }, [173] = { common.color "#d7875f" }, [174] = { common.color "#d78787" },
    [175] = { common.color "#d787af" }, [176] = { common.color "#d787d7" }, [177] = { common.color "#d787ff" }, [178] = { common.color "#d7af00" }, [179] = { common.color "#d7af5f" },
    [180] = { common.color "#d7af87" }, [181] = { common.color "#d7afaf" }, [182] = { common.color "#d7afd7" }, [183] = { common.color "#d7afff" }, [184] = { common.color "#d7d700" },
    [185] = { common.color "#d7d75f" }, [186] = { common.color "#d7d787" }, [187] = { common.color "#d7d7af" }, [188] = { common.color "#d7d7d7" }, [189] = { common.color "#d7d7ff" },
    [190] = { common.color "#d7ff00" }, [191] = { common.color "#d7ff5f" }, [192] = { common.color "#d7ff87" }, [193] = { common.color "#d7ffaf" }, [194] = { common.color "#d7ffd7" },
    [195] = { common.color "#d7ffff" }, [196] = { common.color "#ff0000" }, [197] = { common.color "#ff005f" }, [198] = { common.color "#ff0087" }, [199] = { common.color "#ff00af" },
    [200] = { common.color "#ff00d7" }, [201] = { common.color "#ff00ff" }, [202] = { common.color "#ff5f00" }, [203] = { common.color "#ff5f5f" }, [204] = { common.color "#ff5f87" },
    [205] = { common.color "#ff5faf" }, [206] = { common.color "#ff5fd7" }, [207] = { common.color "#ff5fff" }, [208] = { common.color "#ff8700" }, [209] = { common.color "#ff875f" },
    [210] = { common.color "#ff8787" }, [211] = { common.color "#ff87af" }, [212] = { common.color "#ff87d7" }, [213] = { common.color "#ff87ff" }, [214] = { common.color "#ffaf00" },
    [215] = { common.color "#ffaf5f" }, [216] = { common.color "#ffaf87" }, [217] = { common.color "#ffafaf" }, [218] = { common.color "#ffafd7" }, [219] = { common.color "#ffafff" },
    [220] = { common.color "#ffd700" }, [221] = { common.color "#ffd75f" }, [222] = { common.color "#ffd787" }, [223] = { common.color "#ffd7af" }, [224] = { common.color "#ffd7d7" },
    [225] = { common.color "#ffd7ff" }, [226] = { common.color "#ffff00" }, [227] = { common.color "#ffff5f" }, [228] = { common.color "#ffff87" }, [229] = { common.color "#ffffaf" },
    [230] = { common.color "#ffffd7" }, [231] = { common.color "#ffffff" }, [232] = { common.color "#080808" }, [233] = { common.color "#121212" }, [234] = { common.color "#1c1c1c" },
    [235] = { common.color "#262626" }, [236] = { common.color "#303030" }, [237] = { common.color "#3a3a3a" }, [238] = { common.color "#444444" }, [239] = { common.color "#4e4e4e" },
    [240] = { common.color "#585858" }, [241] = { common.color "#626262" }, [242] = { common.color "#6c6c6c" }, [243] = { common.color "#767676" }, [244] = { common.color "#808080" },
    [245] = { common.color "#8a8a8a" }, [246] = { common.color "#949494" }, [247] = { common.color "#9e9e9e" }, [248] = { common.color "#a8a8a8" }, [249] = { common.color "#b2b2b2" },
    [250] = { common.color "#bcbcbc" }, [251] = { common.color "#c6c6c6" }, [252] = { common.color "#d0d0d0" }, [253] = { common.color "#dadada" }, [254] = { common.color "#e4e4e4" },
    [255] = { common.color "#eeeeee" }
  },
}
local function set_config_default_values(c) for _, v in ipairs(c) do if v.path then v.default = default_config[v.path] end end return c end
-- configuration for the settings GUI (do not modify)
default_config.config_spec = set_config_default_values {
  name = "Terminal",
  {
    label = "Background Color",
    description = "The color of the terminal background (when not overridden by the shell).",
    path = "background", type = "COLOR"
  },
  {
    label = "Text Color",
    description = "The color of the text (when not overridden by the shell).",
    path = "text", type = "COLOR"
  },
  {
    label = "Show Bold Text In Bright Colors",
    description = "Display emboldened text with brighter colors.",
    path = "bold_text_in_bright_colors", type = "TOGGLE"
  },
  {
    label = "Minimum Contrast Ratio",
    description = "Minimum contrast between the text and background color (set to 0 to disable auto color adjustment).",
    path = "minimum_contrast_ratio", type = "NUMBER"
  },
  {
    label = "Inversion Key",
    description = "The key to press in combination with CTRL to send the shortcut to Lite XL instead of the terminal.",
    path = "inversion_key", type = "STRING",
  },
  {
    label = "All Keys to the Terminal",
    description = "Send the program every key a terminal can, the editor's shortcuts too (alt+t and shift+alt+t still open terminals; ctrl+tab and ctrl+shift+<key> are still the editor's).",
    path = "all_keys", type = "TOGGLE", default = false,
  },
  {
    label = "Omit Shortcuts",
    description = "A Lua pattern of shortcuts to pass to Lite XL instead of the terminal.",
    path = "omit_escapes", type = "STRING"
  },
  {
    label = "Scrolling speed",
    description = "The amount of time to scroll a line when selecting text offscreen.",
    path = "scrolling_speed", type = "NUMBER"
  },
  {
    label = "Shell",
    description = "Absolute path to the shell for the terminal.",
    path = "shell", type = "STRING"
  },
  {
    label = "Shell Arguments",
    description = "Extra arguments to pass to the shell.",
    path = "arguments", type = "LIST_STRINGS"
  },
  {
    label = "Profile",
    description = "The name of the profile (see `profiles`) new terminals use (alt+t); empty for the one running the shell above, else that shell.",
    path = "profile", type = "STRING"
  },
  {
    label = "Terminal Type",
    description = "The type to terminal to appear as (sets the $TERM environment variable).",
    path = "term", type = "STRING"
  },
  {
    label = "Scrollback Buffer Size",
    description = "Number of lines to store for scrolling in the terminal.",
    path = "scrollback_limit", type = "NUMBER"
  },
  {
    label = "Search Backward",
    description = "Search from the bottom of what's shown upward, newest output first (search_ui plugin).",
    path = "search_backward", type = "TOGGLE"
  },
  {
    label = "Change Other Options",
    description = "For other options such as the color palette, you can change them in the user module.",
    icon = "PLATFORM", type = "BUTTON", on_click = "core:open-user-module", path = "",
  }
}
config.plugins.terminal = common.merge(default_config, config.plugins.terminal)
if not config.plugins.terminal.bold_font then config.plugins.terminal.bold_font = config.plugins.terminal.font:copy(style.code_font:get_size(), { smoothing = true }) end

-- the path of a program: name itself if it has a directory, else found on PATH
local function find_program(name)
  if name:find("[/\\]") then return system.get_file_info(name) and name end
  for dir in (os.getenv("PATH") or ""):gmatch(PLATFORM == "Windows" and "[^;]+" or "[^:]+") do
    local path = dir:gsub("[/\\]+$", "") .. PATHSEP .. name
    if system.get_file_info(path) then return path end
  end
end

local function detect_profiles()
  local profiles = {}
  local function add(name, program, arguments)
    local path = find_program(program)
    if path then table.insert(profiles, { name = name, shell = path, arguments = arguments }) end
    return path
  end
  if PLATFORM == "Windows" then
    add("cmd", os.getenv("COMSPEC") or "C:\\Windows\\System32\\cmd.exe")
    -- PowerShell 7 if installed, else the one Windows comes with
    if not add("PowerShell", "pwsh.exe", { "-NoLogo" }) then
      add("PowerShell", "powershell.exe", { "-NoLogo" })
    end
    -- (wsl.exe exists even with no distribution installed: then it says so and exits);
    -- it starts in its working directory (PWD) under /mnt, as the others do in it.
    -- The Store's WSL first: System32's wsl.exe (on PATH) starts it through its
    -- package's stub, two processes more for each terminal.
    local program_files = os.getenv("ProgramW6432") or os.getenv("ProgramFiles")
    if not (program_files and add("WSL", program_files .. "\\WSL\\wsl.exe")) then
      add("WSL", "wsl.exe")
    end
  else
    -- just the user's shell ($SHELL, else sh): /etc/shells lists ones nobody picks
    -- (sh, dash, rbash, tmux), so other shells are profiles one adds
    add(default_shell:match("[^/]*$"), default_shell)
  end
  return profiles
end

if config.plugins.terminal.profiles == nil then config.plugins.terminal.profiles = detect_profiles() end

local function find_profile(name)
  for _, profile in ipairs(config.plugins.terminal.profiles or {}) do
    if profile.name == name then return profile end
  end
end

-- whether two paths of programs are the same file's (by name: case and slashes
-- don't count on Windows)
local function same_program(a, b)
  if PLATFORM == "Windows" then
    a, b = a:lower():gsub("/", "\\"), b:lower():gsub("/", "\\")
  end
  return a == b
end

---The profile terminals open with when none is given (alt+t): the one named by
---`profile`, else the one running `shell` (the default shell: cmd on Windows,
---$SHELL elsewhere), if a profile does; nil: `shell` and `arguments` as they are.
---@return table?
local function default_profile()
  local c = config.plugins.terminal
  if c.profile and c.profile ~= "" then return find_profile(c.profile) end
  local shell = find_program(c.shell) or c.shell
  for _, profile in ipairs(c.profiles or {}) do
    if same_program(profile.shell, shell) then return profile end
  end
end

-- contrast functions pulled from https://github.com/xtermjs/xterm.js/blob/99df13b085aecb051f1373c5b7f8e819c4f41442/src/common/Color.ts#L285.
local function contrastRatio(l1, l2)
  if l1 < l2 then return (l2 + 0.05) / (l1 + 0.05) end
  return (l1 + 0.05) / (l2 + 0.05)
end

local function relativeLuminance(color)
  local rs = color[1] / 255
  local gs = color[2] / 255
  local bs = color[3] / 255
  local rr = rs <= 0.03928 and rs / 12.92 or (((rs + 0.055) / 1.055) ^ 2.4)
  local rg = gs <= 0.03928 and gs / 12.92 or (((gs + 0.055) / 1.055) ^ 2.4)
  local rb = bs <= 0.03928 and bs / 12.92 or (((bs + 0.055) / 1.055) ^ 2.4)
  return rr * 0.2126 + rg * 0.7152 + rb * 0.0722
end

local function reduceLuminance(bg, fg, ratio)
  local bgL = relativeLuminance(bg)
  local cr = contrastRatio(relativeLuminance(fg), bgL)
  local nFg = { table.unpack(fg) }
  while cr < ratio and (nFg[1] > 0 or nFg[2] > 0 or nFg[3] > 0) do
    -- Reduce by 10% until the ratio is hit
    nFg[1] = nFg[1] - math.max(0, math.ceil(nFg[1] * 0.1))
    nFg[2] = nFg[2] - math.max(0, math.ceil(nFg[2] * 0.1))
    nFg[3] = nFg[3] - math.max(0, math.ceil(nFg[3] * 0.1))
    cr = contrastRatio(relativeLuminance(nFg), bgL)
  end
  return nFg
end

local function increaseLuminance(bg, fg, ratio)
  local bgL = relativeLuminance(bg)
  local cr = contrastRatio(relativeLuminance(fg), bgL)
  local nFg = { table.unpack(fg) }
  local cr = contrastRatio(relativeLuminance(nFg), bgL)
  while cr < ratio and (nFg[1] < 0xFF or nFg[2] < 0xFF or nFg[3] < 0xFF) do
    -- Increase by 10% until the ratio is hit
    nFg[1] = math.min(0xFF, nFg[1] + math.ceil((255 - nFg[1]) * 0.1))
    nFg[2] = math.min(0xFF, nFg[2] + math.ceil((255 - nFg[2]) * 0.1))
    nFg[3] = math.min(0xFF, nFg[3] + math.ceil((255 - nFg[3]) * 0.1))
    cr = contrastRatio(relativeLuminance(nFg), bgL)
  end
  return nFg
end

local function ensureContrastRatio(bg, fg, ratio)
  local bgL = relativeLuminance(bg)
  local fgL = relativeLuminance(fg)
  local cr = contrastRatio(bgL, fgL)
  if cr < ratio then
    if fgL < bgL then
      local resultA = reduceLuminance(bg, fg, ratio)
      local resultARatio = contrastRatio(bgL, relativeLuminance(resultA))
      if resultARatio < ratio then
        local resultB = increaseLuminance(bg, fg, ratio)
        local resultBRatio = contrastRatio(bgL, relativeLuminance(resultB))
        return resultARatio > resultBRatio and resultA or resultB
      end
      return resultA
    end
    local resultA = increaseLuminance(bg, fg, ratio)
    local resultARatio = contrastRatio(bgL, relativeLuminance(resultA))
    if resultARatio < ratio then
      local resultB = reduceLuminance(bg, fg, ratio)
      local resultBRatio = contrastRatio(bgL, relativeLuminance(resultB))
      return resultARatio > resultBRatio and resultA or resultB
    end
    return resultA
  end
  return fg
end



local TerminalView = View:extend()

-- whether the view closes when its program exits (false: it stays, showing
-- what the program wrote, as the build plugin's terminal does)
TerminalView.close_on_exit = true

-- the name given with Rename (custom_name), else the title the program sets
function TerminalView:get_name()
  return self.custom_name or self.terminal and self.terminal:name() or "Terminal"
end
function TerminalView:is_modified() return self.modified_since_last_focus end

-- the program in the foreground (the shell's job), if it isn't the shell: on
-- Linux, from /proc (the terminal's foreground process group); nil elsewhere
local function foreground_program(pid)
  local file = io.open("/proc/" .. pid .. "/stat")
  local stat = file and file:read("a")
  if file then file:close() end
  local tpgid = stat and tonumber(stat:match("%)%s+%S+%s+%S+%s+%S+%s+%S+%s+%S+%s+(%-?%d+)"))
  if not tpgid or tpgid <= 0 or tpgid == pid then return nil end
  file = io.open("/proc/" .. tpgid .. "/comm")
  local comm = file and file:read("l")
  if file then file:close() end
  return comm
end

-- the tab's tooltip: the program's own title if the tab was renamed, what's
-- running in the foreground, the directory the shell is in, the profile, and
-- how the program ended
function TerminalView:get_tab_tooltip_info()
  local t = {}
  local term = self.terminal
  if not term then return t end
  local title = term:name()
  if self.custom_name and title and title ~= self.custom_name then
    table.insert(t, "\"" .. title .. "\"")
  end
  local code, signal = term:exited()
  if code then
    table.insert(t, signal >= 0 and ("killed by signal " .. signal)
      or code >= 0 and ("exited with " .. code) or "exited")
  else
    local pid = term:pid()
    local program = pid and PLATFORM == "Linux" and foreground_program(pid)
    if program then table.insert(t, "running " .. program) end
    local cwd = self:get_cwd()
    if cwd then table.insert(t, "in " .. common.home_encode(cwd)) end
  end
  if self.options.profile then table.insert(t, self.options.profile .. " profile") end
  return t
end
function TerminalView:supports_text_input() return true end

-- the workspace plugin reopens a terminal tab (as a new shell) with its profile and
-- the directory it started in (not where it's cd'd to since: that isn't known); the
-- directory only if a new tab wouldn't start there, so the rest follow the project
-- (called on the saved view's class, which may extend TerminalView)
function TerminalView:get_workspace_state()
  local pwd = config.plugins.terminal.environment.PWD
  if type(pwd) == "function" then pwd = pwd() end
  local cwd = self.cwd ~= pwd and self.cwd or nil
  if self.options.profile or cwd or self.custom_name then
    return { profile = self.options.profile, cwd = cwd, name = self.custom_name }
  end
end
-- the panel's terminal isn't: terminal:swap-focus makes another
function TerminalView:is_transient()
  return core.terminal_view == self and panel.contains(self) or TerminalView.super.is_transient(self)
end
function TerminalView:from_workspace_state(state)
  local info = state.cwd and system.get_file_info(state.cwd)
  local environment = info and info.type == "dir" and { PWD = state.cwd } or nil
  local view = self({ profile = state.profile, environment = environment })
  view.custom_name = state.name
  return view
end

---The directory the shell is in now: on Linux where it's cd'd to (/proc tells),
---elsewhere the one it started in (nil: the configured PWD's).
function TerminalView:get_cwd()
  local pid = self.terminal and self.terminal:pid()
  return pid and system.absolute_path("/proc/" .. pid .. "/cwd") or self.cwd
end


-- Links, opened by ctrl+click: hyperlinks programs mark (OSC 8), and URLs, DOIs,
-- existing files' paths (path:line:col) and directories' in the text, found by
-- the openurl plugin if it's there. A link wrapped over rows is one.

local function get_openurl()
  if config.plugins.openurl == false then return nil end
  local ok, openurl = pcall(require, "plugins.openurl")
  return ok and type(openurl) == "table" and openurl.link_at and openurl or nil
end

-- this machine's name, as file:// URIs have it (ls --hyperlink); false if unknown
local hostname

-- a file:// URI's path, if it's on this machine (no host, localhost, or its name)
local function file_uri_path(uri)
  local host, path = uri:match("^file://([^/]*)(/.*)$")
  if not path then return nil end
  if host ~= "" and host ~= "localhost" then
    if hostname == nil then
      local file = io.open("/etc/hostname")
      hostname = file and file:read("l") or os.getenv("COMPUTERNAME") or false
      if file then file:close() end
    end
    if not hostname or host:lower() ~= hostname:lower() then return nil end
  end
  path = path:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
  if PLATFORM == "Windows" then path = path:gsub("^/(%a:)", "%1"):gsub("/", "\\") end
  return path
end

-- an OSC 8 hyperlink as an openurl link: a file on this machine is a path, a
-- directory a dir
local function uri_link(uri)
  local path = file_uri_path(uri)
  local info = path and system.get_file_info(path)
  if info and info.type == "file" then return { kind = "path", target = path } end
  if info and info.type == "dir" then return { kind = "dir", target = path } end
  return { kind = "url", target = uri }
end

---The link at a cell (col from 0, and row as terminal:lines() numbers them), if
---any: { uri = (a hyperlink's, if it is one), link = (as openurl has links;
---nil without openurl), dir = (where its path was found), ranges = { { row,
---col1, col2 (exclusive) }... } (what it spans, by row) }.
function TerminalView:link_at(col, row)
  if not self.terminal then return nil end
  local key = table.concat({ col, row, self.output_count or 0, self.lines }, ":")
  if self.link_cache and self.link_cache.key == key then return self.link_cache.link end
  local link
  local uri, col1, col2 = self.terminal:link(col, row)
  if uri then
    link = { uri = uri, link = get_openurl() and uri_link(uri), ranges = { { row, col1, col2 } } }
  else
    local openurl = get_openurl()
    local _, total = self.terminal:scrollback()
    -- rows around it, for a line wrapped over them
    local margin = 20
    local doc = openurl and search.snapshot(self, math.max(row - margin, -total),
      math.min(row + margin, self.lines - 1))
    local segment = doc and doc.row_segment[row]
    if segment and col < segment.chars then
      local line, byte = doc:from_row_col(row, col)
      local cwd = self:get_cwd()
      local dirs = { cwd or core.project_dir }
      for _, dir in ipairs(core.project_directories) do table.insert(dirs, dir.name) end
      local found = openurl.link_at(doc.lines[line], byte, dirs)
      if found then
        link = { link = found, dir = cwd, ranges = {} }
        local row1, c1 = doc:to_row_col(line, found.start)
        local row2, c2 = doc:to_row_col(line, found.stop + 1, true)
        for r = row1, row2 do
          table.insert(link.ranges, { r, r == row1 and c1 or 0,
            r == row2 and c2 or doc.row_segment[r].chars })
        end
      end
    end
  end
  self.link_cache = { key = key, link = link }
  return link
end

---The link at a point of the view, if any.
function TerminalView:link_at_point(x, y)
  if not self.terminal or self:scrollbar_overlaps_point(x, y) then return nil end
  local col, row = self:convert_coordinates(x, y)
  if row >= self.lines then return nil end
  return self:link_at(col, row - self.terminal:scrollback())
end

---Opens a link as openurl does: text files in the editor, the rest in the
---system's programs. Without openurl (only hyperlinks are links then), files in
---the editor.
function TerminalView:open_link(link)
  local openurl = get_openurl()
  if openurl and link.link then
    openurl.open(link.link, link.dir)
    return
  end
  local path = file_uri_path(link.uri)
  local info = path and system.get_file_info(path)
  if info and info.type == "file" then
    core.root_view:open_doc(core.open_doc(path))
  else
    local ok, err = system.open_url(link.uri)
    if not ok then core.error("Can't open %s: %s", link.uri, err) end
  end
end

---Options are config.plugins.terminal, overridden by the profile (options.profile,
---else, or if there's no such profile, the default one; none if options.shell is
---given, as for the build plugin's "DUMMY" view), overridden by options;
---environment is merged at each step.
function TerminalView:new(options)
  TerminalView.super.new(self)
  options = options or {}
  local base = config.plugins.terminal
  local profile = not options.shell
    and (options.profile and find_profile(options.profile) or default_profile()) or {}
  local environment = common.merge(common.merge(base.environment, profile.environment), options.environment)
  options = common.merge(common.merge(base, profile), options)
  options.environment = environment
  options.profile = profile.name
  options.name = nil
  self.options = options
  -- draw with copies of the fonts, whose letter spacing snap_cell_width sets (a copy
  -- of a zoomable font, as the code font, is zoomable too); bold at its font's size:
  -- views can have different fonts (options.font)
  self.options.font = self.options.font:copy(self.options.font:get_size())
  self.options.bold_font = self.options.bold_font:copy(self.options.font:get_size())
  self:snap_cell_width()
  self.options.environment = common.merge(options.environment, {})
  for k,v in pairs(self.options.environment) do
    -- a function gives the value; nil from it leaves the variable as the editor's (not
    -- `v() or v`, which kept the function: PWD's, before a project is open)
    if type(v) == "function" then self.options.environment[k] = v() end
  end
  -- the directory the shell starts in
  self.cwd = self.options.environment.PWD or nil
  if PLATFORM == "Windows" then
    -- cmd's title (the tab's name) is its path, and cd doesn't change it: its prompt
    -- sets it to the current directory (OSC 0) instead, unless PROMPT is configured
    local program = self.options.shell:lower():match("[^/\\]*$")
    if program == "cmd.exe" and self.options.environment.PROMPT == nil then
      self.options.environment.PROMPT = "$E]0;$P$E\\" .. (os.getenv("PROMPT") or "$P$G")
    end
    -- PowerShell's likewise: its prompt function (after $PROFILE, which may replace it)
    -- is wrapped to set it first, unless the arguments run something themselves
    if program == "powershell.exe" or program == "pwsh.exe" then
      local runs = false
      for _, argument in ipairs(self.options.arguments) do
        local a = argument:lower()
        if a:find("^[-/]c") or a:find("^[-/]f") or a:find("^[-/]e[nc]") or a:find("^[-/]noe") then runs = true end
      end
      if not runs then
        self.options.arguments = common.merge(self.options.arguments, {})
        table.insert(self.options.arguments, "-NoExit")
        table.insert(self.options.arguments, "-Command")
        table.insert(self.options.arguments, "$global:__lite_xl_prompt = $function:prompt; "
          .. "function global:prompt { $Host.UI.RawUI.WindowTitle = $PWD.Path; & $global:__lite_xl_prompt }")
      end
    end
  end
  self.cursor = "ibeam"
  self.scrollable = true
  self.last_size = { x = self.size.x, y = self.size.y }
  self.focused = false
  self.modified_since_last_focus = false
end

function TerminalView:shift_selection_update()
  local shifts = self.terminal:update()
  if shifts then self:on_output(shifts) end
  return shifts
end

---Called after output is read (or written with terminal:output), which
---scrolled `shifts` lines.
function TerminalView:on_output(shifts)
  -- not for the shell redrawing its prompt as the terminal is resized (SIGWINCH): a
  -- line less while the command view is open (the tab switcher's list, ctrl+p)
  if not self.focused and system.get_time() - (self.resized_at or -math.huge) > 0.5 then
    self.modified_since_last_focus = true
  end
  -- counts output read, so a cached search doc knows it's out of date
  self.output_count = (self.output_count or 0) + 1
  if self.selection then
    self.selection[2] = self.selection[2] - shifts
    self.selection[4] = self.selection[4] - shifts
    if math.abs(math.min(self.selection[2], self.selection[4])) > self.options.scrollback_limit then
      self.selection = nil
    end
  end
  if type(self.pressing) == "table" then
    self.pressing[2] = self.pressing[2] - shifts
  end
end


---The environment for libterminal from variables to set (false unsets one):
---the variables themselves, or on Windows the whole environment block, the
---editor's with them, as CreateProcess takes it.
function TerminalView.native_environment(variables)
  if PLATFORM ~= "Windows" then return variables end
  -- names ignore case: a variable replaces the editor's of any case
  local entries = {}
  for k,v in pairs(terminal_native.getenv()) do entries[k:upper()] = { k, v } end
  for k,v in pairs(variables) do entries[k:upper()] = { k, v } end
  local t = {}
  for _, entry in pairs(entries) do
    if entry[2] ~= false then table.insert(t, entry[1] .. "=" .. entry[2]) end
  end
  -- CreateProcess wants the block sorted by name, ignoring case ("=C:=..." first)
  table.sort(t, function(a, b) return a:match("^[^=]*"):upper() < b:match("^[^=]*"):upper() end)
  return table.concat(t, "\0") .. "\0\0"
end

function TerminalView:spawn()
  self.terminal = terminal_native.new(self.columns, self.lines, self.options.scrollback_limit, self.options.term, self.options.shell, self.options.arguments, TerminalView.native_environment(self.options.environment), self.options.debug)
  -- We make this weak so that any other method of closing the view gets caught up in the garbage collection and the coroutine doesn't count as a reference for gc purposes.
  local weak_table = { self = self }
  setmetatable(weak_table, { __mode = "v" })
  self.routine = self.routine or core.add_thread(function()
    while weak_table.self and weak_table.self.terminal do
      local shifts = weak_table.self:shift_selection_update()
      core.redraw = shifts or core.redraw
      -- read again as soon as there's more (none once the shell has exited), not a
      -- frame later: a pty holds little (about 1 KB on macOS), and a program with
      -- more to write waits until it's read. The redraws are still once a frame
      -- (core.run draws for background sources when the next frame is due).
      -- (on Windows also for the program's exit, which ends the output: watch_source)
      local source, exit_source = weak_table.self.terminal:watch_source()
      if not source then break end
      core.wait_for({ core.watch_readable(source), exit_source and core.watch_readable(exit_source) })
    end
  end)
end


function TerminalView:get_padding()
  local padding = self.options.padding
  return (padding.x or 0) * SCALE, (padding.y or 0) * SCALE
end


-- row height: the font's, plus line_spacing rounded to whole pixels
function TerminalView:get_line_height()
  local font = self.options.font
  return font:get_height() + math.floor(self.options.line_spacing * font:get_pixel_size() + 0.5)
end


-- Cells a whole number of pixels wide. The renderer draws a glyph differently at each
-- third of a pixel (subpixel positioning), so with fractional cells the same text
-- looks heavier or lighter as it moves along a row. The width asked for (the advance
-- plus letter_spacing) is rounded down only when it's within 1/4 px of the pixel
-- below: squeezing glyphs together costs more at small sizes (Menlo at 12 px is
-- 7.2 px wide; 6 px cells run its letters together). Again after a zoom.
function TerminalView:snap_cell_width()
  local font, bold = self.options.font, self.options.bold_font
  local px = font:get_pixel_size()
  if self.snapped_size == px then return end
  font:set_letter_spacing(0)
  bold:set_letter_spacing(0)
  local natural, bold_natural = font:get_width(" "), bold:get_width(" ")
  local cell = math.max(math.floor(natural + self.options.letter_spacing * px + 0.75), 1)
  font:set_letter_spacing((cell - natural) / px)
  bold:set_letter_spacing((cell - bold_natural) / bold:get_pixel_size())
  self.snapped_size = px
end


function TerminalView:update()
  self:snap_cell_width()
  -- not while hidden (a collapsed panel): shrunk to a line, a terminal would push
  -- what's on screen to the scrollback, and it doesn't come back
  if self.size.x > 0 and self.size.y > 0 and ((self.last_font_size and self.last_font_size ~= self.options.font:get_pixel_size()) or not self.terminal or self.last_size.x ~= self.size.x or self.last_size.y ~= self.size.y) then
    local padding_x, padding_y = self:get_padding()
    self.columns = math.max(math.floor((self.size.x - padding_x*2) / self.options.font:get_width("W")), 1)
    self.lines = math.max(math.floor((self.size.y - padding_y*2) / self:get_line_height()), 1)
    if self.lines > 0 and self.columns > 0 then
      if not self.terminal then
        self:spawn()
      else
        local columns, lines = self.terminal:size()
        if columns ~= self.columns or lines ~= self.lines then self.resized_at = system.get_time() end
        self.terminal:size(self.columns, self.lines)
        self.last_size = { x = self.size.x, y = self.size.y }
      end
    end
  end
  if self.terminal then
    if self.deferred_input then
      self:input(self.deferred_input)
      self.deferred_input = nil
    end
    if not self.close_on_exit or self.terminal:exited() == false then
      self.cursor = "ibeam"
      if self.terminal:mouse_tracking_mode()
         or self.v_scrollbar.hovering.track
         or self.v_scrollbar.hovering.track then
        self.cursor = "arrow"
      end
      if self.link_hover_shown then self.cursor = "hand" end
      if (core.active_view == self and not self.focused) or (core.active_view ~= self and self.focused) then
        self.focused = core.active_view == self
        self.modified_since_last_focus = false
        self.terminal:focused(self.focused)
      end
      local x, y, mode = self:get_cursor()
      if mode == "blinking" then
        local T, t0 = config.blink_period, core.blink_start
        local ta, tb = core.blink_timer, system.get_time()
        if ((tb - t0) % T < T / 2) ~= ((ta - t0) % T < T / 2) then
          core.redraw = true
        end
        core.blink_timer = tb
      end
      if self.scrolling_offscreen and (not self.last_scroll_time or system.get_time() - self.last_scroll_time > self.options.scrolling_speed) then
        self.last_scroll_time = system.get_time()
        self.terminal:scrollback(self.terminal:scrollback() + self.scrolling_offscreen)
        core.redraw = true
      end
      local scrollback, total_scrollback = self.terminal:scrollback()
      local lh = self:get_line_height()
      -- the scrollbar's percent is the scroll offset from the top over the scrollable
      -- size (as View sets it), so at 0 scrollback it's (size - visible) / size
      local scrollable = self:get_scrollable_size()
      self.v_scrollbar:set_size(self.position.x, self.position.y, self.size.x, self.size.y, scrollable)
      self.v_scrollbar:set_percent((total_scrollback - scrollback) * lh / scrollable)
      self.v_scrollbar:update()
    else
      core.add_thread(function()
        self:close()
      end)
    end
  end
  self.last_font_size = self.options.font:get_pixel_size() -- changes with the scale and the zoom too
end


function TerminalView:set_target_size(axis, value)
  if axis == "y" then
    self.size.y = value
    return true
  end
end

function TerminalView:convert_color(int, target, should_bright)
  local attributes = int >> 24
  local type = (attributes & 0x7)
  if type == 0 then
    if target == "foreground" then return self.options.text, attributes end
    return self.options.background, attributes
  elseif type == 1 then
    if target == "foreground" then return self.options.background, attributes end
    return self.options.text, attributes
  elseif type == 2 then
    local index = (int >> 16) & 0xFF
    if index < 8 and should_bright and (((attributes >> 3) & 0x1) ~= 0) then index = index + 8 end
    return self.options.colors[index], attributes
  elseif type == 3 then
    return { ((int >> 16) & 0xFF), ((int >> 8) & 0xFF), ((int >> 0) & 0xFF), 255 }, attributes
  end
  return nil
end

function TerminalView:sorted_selection()
  if not self.selection then return nil end
  local selection = { table.unpack(self.selection) }
  if selection[2] > selection[4] or (selection[2] == selection[4] and selection[1] > selection[3]) then
    selection = { selection[3], selection[4], selection[1], selection[2] }
  end
  return selection
end


local contrast_foreground = {}
function TerminalView:draw()
  self:draw_background(self.options.background)
  if self.terminal then
    local space_width = self.options.font:get_width(" ")
    local padding_x, padding_y = self:get_padding()

    local y = self.position.y + padding_y
    local lh = self:get_line_height()
    local text_y = math.floor((lh - self.options.font:get_height()) / 2)
    core.redraw = self:shift_selection_update() or core.redraw
    local cursor_x, cursor_y, mode = self:get_cursor()


    local selection = self:sorted_selection()
    local matches, match_color = self:get_search_matches()
    for line_idx, line in ipairs(self.terminal:lines()) do
      local x = self.position.x + padding_x
      local row_matches = matches and matches[line_idx - 1 - self.terminal:scrollback()]
      local col = 0
      local should_draw_cursor = false
      if mode ~= "hidden" and core.active_view == self and line_idx - 1 == cursor_y and self.terminal:scrollback() == 0 then
        if mode == "blinking" then
          local T = config.blink_period
          if (core.blink_timer - core.blink_start) % T < T / 2 then
            should_draw_cursor = true
          end
        else
          should_draw_cursor = true
        end
      end
      local offset = 0
      local foreground, background, text_style
      for i = 1, #line, 2 do
        background = self:convert_color(line[i] & 0xFFFFFFFF, "background")
        foreground, text_style = self:convert_color(line[i] >> 32, "foreground", self.options.bold_text_in_bright_colors)

        if config.plugins.terminal.minimum_contrast_ratio > 0 then
          if not contrast_foreground[line[i]] then
            contrast_foreground[line[i]] = ensureContrastRatio(background, foreground, config.plugins.terminal.minimum_contrast_ratio)
          end
          foreground = contrast_foreground[line[i]]
        end
        
        local font = (((text_style >> 3) & 0x1) ~= 0) and self.options.bold_font or self.options.font
        local text = line[i+1]:gsub(search.wide_filler, " ")
        local length = text:ulen()
        local valid_utf8 = length ~= nil
        local subfunc, lengthfunc = string.usub, string.ulen
        if not valid_utf8 then
          length = #text
          lengthfunc = function(str) return #str end
          subfunc = string.sub
        end
        local idx = (line_idx - 1) - self.terminal:scrollback()
        local sections = { { background, foreground, text } }
        if selection then
          if ((idx == selection[2] and selection[1] <= offset) or selection[2] < idx) and (selection[4] > idx or (idx == selection[4] and (selection[3] >= offset + length))) then -- overlaps all
            sections = { { foreground, background, text } }
          elseif (idx == selection[2] and idx == selection[4] and selection[1] > offset and selection[3] < offset + length) then -- overlaps in middle
            sections = { { background, foreground, subfunc(text, 1, selection[1] - offset) }, { foreground, background, subfunc(text, selection[1] - offset + 1, selection[3] - offset) }, { background, foreground, subfunc(text, selection[3] - offset + 1, length) } }
          elseif (selection[2] < idx or (idx == selection[2] and selection[1] <= offset)) and (idx == selection[4] and selection[3] < offset + length and selection[3] >= offset) then -- overlaps start
            sections = { { foreground, background, subfunc(text, 1, selection[3] - offset) }, { background, foreground, subfunc(text, selection[3] - offset + 1, length) } }
          elseif (idx == selection[2] and selection[1] < offset + length and selection[1] >= offset) and (selection[4] > idx or (selection[4] == idx and selection[3] >= offset + length)) then -- overlaps end
            sections = { { background, foreground, subfunc(text, 1, selection[1] - offset) }, { foreground, background, subfunc(text, selection[1] - offset + 1, length) } }
          end
        end
        -- split sections further, to insert an inverted bit for the cursor
        if should_draw_cursor and cursor_x >= offset and cursor_x < offset + length then
          local local_offset = offset
          for i,v in ipairs(sections) do
            local len = lengthfunc(v[3])
            if cursor_x >= local_offset and cursor_x < local_offset + len then
              sections[i] = nil
              local target = i
              if cursor_x ~= local_offset then
                table.insert(sections, target, { v[1], v[2], subfunc(v[3], 1, cursor_x - local_offset) })
                target = target + 1
              end
              table.insert(sections, target, { v[2], v[1], subfunc(v[3], cursor_x - local_offset + 1, cursor_x - local_offset + 1) })
              target = target + 1
              if cursor_x ~= local_offset + len - 1 then
                table.insert(sections, target, { v[1], v[2], subfunc(v[3], cursor_x - local_offset + 2) })
              end
              break
            end
            local_offset = local_offset + len
          end
        end
        for i, section in ipairs(sections) do
          if section then
            local background, foreground, text = table.unpack(section)
            local chars = text:ulen() or #text
            if background and background ~= self.options.background then
              renderer.draw_rect(x, y, chars*space_width, lh, background)
            end
            for _, m in ipairs(row_matches or {}) do
              local c1, c2 = math.max(m[1], col), math.min(m[2], col + chars)
              if c2 > c1 then
                renderer.draw_rect(x + (c1 - col)*space_width, y, (c2 - c1)*space_width, lh, match_color)
              end
            end
            col = col + chars
            if text:find("[\128-\255]") and text:ulen() then
              -- a glyph from a fallback font can be wider or narrower than a
              -- cell (※ is): each goes in its own cell, or the rest of the
              -- row would shift
              for ch in text:gmatch(utf8.charpattern) do
                renderer.draw_text(font, ch, x, y + text_y, foreground)
                x = x + space_width
              end
            else
              renderer.draw_text(font, text, x, y + text_y, foreground)
            end
            x = self.position.x + padding_x + col * space_width
          end
        end
        offset = offset + length
      end
      y = y + lh
    end
    self:draw_link_hover()
  end
  TerminalView.super.draw_scrollbar(self)
end

-- the link ctrl+click would open, under the mouse while ctrl is held: underlined,
-- with a hand for the mouse cursor
function TerminalView:draw_link_hover()
  local m = self.mouse_hover
  local link = m and keymap.modkeys["ctrl"] and not self.pressing and self:link_at_point(m.x, m.y)
  self.link_hover_shown = link and true or false
  if not link then return end
  local padding_x, padding_y = self:get_padding()
  local w, lh = self.options.font:get_width(" "), self:get_line_height()
  local thickness = math.max(1, math.floor(SCALE + 0.5))
  local text_bottom = math.floor((lh - self.options.font:get_height()) / 2) + self.options.font:get_height()
  local scrollback = self.terminal:scrollback()
  for _, range in ipairs(link.ranges) do
    local screen_row = range[1] + scrollback
    if screen_row >= 0 and screen_row < self.lines then
      local x = self.position.x + padding_x + range[2] * w
      local y = self.position.y + padding_y + screen_row * lh + text_bottom - thickness
      renderer.draw_rect(x, y, (range[3] - range[2]) * w, thickness, self.options.text)
    end
  end
end

-- the search_ui plugin's Highlight All: the matches on screen, as lists of
-- { col1, col2 (exclusive) } by row, and the color to mark them; nil if none
function TerminalView:get_search_matches()
  local search_ui = package.loaded["plugins.search_ui"]
  local match, color = nil, nil
  if search_ui and search_ui.highlight_matcher then
    match, color = search_ui.highlight_matcher(self)
  end
  if not match then return nil end
  local scrollback, total = self.terminal:scrollback()
  local first, last = -scrollback, -scrollback + self.lines - 1
  -- with rows around the screen, for lines wrapped over its edges
  local margin = 20
  local doc = search.snapshot(self, math.max(first - margin, -total),
    math.min(last + margin, self.lines - 1))
  local selection = self:sorted_selection()
  local rows = {}
  for line, text in ipairs(doc.lines) do
    for _, m in ipairs(match(text)) do
      local row1, col1 = doc:to_row_col(line, m[1])
      local row2, col2 = doc:to_row_col(line, m[2], true)
      local selected = selection and selection[1] == col1 and selection[2] == row1
        and selection[3] == col2 and selection[4] == row2
      if not selected and row2 >= first and row1 <= last then
        for row = math.max(row1, first), math.min(row2, last) do
          rows[row] = rows[row] or {}
          table.insert(rows[row], { row == row1 and col1 or 0,
            row == row2 and col2 or doc.row_segment[row].chars })
        end
      end
    end
  end
  return rows, color
end

function TerminalView:convert_coordinates(x, y)
  local w = self.options.font:get_width(" ")
  local padding_x, padding_y = self:get_padding()
  local col_exact = math.floor((x - self.position.x - padding_x) / w)
  local col_approx = common.round((x - self.position.x - padding_x) / w)
  local row = math.floor((y - self.position.y - padding_y) / self:get_line_height())
  return math.max(0, col_exact), math.max(0, row), math.max(0, col_approx)
end

function TerminalView:get_word_boundaries(col, row)
  for line_idx, line in ipairs(self.terminal:lines()) do
    if line_idx == row + 1 then
      local text = ""
      for i = 1, #line, 2 do
        text = text .. line[i+1]
      end
      local scrollback = self.terminal:scrollback()
      row = row - scrollback
      if text:sub(col + 1, col + 1):match("%s") then
        return col, row, col + 1, row
      end
      local next_space = text:find("%s", col + 1) or #text
      local last_space = 0
      local idx = text:reverse():find("%s", #text - col)
      if idx then
        last_space = (#text - idx) + 1
      end
      return last_space, row, next_space - 1, row
    end
  end
end

function TerminalView:on_mouse_pressed(button, x, y, clicks)
  local result = self.v_scrollbar:on_mouse_pressed(button, x, y, clicks)
  if result then
    if type(result) == "string" then
      local dir = result == "page_backward" and 1 or -1
      self.terminal:scrollback(self.terminal:scrollback() + dir * self.lines)
    elseif result ~= true then
      self:scroll_to_percent(result)
    end
    return true
  end
  -- ctrl+click on a link opens it (terminal:open-link-at-mouse): not a click
  -- for the program, nor the start of a selection
  if button == "left" and keymap.modkeys["ctrl"] and self:link_at_point(x, y) then
    return false
  end
  if button == "left" then
    local col, row, col_approx = self:convert_coordinates(x, y)
    local inverted = config.plugins.terminal.inversion_key and keymap.modkeys[config.plugins.terminal.inversion_key]
    if not inverted and self.terminal:mouse_tracking_mode() == "x10" then
      self.terminal:input("\x1B[M" .. string.char(32) .. string.char(32 + col + 1) .. string.char(32 + row + 1) )
    elseif not inverted and self.terminal:mouse_tracking_mode() == "normal" then
      self.terminal:input("\x1B[M" .. string.char(32) .. string.char(32 + col + 1) .. string.char(32 + row + 1) )
      self.mouse_held, self.mouse_cell = true, { col, row }
    elseif not inverted and self.terminal:mouse_tracking_mode() == "sgr" then
      self.terminal:input("\x1B[<0;" .. (col+1) .. ";" .. (row+1) .. "M" )
      self.mouse_held, self.mouse_cell = true, { col, row }
    else
      if clicks % 4 == 1 then
        self.selection = nil
        -- a drag selects from here: by the first move (moves are merged into
        -- one a frame), the mouse may be several characters on
        self.pressing = { col_approx, row - self.terminal:scrollback() }
      elseif clicks % 4 == 2 then
        self.word_selecting = { self:get_word_boundaries(col, row) }
        self.selection = { table.unpack(self.word_selecting) }
      elseif clicks % 4 == 3 then
        local scrollback = self.terminal:scrollback()
        row = row - scrollback
        self.row_selecting = { 0, row, 0, row + 1 }
        self.selection = { 0, row, 0, row + 1 }
      end
    end
  end
end

function TerminalView:on_mouse_left()
  TerminalView.super.on_mouse_left(self)
  self.mouse_hover = nil
end

function TerminalView:on_mouse_moved(x, y, dx, dy)
  local result = self.v_scrollbar:on_mouse_moved(x, y, dx, dy)
  if result then
    if result ~= true then
      self:scroll_to_percent(result)
    end
    return true
  end
  self.mouse_x = x
  self.mouse_y = y
  self.mouse_hover = { x = x, y = y }
  -- motion to the program, by cell: while the button pressed in it is held
  -- (button-event tracking: a drag, e.g. selecting in a full-screen program),
  -- or always (any-event)
  local mode, motion
  if self.terminal then mode, motion = self.terminal:mouse_tracking_mode() end
  if not self.pressing and not self.word_selecting and not self.row_selecting
      and (motion == "any" or (motion == "button" and self.mouse_held)) then
    local col, row = self:convert_coordinates(x, y)
    col, row = math.min(col, self.columns - 1), math.min(row, self.lines - 1)
    local last = self.mouse_cell
    if not last or last[1] ~= col or last[2] ~= row then
      self.mouse_cell = { col, row }
      local code = 32 + (self.mouse_held and 0 or 3) -- motion, left button or none
      if mode == "sgr" then
        self.terminal:input("\x1B[<" .. code .. ";" .. (col+1) .. ";" .. (row+1) .. "M")
      else
        self.terminal:input("\x1B[M" .. string.char(32 + code) .. string.char(32 + col + 1) .. string.char(32 + row + 1))
      end
    end
    return
  end
  if self.pressing or self.word_selecting or self.row_selecting then
    if y < self.position.y then
      self.scrolling_offscreen = 1
    elseif y > self.position.y + self.size.y then
      self.scrolling_offscreen = -1
    else
      self.scrolling_offscreen = nil
    end
    local col, line, col_approx = self:convert_coordinates(x, y)
    local scrollback = self.terminal:scrollback()
    if not self.selection then
      local start = type(self.pressing) == "table" and self.pressing or { col_approx, line - scrollback }
      self.selection = { start[1], start[2] }
    end
    if not self.word_selecting and not self.row_selecting then
      self.selection[3] = col_approx
      self.selection[4] = line - scrollback
    elseif self.word_selecting then
      local col1, line1, col2, line2 = self:get_word_boundaries(col, line)
      if not col1 then
        self.selection[3] = col
        self.selection[4] = line - scrollback
      elseif self.word_selecting[2] > line1 or (self.word_selecting[2] == line1 and self.word_selecting[1] >= col1) then
        self.selection[1] = col1
        self.selection[2] = line1
        self.selection[3] = self.word_selecting[3]
        self.selection[4] = self.word_selecting[4]
      else
        self.selection[1] = self.word_selecting[1]
        self.selection[2] = self.word_selecting[2]
        self.selection[3] = col2
        self.selection[4] = line2
      end
    else
      self.selection[1] = 0
      self.selection[2] = math.min(self.row_selecting[2], line - scrollback)
      self.selection[3] = 0
      self.selection[4] = math.max(self.row_selecting[4], line - scrollback + 1)
    end
  end
end


function TerminalView:on_mouse_released(button, x, y)
  self.v_scrollbar:on_mouse_released(button, x, y)
  -- the release can come before the first update has spawned the terminal (a
  -- click in the treeview's menu opening a terminal tab under the pointer)
  if button == "left" and self.terminal then
    -- reported if the press was: not one inverted (selecting text), nor a
    -- ctrl+click on a link
    local reported = self.mouse_held
    self.pressing = false
    self.mouse_held = nil
    self.word_selecting = nil
    self.row_selecting = nil
    self.scrolling_offscreen = nil
    local col, row = self:convert_coordinates(x, y)
    if not reported then
      return
    elseif self.terminal:mouse_tracking_mode() == "normal" then
      self.terminal:input("\x1B[M" .. string.char(32 + 3) .. string.char(32 + col + 1) .. string.char(32 + row + 1) )
    elseif self.terminal:mouse_tracking_mode() == "sgr" then
      self.terminal:input("\x1B[<0;" .. (col+1) .. ";" .. (row+1) .. "m")
    end
  end
end


-- inverse of the percent set in update: a scrollbar result to scrollback lines
function TerminalView:scroll_to_percent(percent)
  local _, total_scrollback = self.terminal:scrollback()
  local lines = math.floor(percent * self:get_scrollable_size() / self:get_line_height() + 0.5)
  self.terminal:scrollback(common.clamp(total_scrollback - lines, 0, total_scrollback))
end

function TerminalView:get_scrollable_size()
  if not self.terminal then return self.size.y end
  local lh = self:get_line_height()
  local _, total_scrollback = self.terminal:scrollback()
  return total_scrollback * lh + self.size.y
end


function TerminalView:input(text)
  if self.terminal then
    self.terminal:input(text)
    if self.terminal:scrollback() ~= 0 then self.terminal:scrollback(0) end
    self:shift_selection_update()
    core.redraw = true
    return true
  else
    self.deferred_input = (self.deferred_input or "") .. text
  end
  return false
end

---The cursor's column and row on the screen, and its mode ("hidden", ...).
function TerminalView:get_cursor()
  return self.terminal:cursor()
end

---Whether keys and text go to the program (else to the editor's commands).
function TerminalView:accepts_input()
  return self.terminal ~= nil
end

---Clears the screen and the scrollback.
function TerminalView:clear()
  self.terminal:clear()
  self.selection = nil
  self:input(self.options.newline)
end

function TerminalView:on_text_input(text)
  return self:input(text)
end


function TerminalView:close()
  if self.terminal then
    -- also wakes the thread reading it, which then ends
    local source, exit_source = self.terminal:watch_source()
    if source then core.unwatch_readable(source) end
    if exit_source then core.unwatch_readable(exit_source) end
    self.terminal:close()
  end
  -- not in a node while the panel's terminal is hidden
  local node = core.root_view.root_node:get_node_for_view(self)
  if node then node:close_view(core.root_view.root_node, self) end
  if core.terminal_view == self then core.terminal_view = nil end
  self.terminal = nil
  self.routine = nil
end


function TerminalView:get_text(line1, col1, line2, col2)
  local full_buffer = {}
  for line_idx, line in ipairs(self.terminal:lines(line1, line2)) do
    local idx = line_idx - 1 + line1
    local offset = 0
    for i = 1, #line, 2 do
      local text = line[i + 1]
      local length = text:ulen()
      local usub = string.usub
      if length == nil then
        length = #text
        usub = string.sub
      end
      if idx == line1 and idx == line2 then
        if offset + length >= col1 and offset <= col2 then
          local s = math.max(col1 - offset, 0) + 1
          local e = math.min(col2 - offset, length)
          table.insert(full_buffer, usub(text, s, e))
        end
      elseif idx == line1 then
        if offset + length >= col1 then
          local s = math.max(col1 - offset, 0) + 1
          table.insert(full_buffer, usub(text, s, length))
        end
      elseif idx > line1 and idx < line2 then
        table.insert(full_buffer, text)
      elseif idx == line2 then
        if offset <= col2 then
          local e = math.min(col2 - offset, length)
          table.insert(full_buffer, usub(text, 1, e))
        end
      end
      offset = offset + length
    end
  end
  return (table.concat(full_buffer):gsub(search.wide_filler, ""))
end


-- for the search_ui plugin: the text as a doc, rebuilt after new output
function TerminalView:get_search_doc()
  if not self.terminal then return nil end
  local _, total = self.terminal:scrollback()
  local key = table.concat({ self.output_count or 0, total, self.columns, self.lines }, ":")
  if self.search_doc_key ~= key then
    self.search_doc = search.snapshot(self, -total, self.lines - 1)
    self.search_doc_key = key
  end
  self.search_doc.search_backward = config.plugins.terminal.search_backward
  return self.search_doc
end

-- scrolls a line of the search doc into view: where the selection starts, if on it
function TerminalView:scroll_to_line(line)
  local doc = self:get_search_doc()
  if not doc or not doc.lines[line] then return end
  local row = doc:get_line_row(line)
  local selection = self:sorted_selection()
  if selection and doc.row_segment[selection[2]] and doc.row_segment[selection[2]].line == line then
    row = selection[2]
  end
  local scrollback, total = self.terminal:scrollback()
  if row < -scrollback or row > -scrollback + self.lines - 1 then
    self.terminal:scrollback(common.clamp(math.floor(self.lines / 2) - row, 0, total))
  end
  core.redraw = true
end


command.add(function(amount)
  -- core.root_view.overlapping_view is not in any release yet (as of 2.1.3)
  local view = core.root_view.overlapping_view
                or (core.root_view.overlapping_node and core.root_view.overlapping_node.active_view)
                or core.active_view
  return (view and view:extends(TerminalView)), view, amount
end, {
  ["terminal:scroll"] = function(view, amount)
    if view.terminal:mouse_tracking_mode() then
      local col, row = view:convert_coordinates(view.mouse_x, view.mouse_y)
      if view.terminal:mouse_tracking_mode() == "normal" then
        view.terminal:input("\x1B[M" .. string.char(32 + (amount > 0 and 64 or 65)) .. string.char(32 + col + 1) .. string.char(32 + row + 1) )
      elseif view.terminal:mouse_tracking_mode() == "sgr" then
        view.terminal:input("\x1B[<" .. (amount > 0 and 64 or 65) .. ";" .. (col+1) .. ";" .. (row+1) .. "M" )
      end
    else
      view.accumulated_scroll = (view.accumulated_scroll or 0) + (amount or 1)
      if math.abs(view.accumulated_scroll) >= 1 then
        local delta = math.floor(view.accumulated_scroll + 0.5)
        view.terminal:scrollback(view.terminal:scrollback() + delta)
        view.accumulated_scroll = view.accumulated_scroll - math.floor(view.accumulated_scroll + 0.5)
      end
    end
  end
})


local active_terminal_predicate = function(...)
  return (core.active_view:extends(TerminalView) and core.active_view.terminal), core.active_view, ...
end
command.add(active_terminal_predicate, {
  ["terminal:scroll-up"] = function(view) view.terminal:scrollback(view.terminal:scrollback() + view.lines) end,
  ["terminal:scroll-down"] = function(view) view.terminal:scrollback(view.terminal:scrollback() - view.lines) end,
  ["terminal:scroll-to-end"] = function(view) view.terminal:scrollback(0) end,
  ["terminal:scroll-to-top"] = function(view) view.terminal:scrollback(view.options.scrollback_limit) end,
  ["terminal:clear"] = function(view) view:clear() end,
  ["terminal:close-tab"] = function(view) view:close() end,
  -- the search_ui plugin's pane, searching this terminal
  ["terminal:find"] = function(view)
    if command.map["search-replace:file-search"] then
      command.perform("search-replace:file-search")
    end
  end
})
-- keys sent to the program
local input_predicate = function(...)
  return (core.active_view:extends(TerminalView) and core.active_view:accepts_input()), core.active_view, ...
end
command.add(input_predicate, {
  ["terminal:backspace"] = function(view) view:input(view.options.backspace) end,
  ["terminal:ctrl-backspace"] = function(view) view:input(view.options.backspace == "\b" and "\x7F" or "\b") end,
  ["terminal:alt-backspace"] = function(view) view:input("\x1B" .. view.options.backspace) end,
  ["terminal:insert"] = function(view) view:input("\x1B[2~") end,
  ["terminal:delete"] = function(view) view:input(view.options.delete) end,
  ["terminal:return"] = function(view) view:input(view.options.newline) end,
  ["terminal:enter"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOM" or view.options.newline) end,
  ["terminal:break"] = function(view) view:input("\x03") end,
  ["terminal:eof"] = function(view) view:input("\x04") end,
  ["terminal:suspend"] = function(view) view:input("\x1A") end,
  ["terminal:tab"] = function(view) view:input("\t") end,
  ["terminal:paste"] = function(view)
    if view.terminal:paste_mode() == "bracketed" then
      view:input("\x1B[200~" .. system.get_clipboard() .. "\x1B[201~")
    else
      view:input(system.get_clipboard())
    end
  end,
  ["terminal:page-up"] = function(view) view:input("\x1B[5~") end,
  ["terminal:page-down"] = function(view) view:input("\x1B[6~") end,
  ["terminal:up"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOA" or "\x1B[A") end,
  ["terminal:down"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOB" or "\x1B[B") end,
  ["terminal:left"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOD" or "\x1B[D") end,
  ["terminal:right"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOC" or "\x1B[C") end,
  ["terminal:jump-up"] = function(view) view:input("\x1B[1;5A") end,
  ["terminal:jump-down"] = function(view) view:input("\x1B[1;5B") end,
  ["terminal:jump-right"] = function(view) view:input("\x1B[1;5C") end,
  ["terminal:jump-left"] = function(view) view:input("\x1B[1;5D") end,
  ["terminal:home"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOH" or "\x1B[H") end,
  ["terminal:end"] = function(view) view:input(view.terminal:cursor_keys_mode() == "application" and "\x1BOF" or "\x1B[F") end,
  -- Esc and return, as xterm's alt+return: a new line in Claude Code's prompt and the
  -- like, without running it; nothing at a bash prompt
  ["terminal:meta-return"] = function(view) view:input("\x1B" .. view.options.newline) end,
  ["terminal:f1"]  = function(view) view:input("\x1BOP") end,
  ["terminal:f2"]  = function(view) view:input("\x1BOQ") end,
  ["terminal:f3"]  = function(view) view:input("\x1BOR") end,
  ["terminal:f4"]  = function(view) view:input("\x1BOS") end,
  ["terminal:f5"]  = function(view) view:input("\x1B[15~") end,
  ["terminal:f6"]  = function(view) view:input("\x1B[17~") end,
  ["terminal:f7"]  = function(view) view:input("\x1B[18~") end,
  ["terminal:f8"]  = function(view) view:input("\x1B[19~") end,
  ["terminal:f9"]  = function(view) view:input("\x1B[20~") end,
  ["terminal:f10"]  = function(view) view:input("\x1B[21~") end,
  ["terminal:f11"]  = function(view) view:input("\x1B[23~") end,
  ["terminal:f12"]  = function(view) view:input("\x1B[24~") end,
  ["terminal:escape"]  = function(view) view:input("\x1B") end,
  ["terminal:start"] = function(view) view:input("\x13") end,
  ["terminal:stop"] = function(view) view:input("\x11") end,
  ["terminal:cancel"] = function(view) view:input("\x18") end,
  ["terminal:start-of-heading"] = function(view) view:input("\x01") end,
  ["terminal:enquiry"] = function(view) view:input("\x05") end,
  ["terminal:acknowledge"] = function(view) view:input("\x06") end,
  ["terminal:bell"] = function(view) view:input("\x07") end,
  ["terminal:vertical-tab"] = function(view) view:input("\x0B") end,
  ["terminal:redraw"] = function(view) view:input("\x0C") end,
  ["terminal:carriage-feed"] = function(view) view:input("\x0D") end,
  ["terminal:shift-in"] = function(view) view:input("\x0F") end,
  ["terminal:history"] = function(view) view:input("\x12") end,
  ["terminal:transpose"] = function(view) view:input("\x14") end,
  ["terminal:negative-acknowledge"] = function(view) view:input("\x15") end,
  ["terminal:synchronous-idel"] = function(view) view:input("\x16") end,
  ["terminal:end-of-transmission-block"] = function(view) view:input("\x17") end,
  ["terminal:end-of-medium"] = function(view) view:input("\x19") end,
  ["terminal:file-separator"] = function(view) view:input("\x1C") end,
  ["terminal:group-separator"] = function(view) view:input("\x1D") end,
  ["terminal:record-separator"] = function(view) view:input("\x1E") end,
  ["terminal:unit-separator"] = function(view) view:input("\x1F") end,
  ["terminal:back-tab"] = function(view) view:input("\x1B[Z") end,
});
-- ctrl+b, ctrl+p and ctrl+n are sent to full-screen programs (tmux's prefix, vim's
-- completion, less's paging), but at the shell prompt they're the editor's (tree
-- view, find file, new document): there the shell's ^B, ^P, ^N are ←, ↑, ↓.
command.add(function(...)
  local ok, view = input_predicate(...)
  return ok and view.terminal:alternate_screen(), view, ...
end, {
  ["terminal:start-of-text"] = function(view) view:input("\x02") end,
  ["terminal:shift-out"] = function(view) view:input("\x0E") end,
  ["terminal:data-line-escape"] = function(view) view:input("\x10") end,
})
if system.get_primary_selection then -- check for master vs. 2.1.7
  command.add(input_predicate, {
    ["terminal:primary-paste"] = function(view)
      if view.terminal:paste_mode() == "bracketed" then
        view:input("\x1B[200~" .. system.get_primary_selection() .. "\x1B[201~")
      else
        view:input(system.get_primary_selection())
      end
    end
  })
end

command.add(function()
  return core.active_view and core.active_view:extends(TerminalView) and core.active_view.selection and #core.active_view.selection == 4
end, {
  ["terminal:copy"] = function()
    local selection = core.active_view:sorted_selection()
    system.set_clipboard(core.active_view:get_text(selection[2], selection[1], selection[4], selection[3]))
  end
})

command.add(function(x, y)
  local view = core.active_view
  if not (x and y and view:extends(TerminalView)) then return false end
  local link = view:link_at_point(x, y)
  return link ~= nil, view, link
end, {
  ["terminal:open-link-at-mouse"] = function(view, link) view:open_link(link) end,
})
command.hidden["terminal:open-link-at-mouse"] = true

-- The panel's terminal (core.terminal_view): a tab in the bottom panel
-- (core.panel) that terminal:swap-focus, terminal:focus and terminal:execute go
-- to; made when first shown.
local function show_panel_terminal()
  core.terminal_view = core.terminal_view or TerminalView()
  panel.show(core.terminal_view)
end

-- a new terminal tab, in the split with the focus: the panel's while it has it (also
-- in what's attached to its node: a search pane), or in_panel; else the editor's.
-- An empty panel shown (ctrl+j, which leaves the focus) gets it too: it lists alt+t.
local function open_tab(options, in_panel)
  local tv = TerminalView(options)
  local node = core.root_view:get_active_node()
  local region = panel.get_region()
  if in_panel == nil and region and region:is_empty() then in_panel = true end
  if in_panel or (in_panel == nil and node.is_panel) then
    panel.show(tv)
  else
    core.root_view:get_active_node_default():add_view(tv)
  end
end

command.add(nil, {
  -- focuses the panel's terminal, showing it; from it, goes back
  ["terminal:swap-focus"] = function()
    if core.active_view == core.terminal_view and core.last_active_view then
      core.set_active_view(core.last_active_view)
    else
      show_panel_terminal()
    end
  end,
  ["terminal:execute"] = function(text)
    local execute = function(text)
      local target_view = core.active_view:is(TerminalView) and core.active_view
      if not target_view then
        show_panel_terminal()
        target_view = core.terminal_view
      end
      target_view:input(text .. target_view.options.newline)
    end
    if not text then
      core.command_view:enter("Execute Command", { submit = execute })
    else
      execute(text)
    end
  end,
  -- a new terminal tab with the default profile
  ["terminal:open-tab"] = function() open_tab() end,
  -- a new terminal tab with a profile picked from config.plugins.terminal.profiles
  ["terminal:open-tab-with-profile"] = function()
    -- the command view's node is the editor's, not the panel's: pick where first
    local node = core.root_view:get_active_node()
    local in_panel = node.is_panel or nil
    local default = default_profile()
    core.command_view:enter("Open Terminal", {
      submit = function(text, item)
        if item then open_tab({ profile = item.profile }, in_panel) end
      end,
      suggest = function(text)
        local items = {}
        for _, profile in ipairs(config.plugins.terminal.profiles or {}) do
          local score = system.fuzzy_match(profile.name, text)
          if score then
            local is_default = profile == default
            table.insert(items, {
              text = is_default and profile.name .. " (default)" or profile.name,
              info = profile.shell, profile = profile.name, score = score,
              order = is_default and -1 or #items,
            })
          end
        end
        -- the default, then the configured order, until something is typed
        table.sort(items, function(a, b)
          if a.score ~= b.score and text ~= "" then return a.score > b.score end
          return a.order < b.order
        end)
        return items
      end
    })
  end,
})

-- in the tab menu, for terminal tabs (not the build plugin's and other views
-- extending TerminalView): Rename, and Duplicate, a new shell with the same profile
-- in the directory this one is in, as the tab after it
local function is_terminal_tab(_, view) return getmetatable(view) == TerminalView end
table.insert(RootView.tab_menu_items, ContextMenu.DIVIDER)
table.insert(RootView.tab_menu_items, {
  text = "Rename...", show = is_terminal_tab,
  command = function(_, view)
    core.command_view:enter("Rename Terminal", {
      text = view:get_name(), select_text = true,
      placeholder = "empty: the program's title",
      submit = function(text) view.custom_name = text ~= "" and text or nil end,
    })
  end,
})
table.insert(RootView.tab_menu_items, {
  text = "Duplicate", show = is_terminal_tab,
  command = function(node, view)
    local cwd = view:get_cwd()
    local info = cwd and system.get_file_info(cwd)
    local tv = TerminalView({
      profile = view.options.profile,
      environment = info and info.type == "dir" and { PWD = cwd } or nil,
    })
    node:add_view(tv, node:get_view_idx(view) + 1)
  end,
})

-- the terminal's own context menu (right-click in it), in the editor's
if config.plugins.contextmenu ~= false then
  local ok, contextmenu = pcall(require, "plugins.contextmenu")
  if ok and contextmenu then
    contextmenu:register(function()
      return core.active_view:extends(TerminalView) and core.active_view.terminal ~= nil
    end, function(x, y)
      -- first, a link's (openurl's rows: Open, Copy...)
      local view, openurl = core.active_view, get_openurl()
      local link = openurl and x and y and view:link_at_point(x, y)
      local rows = link and link.link and openurl.menu_items(link.link, link.dir) or {}
      -- Copy only with a selection, Paste only while the program takes input
      for _, row in ipairs({
        { text = "Copy", command = "terminal:copy" },
        { text = "Paste", command = "terminal:paste" },
        ContextMenu.DIVIDER,
        { text = "Find", command = "terminal:find" },
        { text = "Clear", command = "terminal:clear" },
      }) do
        if row == ContextMenu.DIVIDER then
          if #rows > 0 and rows[#rows] ~= row then table.insert(rows, row) end
        elseif command.is_valid(row.command) then
          row.info = keymap.get_binding(row.command)
          table.insert(rows, row)
        end
      end
      return rows
    end)
  end
end

-- "Terminal Here" in the treeview's context menu for folders: a terminal tab
-- starting in that folder (PWD is also the directory the shell starts in)
local treeview = config.plugins.treeview ~= false and require "plugins.treeview"
if treeview then
  local function hovered_dir()
    local item = treeview.hovered_item
    if core.active_view == treeview and item and item.type == "dir" then return true, item end
  end
  treeview.contextmenu:register(hovered_dir, {
    { text = "Terminal Here", command = "treeview:terminal-here" }
  })
  command.add(hovered_dir, {
    ["treeview:terminal-here"] = function(item)
      local tv = TerminalView({ environment = { PWD = item.abs_filename } })
      core.root_view:get_active_node_default():add_view(tv)
      core.set_active_view(tv)
    end
  })
end

command.add(function() return core.terminal_view and core.active_view ~= core.terminal_view end, {
  ["terminal:focus"] = function()
    show_panel_terminal()
  end
})

core.status_view:add_item({
  predicate = function()
    return core.active_view:is(TerminalView) and core.active_view.terminal
  end,
  name = "terminal:info",
  alignment = StatusView.Item.RIGHT,
  get_item = function()
    local dv = core.active_view
    local x, y = dv.terminal:size()
    return { style.text, style.font, x .. "x" .. y }
  end
})

-- add in the terminal metacommands not related to actually sending things to the temrinal first
keymap.add({
  ["ctrl+1lclick"] = "terminal:open-link-at-mouse",
  ["alt+t"] = "terminal:open-tab",
  ["shift+alt+t"] = "terminal:open-tab-with-profile",
})
local keys = {
  ["return"] = "terminal:return",
  ["ctrl+return"] = "terminal:return",
  ["shift+return"] = "terminal:meta-return",
  ["alt+return"] = "terminal:meta-return",
  ["keypad enter"] = "terminal:return",
  ["ctrl+keypad enter"] = "terminal:return",
  ["shift+keypad enter"] = "terminal:return",
  ["enter"] = "terminal:enter",
  ["backspace"] = "terminal:backspace",
  ["shift+backspace"] = "terminal:backspace",
  ["delete"] = "terminal:delete",
  ["ctrl+backspace"] = "terminal:ctrl-backspace",
  ["alt+backspace"] = "terminal:alt-backspace",
  ["ctrl+shift+c"] = "terminal:copy",
  ["ctrl+shift+v"] = "terminal:paste",
  ["mclick"] = "terminal:primary-paste",
  ["wheel"] = "terminal:scroll",
  ["tab"] = "terminal:tab",
  ["shift+tab"] = "terminal:back-tab",
  ["insert"] = "terminal:insert",
  ["pageup"] = "terminal:page-up",
  ["pagedown"] = "terminal:page-down",
  ["shift+pageup"] = "terminal:scroll-up",
  ["shift+pagedown"] = "terminal:scroll-down",
  ["shift+end"] = "terminal:scroll-to-end",
  ["shift+home"] = "terminal:scroll-to-top",
  ["up"] = "terminal:up",
  ["down"] = "terminal:down",
  ["left"] = "terminal:left",
  ["right"] = "terminal:right",
  ["ctrl+up"] = "terminal:jump-up",
  ["ctrl+down"] = "terminal:jump-down",
  ["ctrl+left"] = "terminal:jump-left",
  ["ctrl+right"] = "terminal:jump-right",
  ["alt+left"] = "terminal:jump-left",
  ["alt+right"] = "terminal:jump-right",
  ["home"] = "terminal:home",
  ["end"] = "terminal:end",
  ["f1"] = "terminal:f1",
  ["f2"] = "terminal:f2",
  ["f3"] = "terminal:f3",
  ["f4"] = "terminal:f4",
  ["f5"] = "terminal:f5",
  ["f6"] = "terminal:f6",
  ["f7"] = "terminal:f7",
  ["f8"] = "terminal:f8",
  ["f9"] = "terminal:f9",
  ["f10"] = "terminal:f10",
  ["f11"] = "terminal:f11",
  ["f12"] = "terminal:f12",
  ["escape"] = "terminal:escape",
  ["ctrl+a"] = "terminal:start-of-heading",
  ["ctrl+b"] = "terminal:start-of-text",
  ["ctrl+c"] = "terminal:break",
  ["ctrl+d"] = "terminal:eof",
  ["ctrl+e"] = "terminal:enquiry",
  -- not ^F: the shell's forward-char, as right is
  ["ctrl+f"] = "terminal:find",
  ["ctrl+g"] = "terminal:bell",
  ["ctrl+h"] = "terminal:backspace",
  ["ctrl+i"] = "terminal:tab",
  ["ctrl+k"] = "terminal:vertical-tab",
  ["ctrl+l"] = "terminal:redraw",
  ["ctrl+m"] = "terminal:carriage-feed",
  ["ctrl+n"] = "terminal:shift-out",
  ["ctrl+o"] = "terminal:shift-in",
  ["ctrl+p"] = "terminal:data-line-escape",
  ["ctrl+q"] = "terminal:stop",
  ["ctrl+r"] = "terminal:history",
  ["ctrl+s"] = "terminal:start",
  ["ctrl+t"] = "terminal:transpose",
  ["ctrl+u"] = "terminal:negative-acknowledge",
  ["ctrl+v"] = "terminal:synchronous-idel",
  ["ctrl+w"] = "terminal:end-of-transmission-block",
  ["ctrl+x"] = "terminal:cancel",
  ["ctrl+y"] = "terminal:end-of-medium",
  ["ctrl+z"] = "terminal:suspend",
  ["ctrl+["] = "terminal:escape",
  ["ctrl+\\"] = "terminal:file-separator",
  ["ctrl+]"] = "terminal:group-separator",
  -- ^^ (vim's alternate file) and ^_ (undo in bash and emacs) where xterm sends them
  ["ctrl+6"] = "terminal:record-separator",
  ["ctrl+/"] = "terminal:unit-separator",
  ["ctrl+shift+-"] = "terminal:unit-separator",
}
local non_omitted_keys = {}
for k,v in pairs(keys) do if config.plugins.terminal.omit_escapes == nil or not k:find(config.plugins.terminal.omit_escapes) then non_omitted_keys[k] = v end end
keymap.add(non_omitted_keys)

-- alt+<key> sends Esc and the key, as Meta (bash: alt+b/f back/forward a word, alt+d
-- delete one, alt+. the last argument), unless another command bound to it
-- applies in a terminal (alt+t, alt+i/j/k/l between splits, alt+p tab list);
-- editor commands only for documents (the lsp plugin's) don't stop it
local meta_keys = {}
for c in ("abcdefghijklmnopqrstuvwxyz.,"):gmatch(".") do
  local stroke, name = "alt+" .. c, "terminal:meta-" .. c
  command.add(function(...)
    local ok, view = input_predicate(...)
    if not ok then return false end
    for _, cmd in ipairs(keymap.map[stroke] or {}) do
      local other = cmd ~= name and type(cmd) == "string" and command.map[cmd]
      if other and other.predicate() then return false end
    end
    return true, view, ...
  end, {
    [name] = function(view) view:input("\x1B" .. c) end
  })
  meta_keys[stroke] = name
end
keymap.add(meta_keys)

-- Other keys, as xterm sends them: those no command takes in a terminal (shift, alt and
-- ctrl with the cursor and editing keys, the function keys, alt+shift+<letter>,
-- ctrl+space...), and with all_keys those the editor's commands would take.

-- xterm's modifier parameter: 1 + shift 1, alt 2, ctrl 4
local function modifier(mods) return 1 + (mods.shift and 1 or 0) + (mods.alt and 2 or 0) + (mods.ctrl and 4 or 0) end
-- final characters of the keys sent as CSI 1;<mod> <final> (SS3 <final> unmodified)
local CURSOR_FINALS = { up = "A", down = "B", right = "C", left = "D", home = "H", ["end"] = "F",
  f1 = "P", f2 = "Q", f3 = "R", f4 = "S" }
-- numbers of the keys sent as CSI <n>;<mod> ~
local TILDE_NUMBERS = { insert = 2, delete = 3, pageup = 5, pagedown = 6, f5 = 15, f6 = 17,
  f7 = 18, f8 = 19, f9 = 20, f10 = 21, f11 = 23, f12 = 24 }
-- ctrl with a digit or symbol, as xterm sends it
local CTRL_SYMBOLS = { ["2"] = "\0", ["@"] = "\0", ["3"] = "\x1B", ["["] = "\x1B", ["4"] = "\x1C",
  ["\\"] = "\x1C", ["5"] = "\x1D", ["]"] = "\x1D", ["6"] = "\x1E", ["7"] = "\x1F", ["/"] = "\x1F",
  ["-"] = "\x1F", ["8"] = "\x7F" }

---What a terminal sends for key `key` (as keypressed events name it) with the modifiers
---`mods` ({ ctrl, alt, shift }), as xterm does; nil if it has nothing for it (or the
---key types text, which comes as text input).
---@param view table the terminal view (its cursor keys mode, backspace and newline)
---@return string?
local function key_sequence(view, key, mods)
  local m = modifier(mods)
  if CURSOR_FINALS[key] then
    if m > 1 then return "\x1B[1;" .. m .. CURSOR_FINALS[key] end
    local ss3 = key:find("^f") or view.terminal:cursor_keys_mode() == "application"
    return (ss3 and "\x1BO" or "\x1B[") .. CURSOR_FINALS[key]
  elseif TILDE_NUMBERS[key] then
    return "\x1B[" .. TILDE_NUMBERS[key] .. (m > 1 and (";" .. m) or "") .. "~"
  end
  local base
  if key == "return" or key == "keypad enter" then base = view.options.newline
  elseif key == "backspace" then base = mods.ctrl and "\b" or view.options.backspace
  elseif key == "escape" and not mods.ctrl then base = "\x1B"
  elseif key == "tab" and not mods.ctrl then
    if mods.shift then return mods.alt and "\x1B\x1B[Z" or "\x1B[Z" end
    base = "\t"
  elseif key == "space" then base = mods.ctrl and "\0" or (not mods.shift and " ")
  elseif #key == 1 then
    if mods.ctrl then
      -- ctrl+shift+<letter> is the editor's (no terminal tells it from ctrl+<letter>)
      if key:find("^%a$") and not mods.shift then base = string.char(key:byte() - 96)
      elseif not mods.shift then base = CTRL_SYMBOLS[key] end
    elseif mods.alt and key ~= "[" then -- (Esc [ starts a control sequence)
      if key:find("^%a$") then base = mods.shift and key:upper() or key
      elseif not mods.shift then base = key end -- (shifted symbols depend on the layout)
    end
  end
  if not base then return nil end
  -- text comes as text input; alt adds Esc before
  if not mods.alt and not mods.ctrl and #base == 1 and base:find("^[%g ]$") then return nil end
  return (mods.alt and "\x1B" or "") .. base
end

-- a stroke with its modifiers in the keymap's order (ctrl, shift, alt)
local function stroke_of(key, mods)
  return (mods.ctrl and "ctrl+" or "") .. (mods.shift and "shift+" or "") .. (mods.alt and "alt+" or "") .. key
end

-- the key pressed in a terminal taking input: the view, the modifiers and the stroke
local function terminal_stroke(k)
  local view = core.active_view
  if keymap.is_modifier(k) or not view:extends(TerminalView) or not view:accepts_input() then return end
  local mods = { ctrl = keymap.modkeys.ctrl, alt = keymap.modkeys.alt, shift = keymap.modkeys.shift }
  return view, mods, stroke_of(k, mods)
end

-- whether `stroke` is one of config.plugins.terminal.editor_keys
local function is_editor_key(stroke)
  for _, s in ipairs(config.plugins.terminal.editor_keys or {}) do
    local mods = {}
    local key = s:lower():gsub("(%a+)%+", function(m) mods[m] = true return "" end)
    if stroke_of(key, mods) == stroke then return true end
  end
  return false
end

local keymap_on_key_pressed = keymap.on_key_pressed
function keymap.on_key_pressed(k, ...)
  local view, mods, stroke = terminal_stroke(k)
  if not view then return keymap_on_key_pressed(k, ...) end
  local conf = config.plugins.terminal
  if conf.all_keys then
    -- before the editor's commands: unless the terminal's own takes it (or the key is
    -- the editor's still)
    local cmd = keymap.get_command(stroke)
    local own = type(cmd) == "string" and cmd:find("^terminal:")
    local sequence = not own and not is_editor_key(stroke) and key_sequence(view, k, mods)
    if sequence then view:input(sequence) return true end
  end
  if keymap_on_key_pressed(k, ...) then return true end
  local sequence = key_sequence(view, k, mods)
  if sequence then view:input(sequence) return true end
  return false
end

if config.plugins.terminal.inversion_key then
  local settings = {}
  local commands = {}
  for i = string.byte('a'), string.byte('z') do
    local keymaps = {}
    for i,v in ipairs(keymap.map["ctrl+" .. string.char(i)] or {}) do
      if type(v) == 'string' and not v:find("terminal") then
        table.insert(keymaps, "terminal:" .. v)
        commands["terminal:" .. v] = function(...) command.perform(v, ...) end
      end
    end
    if #keymaps > 0 and not keymap.map["ctrl+" .. config.plugins.terminal.inversion_key .. "+" .. string.char(i)] then
      settings["ctrl+" .. config.plugins.terminal.inversion_key .. "+" .. string.char(i)] = keymaps
    end
  end
  command.add(active_terminal_predicate, commands)
  keymap.add(settings)
end

-- Most terminal: commands only exist for key bindings: sending a key (terminal:f5,
-- terminal:start-of-heading for ctrl+a, ...) or running an editor command from
-- ctrl+shift+<key> (terminal:doc:save, ...). Hide all but these from Do Command and
-- menus.
local listed = {
  "swap-focus", "open-tab", "open-tab-with-profile", "focus", "execute", "close-tab",
  "copy", "paste", "clear", "scroll-up", "scroll-down", "scroll-to-top", "scroll-to-end",
}
for i, name in ipairs(listed) do listed["terminal:" .. name] = true end
for name in pairs(command.map) do
  if name:find("^terminal:") and not listed[name] then command.hidden[name] = true end
end

-- the workspace plugin saves a view whose class is a module, and recreates it by
-- calling that module: so terminal tabs reopen (as new shells) with the project
package.loaded["plugins.terminal.view"] = TerminalView

return {
  class = TerminalView,
  -- for menus: a new terminal tab (options as TerminalView's), and the profile
  -- terminals open with when none is given (nil: none applies)
  open_tab = open_tab,
  default_profile = default_profile,
}


