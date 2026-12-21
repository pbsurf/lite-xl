#include <stdio.h>
#include <stdlib.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>
#include "api/api.h"
#include "renwindow.h"
#include "rencache.h"
#include "renderer.h"

#include <signal.h>
#include <locale.h>

#ifdef _WIN32
  #include <direct.h>
#else
  #include <unistd.h>
#endif
#ifdef _WIN32
  #include <windows.h>
#elif defined(__linux__)
  #include <unistd.h>
#elif defined(SDL_PLATFORM_APPLE)
  #include <mach-o/dyld.h>
#elif defined(__FreeBSD__)
  #include <sys/sysctl.h>
#endif


static SDL_Window *window;

static void get_exe_filename(char *buf, int sz) {
#if _WIN32
  int len;
  wchar_t *buf_w = SDL_malloc(sizeof(wchar_t) * sz);
  if (buf_w) {
    len = GetModuleFileNameW(NULL, buf_w, sz - 1);
    buf_w[len] = L'\0';
    // if the conversion failed we'll empty the string
    if (!WideCharToMultiByte(CP_UTF8, 0, buf_w, -1, buf, sz, NULL, NULL))
      buf[0] = '\0';
    SDL_free(buf_w);
  } else {
    buf[0] = '\0';
  }
#elif __linux__
  char path[] = "/proc/self/exe";
  ssize_t len = readlink(path, buf, sz - 1);
  if (len > 0)
    buf[len] = '\0';
#elif SDL_PLATFORM_APPLE
  /* use realpath to resolve a symlink if the process was launched from one.
  ** This happens when Homebrew installs a cack and creates a symlink in
  ** /usr/loca/bin for launching the executable from the command line. */
  unsigned size = sz;
  char exepath[size];
  _NSGetExecutablePath(exepath, &size);
  realpath(exepath, buf);
#elif __FreeBSD__
  size_t len = sz;
  const int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1 };
  sysctl(mib, 4, buf, &len, NULL, 0);
#else
  *buf = 0;
#endif
}


static void init_window_icon(void) {
#if !defined(_WIN32) && !defined(__APPLE__)
  #include "../resources/icons/icon.inl"
  (void) icon_rgba_len; /* unused */
  SDL_PixelFormat format = SDL_GetPixelFormatForMasks(32, 0x000000ff, 0x0000ff00, 0x00ff0000, 0xff000000);
  SDL_Surface *surf = SDL_CreateSurfaceFrom(64, 64, format, icon_rgba, 64 * 4);
  SDL_SetWindowIcon(window, surf);
  SDL_DestroySurface(surf);
#endif
}

#ifdef _WIN32
#define LITE_OS_HOME "USERPROFILE"
#define LITE_PATHSEP_PATTERN "\\\\"
#define LITE_NONPATHSEP_PATTERN "[^\\\\]+"
#else
#define LITE_OS_HOME "HOME"
#define LITE_PATHSEP_PATTERN "/"
#define LITE_NONPATHSEP_PATTERN "[^/]+"
#endif

#ifdef SDL_PLATFORM_APPLE
void enable_momentum_scroll();
void macos_reset_native_menu(void);
#ifdef MACOS_USE_BUNDLE
void set_macos_bundle_resources(lua_State *L);
#endif
#endif

#ifndef LITE_ARCH_TUPLE
  // https://learn.microsoft.com/en-us/cpp/preprocessor/predefined-macros?view=msvc-140
  #if defined(__x86_64__) || defined(_M_AMD64) || defined(__MINGW64__)
    #define ARCH_PROCESSOR "x86_64"
  #elif defined(__i386__) || defined(_M_IX86) || defined(__MINGW32__)
    #define ARCH_PROCESSOR "x86"
  #elif defined(__aarch64__) || defined(_M_ARM64) || defined (_M_ARM64EC)
    #define ARCH_PROCESSOR "aarch64"
  #elif defined(__arm__) || defined(_M_ARM)
    #define ARCH_PROCESSOR "arm"
  #endif

  #if _WIN32
    #define ARCH_PLATFORM "windows"
  #elif __linux__
    #define ARCH_PLATFORM "linux"
  #elif __FreeBSD__
    #define ARCH_PLATFORM "freebsd"
  #elif SDL_PLATFORM_APPLE
    #define ARCH_PLATFORM "darwin"
  #endif

  #if !defined(ARCH_PROCESSOR) || !defined(ARCH_PLATFORM)
    #error "Please define -DLITE_ARCH_TUPLE."
  #endif

  #define LITE_ARCH_TUPLE ARCH_PROCESSOR "-" ARCH_PLATFORM
#endif

#ifdef LITE_BUILTIN_LPM
#include <string.h>
#include <sys/stat.h>
#ifdef _WIN32
  #include <io.h>
  #define LPM_PATHSEP "\\"
