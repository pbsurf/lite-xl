# CMake build for Lite XL: the only one (scripts/run.sh, the release scripts and CI use it).
#
# All dependencies (Lua, PCRE2, FreeType, SDL3; hunspell for spellcheck) are downloaded as
# hash-pinned release tarballs with FetchContent and built statically in-tree, so the only
# tools needed are CMake (3.20+), a C and C++ compiler and, on Windows, nothing else: no
# Python, Git or pkg-config.  On Linux the system's SDL3, FreeType and PCRE2 are used
# instead by default (LITE_SYSTEM_SDL, LITE_SYSTEM_FREETYPE, LITE_SYSTEM_PCRE2), as
# distributions expect.
#
#   cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
#   cmake --build build
#   cmake --install build --prefix <dir>
#
# Offline: point FETCHCONTENT_SOURCE_DIR_<LUA|PCRE2|FREETYPE|SDL3|HUNSPELL|CONPTY> at unpacked sources.
# macOS: `--target mac_app` makes a development Lite XL.app; LITE_MACOS_BUNDLE installs a
# release one (scripts/release-macos.sh). The lpm executable is built on Linux and macOS
# only; lpm is also built into lite-xl (`lite-xl lpm ...`, LITE_BUILTIN_LPM) everywhere.

cmake_minimum_required(VERSION 3.20)

if(POLICY CMP0135)
  cmake_policy(SET CMP0135 NEW)   # extracted archives get the time of extraction
endif()

# MSVC debug info (a PDB in every configuration) goes in the objects with /Z7, not
# /Zi: no shared compiler PDB, so parallel builds need no /FS or mspdbsrv
if(POLICY CMP0141)
  cmake_policy(SET CMP0141 NEW)
  set(CMAKE_MSVC_DEBUG_INFORMATION_FORMAT Embedded)
endif()

if(CMAKE_SYSTEM_NAME STREQUAL "Windows" OR WIN32)
  set(_lite_langs C RC)
else()
  set(_lite_langs C)
endif()
project(lite-xl VERSION 2.1.8 LANGUAGES ${_lite_langs})

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_EXTENSIONS ON)   # gnu11
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# MSVC: the C/C++ runtime linked statically (/MT), in lite-xl.exe, the native modules and
# dbgeng-mi.exe alike, so a package needs no VC++ Redistributable (dbgeng-mi.exe, in the debug
# plugin's directory, wouldn't find runtime DLLs beside lite-xl.exe anyway). Every library
# linked into one binary must use the same runtime: the fetched dependencies too, whose old
# cmake_minimum_required (freetype, pcre2) leaves CMP0091 unset, hence its default here.
if(MSVC)
  option(LITE_STATIC_RUNTIME "Link the MSVC runtime statically" ON)
  if(LITE_STATIC_RUNTIME)
    set(CMAKE_POLICY_DEFAULT_CMP0091 NEW)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
  endif()
endif()

option(LITE_PORTABLE "Portable install layout (always on for Windows)" OFF)
option(LITE_USE_SDL_RENDERER "Use the SDL renderer (always on for macOS)" OFF)
# Linux: the distribution's libraries (shared) are maintained and patched for the system,
# SDL's for its desktops; elsewhere there are none to use. Off builds the pinned release
# statically (e.g. FreeType for perf to see its internals).
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  set(_system_default ON)
else()
  set(_system_default OFF)
endif()
option(LITE_SYSTEM_SDL "Link the system's SDL3 rather than building SDL 3.2 statically"
       ${_system_default})
option(LITE_SYSTEM_FREETYPE "Link the system's FreeType rather than building it" ${_system_default})
option(LITE_SYSTEM_PCRE2 "Link the system's PCRE2 rather than building it" ${_system_default})
set(LITE_DIRMONITOR_BACKEND "" CACHE STRING
    "dirmonitor backend: inotify, fsevents, kqueue, win32, dummy (default: detect)")
set(LITE_ARCH_TUPLE "" CACHE STRING "custom architecture tuple (default: <cpu>-<system>)")

#===============================================================================
# Project version, including the git commit for non-release builds
#===============================================================================
set(LITE_VERSION_STR "${PROJECT_VERSION}")
if(NOT CMAKE_BUILD_TYPE STREQUAL "Release")
  find_package(Git QUIET)
  if(GIT_FOUND)
    execute_process(COMMAND "${GIT_EXECUTABLE}" rev-parse HEAD
      WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
      OUTPUT_VARIABLE _git_commit OUTPUT_STRIP_TRAILING_WHITESPACE
      ERROR_QUIET RESULT_VARIABLE _git_rc)
    if(_git_rc EQUAL 0 AND _git_commit)
      string(SUBSTRING "${_git_commit}" 0 8 _git_short)
      set(LITE_VERSION_STR "${PROJECT_VERSION} (git-${_git_short})")
    endif()
  endif()