#else
  #define LPM_PATHSEP "/"
#endif

int lpm_main(int argc, char* argv[], const char* lua_path, void (*setup)(lua_State* L));
int luaopen_process(lua_State *L);

static int lpm_is_dir(const char *path) {
#ifdef _WIN32
  wchar_t wpath[2048];
  if (!MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, 2048))
    return 0;
  DWORD attributes = GetFileAttributesW(wpath);
  return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY);
#else
  struct stat s;
  return stat(path, &s) == 0 && S_ISDIR(s.st_mode);
#endif
}

static char lpm_datadir[2048], lpm_exefile[2048], lpm_userdir[2048];

// Before lpm.lua runs: the process API, and tools.lua, which provides what lpm.c leaves out
// here (git, networking and archives) with the system's git, curl and tar.
static void lpm_setup(lua_State* L) {
  luaL_requiref(L, "process", luaopen_process, 1);
  lua_pop(L, 1);
  char path[2100];
  snprintf(path, sizeof(path), "%s" LPM_PATHSEP "lpm" LPM_PATHSEP "tools.lua", lpm_datadir);
  if (luaL_loadfile(L, path)) {
    fprintf(stderr, "lpm: %s\n", lua_tostring(L, -1));
    exit(1);
  }
  lua_pushstring(L, lpm_datadir);
  lua_pushstring(L, lpm_exefile);
  if (lpm_userdir[0])
    lua_pushstring(L, lpm_userdir);
  else
    lua_pushnil(L);
  if (lua_pcall(L, 3, 0, 0)) {
    fprintf(stderr, "lpm: %s\n", lua_tostring(L, -1));
    exit(1);
  }
}

// `lite-xl lpm ...`: lite-xl's plugin manager, for this lite-xl (its data directory and
// executable, and EXEDIR/user as the user dir when there's one, as for lite-xl).
static int run_lpm(int argc, char **argv) {
#ifdef _WIN32
  // a GUI program has no console: output to the one it was started from, unless redirected
  if ((_fileno(stdout) < 0 || _fileno(stderr) < 0) && AttachConsole(ATTACH_PARENT_PROCESS)) {
    if (_fileno(stdout) < 0 && freopen("CONOUT$", "w", stdout))
      SetStdHandle(STD_OUTPUT_HANDLE, (HANDLE)_get_osfhandle(_fileno(stdout)));
    if (_fileno(stderr) < 0 && freopen("CONOUT$", "w", stderr))
      SetStdHandle(STD_ERROR_HANDLE, (HANDLE)_get_osfhandle(_fileno(stderr)));
    if (_fileno(stdin) < 0 && freopen("CONIN$", "r", stdin))
      SetStdHandle(STD_INPUT_HANDLE, (HANDLE)_get_osfhandle(_fileno(stdin)));
  }
#endif
  get_exe_filename(lpm_exefile, sizeof(lpm_exefile));
  if (!*lpm_exefile) {
    fprintf(stderr, "lpm: can't find lite-xl's executable\n");
    return 1;
  }
  // as start.lua finds the data directory: <prefix>/share/lite-xl for <prefix>/bin/lite-xl,
  // else data beside the executable
  char exedir[2048];
  snprintf(exedir, sizeof(exedir), "%s", lpm_exefile);
  char *sep = strrchr(exedir, LPM_PATHSEP[0]);
  if (sep) *sep = 0;
  size_t length = strlen(exedir);
  if (length > 4 && strcmp(&exedir[length - 4], LPM_PATHSEP "bin") == 0)
    snprintf(lpm_datadir, sizeof(lpm_datadir), "%.*s" LPM_PATHSEP "share" LPM_PATHSEP "lite-xl", (int)(length - 4), exedir);
  else
    snprintf(lpm_datadir, sizeof(lpm_datadir), "%s" LPM_PATHSEP "data", exedir);
  snprintf(lpm_userdir, sizeof(lpm_userdir), "%s" LPM_PATHSEP "user", exedir);
  if (!lpm_is_dir(lpm_userdir))
    lpm_userdir[0] = 0;
  char lua_path[2100];
  snprintf(lua_path, sizeof(lua_path), "%s" LPM_PATHSEP "lpm" LPM_PATHSEP "lpm.lua", lpm_datadir);
  fflush(stdout);
  int status = lpm_main(argc, argv, lua_path, lpm_setup);
  fflush(stdout);
  fflush(stderr);
  return status;
}
#endif