endif()

# names the configured templates (start.lua, the manifest) use
set(PROJECT_VERSION "${LITE_VERSION_STR}")
set(PROJECT_ASSEMBLY_VERSION "${CMAKE_PROJECT_VERSION}.0")

#===============================================================================
# Architecture tuple, <cpu family>-<system>: in native modules' file names, and what lite-xl
# and its lpm report. macOS: the target's architecture, which can differ from the host's
# (CMAKE_OSX_ARCHITECTURES); for more than one (a universal build) there's none: each slice
# of the executable knows its own (src/main.c, lpm.c), and the modules are named without it.
#===============================================================================
list(LENGTH CMAKE_OSX_ARCHITECTURES _lite_osx_arch_count)
if(APPLE AND _lite_osx_arch_count GREATER 1 AND NOT LITE_ARCH_TUPLE)
  set(arch_tuple "")
elseif(LITE_ARCH_TUPLE)
  set(arch_tuple "${LITE_ARCH_TUPLE}")
else()
  if(APPLE AND _lite_osx_arch_count EQUAL 1)
    string(TOLOWER "${CMAKE_OSX_ARCHITECTURES}" _cpu)
  else()
    string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" _cpu)
  endif()
  if(_cpu MATCHES "^(amd64|x86_64|x64)$")
    set(_cpu x86_64)
  elseif(_cpu MATCHES "^(arm64|aarch64)$")
    set(_cpu aarch64)
  elseif(_cpu MATCHES "^(i[3-6]86|x86)$")
    set(_cpu x86)
  endif()
  string(TOLOWER "${CMAKE_SYSTEM_NAME}" _sys)
  set(arch_tuple "${_cpu}-${_sys}")
endif()

#===============================================================================
# Dependencies
#===============================================================================
include(FetchContent)

if(CMAKE_VERSION VERSION_GREATER_EQUAL 3.28)
  set(_exclude EXCLUDE_FROM_ALL)   # keep the dependencies' install rules out of ours
else()
  set(_exclude "")
endif()

# built statically and without install rules; set around the dependencies only
set(BUILD_SHARED_LIBS OFF)
set(CMAKE_SKIP_INSTALL_RULES ON)

# ---- Lua 5.4: has no CMake build, so only fetched; built below ------------------
set(_lua_patch "")
if(WIN32)   # UTF-8 file names, see resources/windows/001-lua-unicode.diff
  set(_lua_patch PATCH_COMMAND "${CMAKE_COMMAND}" -DLUA_DIR=<SOURCE_DIR>
      -DUTF8_DIR=${CMAKE_CURRENT_SOURCE_DIR}/cmake/lua-utf8
      -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchLuaUtf8.cmake)
endif()
FetchContent_Declare(lua
  URL https://www.lua.org/ftp/lua-5.4.4.tar.gz
  URL_HASH SHA256=164c7849653b80ae67bec4b7473b884bf5cc8d2dca05653475ec2ed27b9ebf61
  ${_lua_patch}
  SOURCE_SUBDIR no-cmake-build)   # nonexistent: populate only, no add_subdirectory
FetchContent_MakeAvailable(lua)

set(lua_sources)
foreach(f lapi lcode lctype ldebug ldo ldump lfunc lgc llex lmem lobject lopcodes
          lparser lstate lstring ltable ltm lundump lvm lzio lauxlib lbaselib lcorolib
          ldblib liolib lmathlib loadlib loslib lstrlib ltablib lutf8lib linit)
  list(APPEND lua_sources "${lua_SOURCE_DIR}/src/${f}.c")
endforeach()
if(WIN32)
  list(APPEND lua_sources "${lua_SOURCE_DIR}/src/utf8_wrappers.c")
endif()
add_library(lite_lua STATIC ${lua_sources})
target_include_directories(lite_lua PUBLIC "${lua_SOURCE_DIR}/src")
if(NOT WIN32)
  target_compile_definitions(lite_lua PRIVATE LUA_USE_POSIX LUA_USE_DLOPEN)
  target_link_libraries(lite_lua PUBLIC ${CMAKE_DL_LIBS} m)
endif()
if(MSVC)
  target_compile_definitions(lite_lua PRIVATE _CRT_SECURE_NO_WARNINGS)
endif()

# the dependencies fetched and built here, as opposed to the system's
set(_fetched)

# ---- PCRE2: the system's (pkg-config), or static -----------------------------------------
if(LITE_SYSTEM_PCRE2)
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(PCRE2 REQUIRED IMPORTED_TARGET libpcre2-8)
  set(lite_pcre2 PkgConfig::PCRE2)
  message(STATUS "PCRE2: the system's, ${PCRE2_VERSION}")
else()
  set(PCRE2_BUILD_PCRE2_8 ON CACHE BOOL "" FORCE)
  set(PCRE2_BUILD_PCRE2_16 OFF CACHE BOOL "" FORCE)
  set(PCRE2_BUILD_PCRE2_32 OFF CACHE BOOL "" FORCE)
  set(PCRE2_BUILD_PCRE2GREP OFF CACHE BOOL "" FORCE)
  set(PCRE2_BUILD_TESTS OFF CACHE BOOL "" FORCE)
  set(PCRE2_SUPPORT_JIT ON CACHE BOOL "" FORCE)
  set(PCRE2_STATIC_RUNTIME OFF CACHE BOOL "" FORCE)
  FetchContent_Declare(pcre2
    URL https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.44/pcre2-10.44.tar.bz2
    URL_HASH SHA256=d34f02e113cf7193a1ebf2770d3ac527088d485d4e047ed10e5d217c6ef5de96
    ${_exclude})
  list(APPEND _fetched pcre2)
  set(lite_pcre2 pcre2-8-static)
endif()

# ---- FreeType: the system's, or static without its optional codecs ----------------------
if(LITE_SYSTEM_FREETYPE)
  find_package(Freetype REQUIRED)
  set(lite_freetype Freetype::Freetype)
  message(STATUS "FreeType: the system's, ${FREETYPE_VERSION_STRING}")
else()
  foreach(opt ZLIB BZIP2 PNG HARFBUZZ BROTLI)
    set(FT_DISABLE_${opt} ON CACHE BOOL "" FORCE)
  endforeach()
  set(SKIP_INSTALL_ALL ON CACHE BOOL "" FORCE)
  FetchContent_Declare(freetype
    URL https://download.savannah.gnu.org/releases/freetype/freetype-2.13.3.tar.xz
        https://downloads.sourceforge.net/project/freetype/freetype2/2.13.3/freetype-2.13.3.tar.xz
    URL_HASH SHA256=0550350666d427c74daeb85d5ac7bb353acba5f76956395995311a9c6f063289
    ${_exclude})
  list(APPEND _fetched freetype)
  set(lite_freetype freetype)
endif()

# ---- SDL3, static, with the features upstream's release builds have, plus the file dialogs
# (system.open_file_dialog; Windows: comdlg32, Linux: the portal or zenity at runtime);
# not with LITE_SYSTEM_SDL -------------------------------------------------------------
if(NOT LITE_SYSTEM_SDL)
  set(SDL_STATIC ON CACHE BOOL "" FORCE)
  set(SDL_SHARED OFF CACHE BOOL "" FORCE)
  set(SDL_TESTS OFF CACHE BOOL "" FORCE)
  set(SDL_EXAMPLES OFF CACHE BOOL "" FORCE)
  set(SDL_INSTALL OFF CACHE BOOL "" FORCE)
  foreach(opt AUDIO CAMERA JOYSTICK HAPTIC HIDAPI SENSOR POWER GPU VULKAN)
    set(SDL_${opt} OFF CACHE BOOL "" FORCE)
  endforeach()
  set(SDL_DIALOG ON CACHE BOOL "" FORCE)
  set(SDL_VENDOR_INFO "lite-xl" CACHE STRING "" FORCE)
  if(UNIX AND NOT APPLE)
    set(SDL_RPATH OFF CACHE BOOL "" FORCE)
    set(SDL_PIPEWIRE OFF CACHE BOOL "" FORCE)
    set(SDL_LIBUDEV OFF CACHE BOOL "" FORCE)
    set(SDL_X11 ON CACHE BOOL "" FORCE)
    set(SDL_WAYLAND ON CACHE BOOL "" FORCE)
    set(SDL_DBUS ON CACHE BOOL "" FORCE)
    set(SDL_IBUS ON CACHE BOOL "" FORCE)
  endif()
  FetchContent_Declare(sdl3
    URL https://github.com/libsdl-org/SDL/releases/download/release-3.2.14/SDL3-3.2.14.tar.gz
    URL_HASH SHA256=b7e7dc05011b88c69170fe18935487b2559276955e49113f8c1b6b72c9b79c1f
    ${_exclude})
  list(APPEND _fetched sdl3)
  set(lite_sdl SDL3::SDL3-static)
else()
  find_package(SDL3 REQUIRED CONFIG COMPONENTS SDL3-shared)
  set(lite_sdl SDL3::SDL3-shared)
  message(STATUS "SDL3: the system's, ${SDL3_VERSION}")
endif()

if(_fetched)
  FetchContent_MakeAvailable(${_fetched})
endif()
set(CMAKE_SKIP_INSTALL_RULES OFF)

#===============================================================================
# Sources, with the dirmonitor backend for the platform
#===============================================================================
set(lite_sources
  src/api/api.c
  src/api/renderer.c
  src/api/regex.c
  src/api/system.c
  src/api/process.c
  src/api/readwatch.c
  src/api/utf8.c
  src/arena_allocator.c
  src/renderer.c
  src/renwindow.c
  src/rencache.c
  src/main.c
  src/api/dirmonitor.c
)