int main(int argc, char **argv) {
#ifdef LITE_BUILTIN_LPM
  if (argc >= 2 && strcmp(argv[1], "lpm") == 0)
    return run_lpm(argc - 1, argv + 1);
#endif
#ifndef _WIN32
  signal(SIGPIPE, SIG_IGN);
  // Only the character type, from the environment: Xlib converts the window
  // title to UTF8_STRING for _NET_WM_NAME only in a UTF-8 locale, so in the C
  // locale a title with non-ASCII characters never reached the taskbar.
  // (LC_NUMERIC stays C: Lua's number formatting depends on it.)
  setlocale(LC_CTYPE, "");
#endif

  // The identifier is X11's WM_CLASS class, which taskbars show as the group
  // name, and Wayland's app_id: a readable name, matching StartupWMClass in
  // resources/linux/org.lite_xl.lite_xl.desktop.
  SDL_SetAppMetadata("Lite XL", LITE_PROJECT_VERSION_STR, "LiteXL");

  if (!SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS)) {
    fprintf(stderr, "Error initializing SDL: %s", SDL_GetError());
    exit(1);
  }
  SDL_EnableScreenSaver();
  SDL_SetEventEnabled(SDL_EVENT_DROP_FILE, true);
  atexit(SDL_Quit);

  SDL_SetHint(SDL_HINT_VIDEO_X11_NET_WM_BYPASS_COMPOSITOR, "0");
  SDL_SetHint(SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "1");
  SDL_SetHint(SDL_HINT_IME_IMPLEMENTED_UI, "1");
#ifndef __APPLE__
  /* macOS presents the CPU-drawn surface through a texture; SDL's software renderer
  ** gives an intermittently black window there, so let SDL pick Metal. */
  SDL_SetHint(SDL_HINT_RENDER_DRIVER, "software");
#endif
  /* Present the window surface natively (XShm on X11) rather than through a GPU
  ** renderer. SDL3's default loads the GL driver (Mesa + LLVM) and keeps
  ** window-sized textures and back buffers: ~150 MB more RSS and GPU memory for a
  ** large window, for no gain since we draw in software anyway. On some drivers
  ** (vmwgfx offscreen) it also leaks a GPU buffer per frame. The environment
  ** variable still overrides this. */
  SDL_SetHint(SDL_HINT_FRAMEBUFFER_ACCELERATION, "0");
  SDL_SetHint(SDL_HINT_IME_IMPLEMENTED_UI, "composition");
  /* This hint tells SDL to respect borderless window as a normal window.
  ** For example, the window will sit right on top of the taskbar instead
  ** of obscuring it. */
  SDL_SetHint("SDL_BORDERLESS_WINDOWED_STYLE", "1");
  /* This hint tells SDL to allow the user to resize a borderless windoow.
  ** It also enables aero-snap on Windows apparently. */
  SDL_SetHint("SDL_BORDERLESS_RESIZABLE_STYLE", "1");
  SDL_SetHint(SDL_HINT_MOUSE_DOUBLE_CLICK_RADIUS, "4");
  /* Touches come only as touch events, which core turns into taps and scrolling,
  ** not also as mouse events (a drag would select text). */
  SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0");

  const SDL_DisplayMode* dm = SDL_GetCurrentDisplayMode(SDL_GetPrimaryDisplay());
  window = SDL_CreateWindow(
    "", (dm ? dm->w : 2) * 0.8, (dm ? dm->h : 2) * 0.8,
    SDL_WINDOW_RESIZABLE | SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_HIDDEN);
  if (!window) {
    fprintf(stderr, "Error creating lite-xl window: %s", SDL_GetError());
    exit(1);
  }
  init_window_icon();

  if (ren_init(window) != 0) {
    fprintf(stderr, "Error initializing renderer: %s\n", SDL_GetError());
    exit(1);
  }

  /* The working directory at startup, restored before a restart: core changes directory
  ** to the project, and the restarted start.lua and core.init resolve the command line's
  ** relative paths again (--userdir, --run, the project and files). */
#ifdef _WIN32
  wchar_t *startup_cwd = _wgetcwd(NULL, 0);
#else
  char *startup_cwd = getcwd(NULL, 0);
#endif

  lua_State *L;
init_lua:
  L = luaL_newstate();
  luaL_openlibs(L);
  api_load_libs(L);


  lua_newtable(L);
  for (int i = 0; i < argc; i++) {
    lua_pushstring(L, argv[i]);
    lua_rawseti(L, -2, i + 1);
  }
  lua_setglobal(L, "ARGS");

  // hack to keep backwards compatibility with other PLATFORM enums
  const char *platform = SDL_GetPlatform();
  lua_pushstring(L, SDL_strcmp(platform, "macOS") == 0 ? "Mac OS X" : platform);
  lua_setglobal(L, "PLATFORM");

  lua_pushstring(L, LITE_ARCH_TUPLE);
  lua_setglobal(L, "ARCH");

  // whether `lite-xl lpm ...` runs lpm (else it would start the editor)