include(CheckSymbolExists)
set(dirmonitor_backend "${LITE_DIRMONITOR_BACKEND}")
if(NOT dirmonitor_backend)
  check_symbol_exists(inotify_init sys/inotify.h HAVE_INOTIFY)
  check_symbol_exists(kqueue sys/event.h HAVE_KQUEUE)
  if(HAVE_INOTIFY)
    set(dirmonitor_backend inotify)
  elseif(APPLE)
    set(dirmonitor_backend fsevents)
  elseif(HAVE_KQUEUE)
    set(dirmonitor_backend kqueue)
  elseif(WIN32)
    set(dirmonitor_backend win32)
  else()
    message(WARNING "no suitable dirmonitor backend found, defaulting to dummy")
    set(dirmonitor_backend dummy)
  endif()
endif()
message(STATUS "dirmonitor_backend: ${dirmonitor_backend}")
list(APPEND lite_sources "src/api/dirmonitor/${dirmonitor_backend}.c")

if(APPLE)
  enable_language(OBJC)
  list(APPEND lite_sources src/bundle_open.m src/macos_menu.m)
endif()

# Windows resources: icon and manifest in one generated .rc, with absolute paths
if(WIN32)
  configure_file(resources/windows/lite-xl.exe.manifest.in
                 "${CMAKE_CURRENT_BINARY_DIR}/lite-xl.exe.manifest" @ONLY)
  file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/lite-xl.rc"
    "id ICON \"${CMAKE_CURRENT_SOURCE_DIR}/resources/icons/icon.ico\"\n"
    "1 24 \"${CMAKE_CURRENT_BINARY_DIR}/lite-xl.exe.manifest\"\n")
  list(APPEND lite_sources "${CMAKE_CURRENT_BINARY_DIR}/lite-xl.rc")
  set_source_files_properties("${CMAKE_CURRENT_BINARY_DIR}/lite-xl.rc"
    PROPERTIES OBJECT_DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/lite-xl.exe.manifest")
endif()

#===============================================================================
# The executable
#===============================================================================
add_executable(lite-xl WIN32 ${lite_sources})
target_include_directories(lite-xl PRIVATE src)
if(NOT LITE_SYSTEM_PCRE2)
  target_include_directories(lite-xl PRIVATE "${pcre2_BINARY_DIR}")
  target_compile_definitions(lite-xl PRIVATE PCRE2_STATIC)
endif()
target_link_libraries(lite-xl PRIVATE lite_lua ${lite_pcre2} ${lite_freetype} ${lite_sdl})
if(WIN32)
  target_link_libraries(lite-xl PRIVATE shell32)   # system.trash
endif()
target_compile_definitions(lite-xl PRIVATE
  "LITE_PROJECT_VERSION_STR=\"${LITE_VERSION_STR}\""
  $<$<BOOL:${arch_tuple}>:LITE_ARCH_TUPLE=\"${arch_tuple}\">)
if(LITE_USE_SDL_RENDERER OR APPLE)
  target_compile_definitions(lite-xl PRIVATE LITE_USE_SDL_RENDERER)
endif()
if(APPLE)
  # the oldest macOS the app says it runs on (Info.plist): the deployment target when one is
  # set (scripts/release-macos.sh does), else 11.0
  if(CMAKE_OSX_DEPLOYMENT_TARGET)
    set(LITE_MACOS_MIN "${CMAKE_OSX_DEPLOYMENT_TARGET}")
  else()
    set(LITE_MACOS_MIN "11.0")
  endif()
  target_link_libraries(lite-xl PRIVATE "-framework CoreServices" "-framework Foundation" "-framework AppKit")
  # inside a .app the data dir is Contents/Resources (src/bundle_open.m; elsewhere ignored)
  target_compile_definitions(lite-xl PRIVATE MACOS_USE_BUNDLE)

  # `cmake --build <build> --target mac_app`: a development "Lite XL.app" (found by Spotlight
  # and the Dock) whose Resources follow the build's data/, so Lua edits need only a restart.
  # Run it again after a build to update the app's binary.
  set(LITE_MACOS_APP_DIR "$ENV{HOME}/Applications" CACHE PATH "Where mac_app puts Lite XL.app")
  get_filename_component(_lite_parent "${CMAKE_CURRENT_SOURCE_DIR}" DIRECTORY)
  set(LITE_MACOS_APP_USERDIR "${_lite_parent}/user" CACHE PATH "User dir of the app mac_app makes")
  add_custom_target(mac_app
    COMMAND "${CMAKE_COMMAND}" "-DSRC=${CMAKE_CURRENT_SOURCE_DIR}" "-DBIN=${CMAKE_CURRENT_BINARY_DIR}"
            "-DAPP_DIR=${LITE_MACOS_APP_DIR}" "-DUSERDIR=${LITE_MACOS_APP_USERDIR}"
            "-DVERSION=${PROJECT_VERSION}" "-DLITE_MACOS_MIN=${LITE_MACOS_MIN}"
            -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/MakeMacApp.cmake"
    DEPENDS lite-xl run_tree
    COMMENT "Assembling ${LITE_MACOS_APP_DIR}/Lite XL.app"
    VERBATIM)
endif()
if(MSVC)
  if(NOT POLICY CMP0141)   # CMake < 3.25: no CMAKE_MSVC_DEBUG_INFORMATION_FORMAT
    foreach(_cfg RELEASE MINSIZEREL RELWITHDEBINFO DEBUG)
      string(REGEX REPLACE "/Z[7iI]" "" CMAKE_C_FLAGS_${_cfg} "${CMAKE_C_FLAGS_${_cfg}}")
      string(APPEND CMAKE_C_FLAGS_${_cfg} " /Z7")
    endforeach()
  endif()
  target_compile_definitions(lite-xl PRIVATE _CRT_SECURE_NO_WARNINGS)
  target_compile_options(lite-xl PRIVATE /utf-8)
  # /DEBUG writes lite-xl.pdb; it turns off the linker's dead-code removal, so ask again
  target_link_options(lite-xl PRIVATE /MANIFEST:NO   # ours is in the .rc
                      /DEBUG /OPT:REF /OPT:ICF)
endif()

# lpm in the executable (`lite-xl lpm ...`, src/main.c): lpm.c without its git, networking
# and archive code, which lpm/src/tools.lua does with the system's git, curl and tar instead;
# lpm.lua and tools.lua are in data/lpm.
option(LITE_BUILTIN_LPM "Build lpm into lite-xl (lite-xl lpm ...)" ON)
if(LITE_BUILTIN_LPM)
  add_library(lite_lpm STATIC lpm/src/lpm.c)
  target_link_libraries(lite_lpm PRIVATE lite_lua)
  target_compile_definitions(lite_lpm PRIVATE
    LPM_LITE_XL LPM_NO_GIT LPM_NO_NETWORK LPM_NO_EXTRACT
    "LPM_VERSION=\"1.4.9\""
    "LPM_DEFAULT_RELEASE=\"\""
    $<$<BOOL:${arch_tuple}>:LPM_ARCH_TUPLE=\"${arch_tuple}\">)
  if(MSVC)
    target_compile_definitions(lite_lpm PRIVATE _CRT_SECURE_NO_WARNINGS _CRT_NONSTDC_NO_DEPRECATE)
    target_compile_options(lite_lpm PRIVATE /utf-8)
  endif()
  target_link_libraries(lite-xl PRIVATE lite_lpm)
  target_compile_definitions(lite-xl PRIVATE LITE_BUILTIN_LPM)
endif()

#===============================================================================
# Start script (data/core/start.lua's @VARIABLES@ filled in)
#===============================================================================
configure_file(data/core/start.lua "${CMAKE_CURRENT_BINARY_DIR}/start.lua" @ONLY)

# Inno Setup script for the Windows installer: it packages the
# install in <source>/lite-xl; compile it with ISCC.exe (release.yml)
if(WIN32)
  set(PROJECT_BUILD_DIR "${CMAKE_CURRENT_BINARY_DIR}")
  configure_file(scripts/innosetup/innosetup.iss.in
                 "${CMAKE_CURRENT_BINARY_DIR}/scripts/innosetup.iss" @ONLY)
endif()

#===============================================================================
# Native parts of our add-ons, built into <build>/addons/plugins/<plugin>, so that
# <build>/addons is a directory of add-ons for core.add_addon_dir, with the module where
# package.cpath finds it as <module>.<arch_tuple>.<so|dll|lib>; installed into their plugins'
# directories in data/addons (below).  They don't link Lua: lite_xl_plugin_api.h finds it in
# the executable.
#===============================================================================
if(WIN32)
  set(module_ext dll)
elseif(APPLE)
  set(module_ext lib)
else()
  set(module_ext so)
endif()
# universal: <module>.lib, which package.cpath tries after <module>.<arch_tuple>.lib
if(arch_tuple)
  set(module_suffix ".${arch_tuple}.${module_ext}")
else()
  set(module_suffix ".${module_ext}")
endif()

add_library(libterminal MODULE addons/plugins/terminal/libterminal.c)
set_target_properties(libterminal PROPERTIES
  PREFIX ""
  OUTPUT_NAME libterminal
  SUFFIX "${module_suffix}"
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/addons/plugins/terminal"
  LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/addons/plugins/terminal")
target_include_directories(libterminal PRIVATE resources/include)
if(MSVC)
  # the entry point isn't marked for export; Windows has no forkpty, the plugin uses ConPTY
  target_link_options(libterminal PRIVATE /EXPORT:luaopen_lite_xl_libterminal
                      /DEBUG /OPT:REF /OPT:ICF)
  target_compile_definitions(libterminal PRIVATE _CRT_SECURE_NO_WARNINGS)
  target_compile_options(libterminal PRIVATE /utf-8)
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_link_libraries(libterminal PRIVATE util)
endif()

# Windows Terminal's ConPTY (conpty.dll and the OpenConsole.exe it starts, MIT), beside
# libterminal, which uses it instead of Windows' own: Windows 10's drops mouse modes and mouse
# input.  Without it (LITE_CONPTY=OFF), libterminal uses Windows' own.
if(WIN32)
  option(LITE_CONPTY "Bundle Windows Terminal's ConPTY with the terminal plugin" ON)
endif()
if(WIN32 AND LITE_CONPTY)
  if(arch_tuple MATCHES "^x86_64-")
    set(_conpty_arch x64)
  elseif(arch_tuple MATCHES "^aarch64-")
    set(_conpty_arch arm64)
  elseif(arch_tuple MATCHES "^x86-")
    set(_conpty_arch x86)
  else()
    message(FATAL_ERROR "LITE_CONPTY: no ConPTY for ${arch_tuple}")
  endif()
  # a .nupkg is a zip; named so, FetchContent extracts it
  FetchContent_Declare(conpty
    URL https://api.nuget.org/v3-flatcontainer/microsoft.windows.console.conpty/1.25.261109001/microsoft.windows.console.conpty.1.25.261109001.nupkg
    URL_HASH SHA256=3d77f535df848e44225c2a8912ac844fecb23f3057732b639f3034b587496f09
    DOWNLOAD_NAME conpty.zip)
  FetchContent_MakeAvailable(conpty)
  # outputs of their own (not a post-build step), so that the build puts them back when they're
  # missing: scripts\build.bat moves a DLL in use aside
  set(_conpty_dir "${CMAKE_CURRENT_BINARY_DIR}/addons/plugins/terminal")
  set(_conpty_files)
  foreach(f "runtimes/win-${_conpty_arch}/native/conpty.dll"
            "build/native/runtimes/${_conpty_arch}/OpenConsole.exe")
    get_filename_component(_name "${f}" NAME)
    add_custom_command(OUTPUT "${_conpty_dir}/${_name}"
      COMMAND "${CMAKE_COMMAND}" -E copy "${conpty_SOURCE_DIR}/${f}" "${_conpty_dir}/${_name}"
      DEPENDS "${conpty_SOURCE_DIR}/${f}"
      VERBATIM)
    list(APPEND _conpty_files "${_conpty_dir}/${_name}")
  endforeach()
  add_custom_target(conpty ALL DEPENDS ${_conpty_files})
endif()

# The debug plugin's dbgeng backend: dbgeng-mi.exe, which runs Windows' debugger engine
# (dbgeng.dll, loaded at run time: the Debugging Tools for Windows' if there, else Windows' own).
if(WIN32 AND MSVC)
  enable_language(CXX)
  add_executable(dbgeng_mi addons/plugins/debug/dbgeng-mi.cpp)
  set_target_properties(dbgeng_mi PROPERTIES
    OUTPUT_NAME dbgeng-mi
    CXX_STANDARD 17
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/addons/plugins/debug")
  target_compile_definitions(dbgeng_mi PRIVATE UNICODE _UNICODE _CRT_SECURE_NO_WARNINGS)
  target_compile_options(dbgeng_mi PRIVATE /utf-8 /EHsc /W3)
  target_link_options(dbgeng_mi PRIVATE /DEBUG /OPT:REF /OPT:ICF)
endif()

# spellcheck's hunspell module, with hunspell (C++) fetched and built statically into it.
# Dictionaries aren't part of it: the plugin offers to download en_US into the user dir.
option(LITE_SPELLCHECK "Build the spellcheck plugin's hunspell module" ON)
if(LITE_SPELLCHECK)
  enable_language(CXX)
  FetchContent_Declare(hunspell
    URL https://github.com/hunspell/hunspell/releases/download/v1.7.2/hunspell-1.7.2.tar.gz
    URL_HASH SHA256=11ddfa39afe28c28539fe65fc4f1592d410c1e9b6dd7d8a91ca25d85e9ec65b8
    SOURCE_SUBDIR no-cmake-build)   # autotools only: populate, built below
  FetchContent_MakeAvailable(hunspell)
  set(hunspell_sources)
  foreach(f affentry affixmgr csutil filemgr hashmgr hunspell hunzip phonet replist suggestmgr)
    list(APPEND hunspell_sources "${hunspell_SOURCE_DIR}/src/hunspell/${f}.cxx")
  endforeach()
  add_library(lite_hunspell STATIC ${hunspell_sources})
  # (the release has hunvisapi.h made already, which HUNSPELL_STATIC makes export nothing)
  target_include_directories(lite_hunspell PUBLIC "${hunspell_SOURCE_DIR}/src/hunspell")
  target_compile_definitions(lite_hunspell PUBLIC HUNSPELL_STATIC)
  set_target_properties(lite_hunspell PROPERTIES CXX_STANDARD 11)
  if(MSVC)
    target_compile_definitions(lite_hunspell PRIVATE _CRT_SECURE_NO_WARNINGS)
    target_compile_options(lite_hunspell PRIVATE /utf-8 /EHsc /wd4267 /wd4244)
  endif()

  add_library(hunspell_module MODULE addons/plugins/spellcheck/hunspell.c)
  set_target_properties(hunspell_module PROPERTIES
    PREFIX ""
    OUTPUT_NAME hunspell
    SUFFIX "${module_suffix}"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/addons/plugins/spellcheck"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/addons/plugins/spellcheck")
  target_include_directories(hunspell_module PRIVATE resources/include)
  target_link_libraries(hunspell_module PRIVATE lite_hunspell)
  if(MSVC)
    target_link_options(hunspell_module PRIVATE /EXPORT:luaopen_lite_xl_hunspell
                       /DEBUG /OPT:REF /OPT:ICF)
    target_compile_definitions(hunspell_module PRIVATE _CRT_SECURE_NO_WARNINGS)
    target_compile_options(hunspell_module PRIVATE /utf-8)
  endif()
endif()

#===============================================================================
# lpm, the plugin manager scripts/lpm runs: built into <build>/lpm (not
# installed), against the system's libgit2, libzip, mbedtls, zlib and liblzma (pkg-config).
# It loads lpm/src/lpm.lua from the source tree when it starts, so edits to it need no
# rebuild. AUTO: skipped when a dependency is missing; not on Windows (`lite-xl lpm` is
# lpm there, LITE_BUILTIN_LPM).
#===============================================================================
set(LITE_LPM AUTO CACHE STRING "Build lpm: ON, OFF or AUTO (when its dependencies are found)")
if(NOT WIN32 AND NOT LITE_LPM STREQUAL "OFF")
  find_package(PkgConfig)
  set(_lpm_required "")
  if(LITE_LPM STREQUAL "ON")
    set(_lpm_required REQUIRED)
  endif()
  if(PKG_CONFIG_FOUND)
    pkg_check_modules(LPM_DEPS ${_lpm_required} IMPORTED_TARGET
      zlib liblzma libgit2 libzip mbedtls mbedx509 mbedcrypto)
  elseif(LITE_LPM STREQUAL "ON")
    message(FATAL_ERROR "lpm needs pkg-config to find its dependencies")
  endif()
  if(LPM_DEPS_FOUND)
    find_package(Threads REQUIRED)
    add_executable(lpm lpm/src/lpm.c lpm/lib/microtar/src/microtar.c)
    set_target_properties(lpm PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/lpm")
    target_include_directories(lpm PRIVATE lpm/lib/microtar/src)
    target_link_libraries(lpm PRIVATE lite_lua PkgConfig::LPM_DEPS Threads::Threads)
    target_compile_definitions(lpm PRIVATE
      "LPM_LUA_PATH=\"${CMAKE_CURRENT_SOURCE_DIR}/lpm/src/lpm.lua\""
      "LPM_VERSION=\"1.4.9\""
      "LPM_DEFAULT_RELEASE=\"\"")
  else()
    message(STATUS "lpm: not built (its dependencies weren't found)")
  endif()
endif()

# Run in place from the build directory: build/data next to the executable (and its PDB).
# At every build, not only when lite-xl relinks: data/core is copied, so Lua edits there
# need a build (a quick one) to reach it.
add_custom_target(run_tree ALL
  COMMAND "${CMAKE_COMMAND}" -DSRC=${CMAKE_CURRENT_SOURCE_DIR} -DBIN=${CMAKE_CURRENT_BINARY_DIR}
          -P "${CMAKE_CURRENT_SOURCE_DIR}/cmake/MakeRunTree.cmake"
  COMMENT "Assembling the run tree in ${CMAKE_CURRENT_BINARY_DIR}/data"
  VERBATIM)
# and after the native modules it gathers: on Windows it copies them, which fails while
# they're being linked
add_dependencies(run_tree lite-xl)
foreach(_target libterminal conpty dbgeng_mi hunspell_module)
  if(TARGET ${_target})
    add_dependencies(run_tree ${_target})
  endif()
endforeach()

#===============================================================================
# Install
#===============================================================================
include(GNUInstallDirs)
# macOS: the install prefix is "<dir>/Lite XL.app", laid out as a release bundle: the
# executable in Contents/MacOS, the data dir in Contents/Resources (found there at runtime,
# src/bundle_open.m), the icon and Info.plist. scripts/release-macos.sh installs so.
if(APPLE)
  option(LITE_MACOS_BUNDLE "Install as a release Lite XL.app (prefix: the .app's path)" OFF)
endif()
if(LITE_MACOS_BUNDLE)
  set(lite_bindir "Contents/MacOS")
  set(lite_docdir "Contents/Resources")
  set(lite_datadir "Contents/Resources")
  string(TIMESTAMP CURRENT_YEAR "%Y")
  # Info.plist.in's @PROJECT_VERSION@: the release version, not the "(git-...)" string
  set(_lite_plist_version "${PROJECT_VERSION}")
  set(PROJECT_VERSION "${CMAKE_PROJECT_VERSION}")
  configure_file(resources/macos/Info.plist.in "${CMAKE_CURRENT_BINARY_DIR}/Info.plist" @ONLY)
  set(PROJECT_VERSION "${_lite_plist_version}")
  install(FILES "${CMAKE_CURRENT_BINARY_DIR}/Info.plist" DESTINATION Contents)
  install(FILES resources/icons/icon.icns DESTINATION Contents/Resources)
elseif(LITE_PORTABLE OR WIN32)
  set(lite_bindir ".")
  set(lite_docdir "doc")
  set(lite_datadir "data")
else()
  set(lite_bindir "${CMAKE_INSTALL_BINDIR}")
  set(lite_docdir "${CMAKE_INSTALL_DOCDIR}")
  set(lite_datadir "${CMAKE_INSTALL_DATADIR}/lite-xl")
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    install(FILES resources/icons/lite-xl.svg
            DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/scalable/apps")
    install(FILES resources/linux/org.lite_xl.lite_xl.desktop
            DESTINATION "${CMAKE_INSTALL_DATADIR}/applications")
    install(FILES resources/linux/org.lite_xl.lite_xl.appdata.xml
            DESTINATION "${CMAKE_INSTALL_DATADIR}/metainfo")
  endif()
endif()

install(TARGETS lite-xl RUNTIME DESTINATION "${lite_bindir}")
install(FILES licenses/licenses.md DESTINATION "${lite_docdir}")
install(DIRECTORY docs/api/ DESTINATION "${lite_datadir}")   # contents, not the directory
install(DIRECTORY data/core DESTINATION "${lite_datadir}" PATTERN start.lua EXCLUDE)
foreach(d fonts plugins colors configs)
  install(DIRECTORY data/${d} DESTINATION "${lite_datadir}")
endforeach()
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/start.lua" DESTINATION "${lite_datadir}/core")
if(LITE_BUILTIN_LPM)
  install(FILES lpm/src/lpm.lua lpm/src/tools.lua DESTINATION "${lite_datadir}/lpm")
endif()

# Our add-ons, all of them, into data/addons: an opt-in add-on directory (core adds it; none
# loads unless config.addons lists it or the plugin manager turns it on), with the native
# modules built above in their plugins' directories, and our manifest.json (descriptions,
# versions and the compatibility list, for the plugin manager). Not their sources, build
# files, screenshots or the scripts that made their fonts.
option(LITE_INSTALL_ADDONS "Install our add-ons into data/addons" ON)
if(LITE_INSTALL_ADDONS)
  set(_addons_dest "${lite_datadir}/addons")
  install(DIRECTORY addons/ DESTINATION "${_addons_dest}"
    PATTERN "*.c" EXCLUDE PATTERN "*.cpp" EXCLUDE PATTERN "*.h" EXCLUDE
    PATTERN "screenshots" EXCLUDE
    PATTERN "make_icons.py" EXCLUDE PATTERN "generate-fonts.py" EXCLUDE)
  install(FILES manifest.json DESTINATION "${_addons_dest}")
  install(TARGETS libterminal
    LIBRARY DESTINATION "${_addons_dest}/plugins/terminal"
    RUNTIME DESTINATION "${_addons_dest}/plugins/terminal")
  if(WIN32 AND LITE_CONPTY)
    install(FILES ${_conpty_files} DESTINATION "${_addons_dest}/plugins/terminal")
  endif()
  if(TARGET dbgeng_mi)
    install(TARGETS dbgeng_mi RUNTIME DESTINATION "${_addons_dest}/plugins/debug")
  endif()
  if(LITE_SPELLCHECK)
    install(TARGETS hunspell_module
      LIBRARY DESTINATION "${_addons_dest}/plugins/spellcheck"
      RUNTIME DESTINATION "${_addons_dest}/plugins/spellcheck")
    install(FILES "${hunspell_SOURCE_DIR}/COPYING.MPL" DESTINATION "${lite_docdir}"
      RENAME hunspell-COPYING.MPL)
  endif()
endif()