#ifdef LITE_BUILTIN_LPM
  lua_pushboolean(L, 1);
#else
  lua_pushboolean(L, 0);
#endif
  lua_setglobal(L, "BUILTIN_LPM");

#ifndef SDL_PLATFORM_APPLE
  /* The default SCALE (start.lua: unless set in the environment) is the desktop's
  ** scale setting for the window's display, read once at startup, before any font is
  ** loaded: Windows' display scale (the manifest makes us DPI aware, so Windows doesn't
  ** scale the window up), on Linux X11's Xft.dpi / 96 or Wayland's output scale. Not the
  ** physical DPI, as the detection upstream removed (316fbbe7) used, which was often
  ** far off. Not on macOS, where the window is in points and HiDPI is the pixel density. */
  SDL_DisplayID display = SDL_GetDisplayForWindow(window);
  float content_scale = SDL_GetDisplayContentScale(display ? display : SDL_GetPrimaryDisplay());
  if (content_scale > 0) {
    lua_pushnumber(L, content_scale);
    lua_setglobal(L, "SCALE");
  }
#endif

  char exename[2048];
  get_exe_filename(exename, sizeof(exename));
  if (*exename) {
    lua_pushstring(L, exename);
  } else {
    // get_exe_filename failed
    lua_pushstring(L, argv[0]);
  }
  lua_setglobal(L, "EXEFILE");

#ifdef SDL_PLATFORM_APPLE
  enable_momentum_scroll();
  #ifdef MACOS_USE_BUNDLE
    set_macos_bundle_resources(L);
  #endif
#endif
  SDL_SetEventEnabled(SDL_EVENT_TEXT_INPUT, true);
  SDL_SetEventEnabled(SDL_EVENT_TEXT_EDITING, true);
  // ugly hack to get SDL3 to give us text input... in certain conditions
  SDL_StartTextInput(window_renderer.window);

  const char *init_lite_code = \
    "local core\n"
    "local os_exit = os.exit\n"
    "os.exit = function(code, close)\n"
    "  os_exit(code, close == nil and true or close)\n"
    "end\n"
    "xpcall(function()\n"
    "  local match = require('utf8extra').match\n"
    "  HOME = os.getenv('" LITE_OS_HOME "')\n"
    "  local exedir = match(EXEFILE, '^(.*)" LITE_PATHSEP_PATTERN LITE_NONPATHSEP_PATTERN "$')\n"
    "  local prefix = match(exedir, '^(.*)" LITE_PATHSEP_PATTERN "bin$')\n"
    "  dofile((MACOS_RESOURCES or (prefix and prefix .. '/share/lite-xl' or exedir .. '/data')) .. '/core/start.lua')\n"
    "  core = require(os.getenv('LITE_XL_RUNTIME') or 'core')\n"
    "  core.init()\n"
    "  core.run()\n"
    "end, function(err)\n"
    "  local error_dir\n"
    "  io.stdout:write('Error: '..tostring(err)..'\\n')\n"
    "  io.stdout:write(debug.traceback(nil, 2)..'\\n')\n"
    "  if core and core.on_error then\n"
    "    error_dir=USERDIR\n"
    "    pcall(core.on_error, err)\n"
    "  else\n"
    "    error_dir=system.absolute_path('.')\n"
    "    local fp = io.open('error.txt', 'wb')\n"
    "    fp:write('Error: ' .. tostring(err) .. '\\n')\n"
    "    fp:write(debug.traceback(nil, 4)..'\\n')\n"
    "    fp:close()\n"
    "  end\n"
    "  system.show_fatal_error('Lite XL internal error',\n"
    "    'An internal error occurred in a critical part of the application.\\n\\n'..\n"
    "    'Please verify the file \\\"error.txt\\\" in the directory '..error_dir)\n"
    "  os.exit(1)\n"
    "end)\n"
    "return core and core.restart_request\n";

  if (luaL_loadstring(L, init_lite_code)) {
    fprintf(stderr, "internal error when starting the application\n");
    exit(1);
  }
  lua_pcall(L, 0, 1, 0);
  if (lua_toboolean(L, -1)) {
#ifdef SDL_PLATFORM_APPLE
    macos_reset_native_menu();
#endif
    lua_close(L);
    rencache_invalidate();
#ifdef _WIN32
    if (startup_cwd) _wchdir(startup_cwd);
#else
    if (startup_cwd && chdir(startup_cwd)) {}
#endif
    goto init_lua;
  }

  // This allows the window to be destroyed before lite-xl is done with
  // reaping child processes
  ren_free_window_resources(&window_renderer);
#ifdef SDL_PLATFORM_APPLE
  macos_reset_native_menu();
#endif
  lua_close(L);

  return EXIT_SUCCESS;
}
