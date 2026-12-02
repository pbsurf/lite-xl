# Sets up a user dir's add-ons on a machine without lpm (the Windows counterpart of the user
# dir's addons.sh).  Ours are used from this checkout, as listed in its manifest.json: the
# user module adds <checkout>/addons and <build>/addons (the native modules) with
# core.add_addon_dir, so here they're only checked for, and copies of them left in the user
# dir (which would be used instead) are removed.  With -DCOPY=ON they're copied in instead
# (with the native modules from BUILD), for a user dir used without the checkout; run again
# after changing them then (a copy doesn't follow the checkout).  The few upstream ones are
# downloaded at the commits lpm would use, and checked against their hashes.
#
#   cmake -DSRC=<lite-xl checkout> -DUSERDIR=<user dir> [-DBUILD=<build dir>] [-DCOPY=ON] \
#         [-DADDONS="id;id;..."] -P InstallAddons.cmake
#
# On Windows, clangd is installed into <user dir>/tools/clangd too (-DCLANGD=OFF: not), and
# with spellcheck, hunspell's en_US dictionary into <user dir>/dictionaries (-DDICTIONARY=OFF:
# not), where the plugin looks first.
#
# Keep ADDONS' default in step with the --symlink list in the user dir's addons.sh.

cmake_minimum_required(VERSION 3.20)

foreach(v SRC USERDIR)
  if(NOT ${v})
    message(FATAL_ERROR "usage: cmake -DSRC=<checkout> -DUSERDIR=<user dir> [-DADDONS=a;b] -P InstallAddons.cmake")
  endif()
  get_filename_component(${v} "${${v}}" ABSOLUTE)
endforeach()

if(NOT ADDONS)
  set(ADDONS
    widget shapes lsp lintplus build debug cells repl language_yaml hexview tab_switcher
    tab_overflow menubar headerbar breadcrumbs highlight_selection search_ui navigate nerdicons
    terminal spellcheck openurl gitfiles gitkit qtcreator autoinsert lfautoinsert unsaved_lines
    paste_indent bracketmatch)
endif()

# ---- upstream add-ons: <id> <dest under USERDIR> <url> <sha256> ---------------------------
# lite-xl-plugins at 6e4aa64 (what our copies of its add-ons are based on), lpm's repo for json
set(plugins_url https://raw.githubusercontent.com/lite-xl/lite-xl-plugins/6e4aa640d679decd67d2c0b677ede52ef70a7bf9)
set(json_url https://raw.githubusercontent.com/lite-xl/lite-xl-plugin-manager/4aa02c217c2ae5817f0f803f376770cf593da915)
set(font_dir libraries/font_symbols_nerdfont_mono_regular)
set(UPSTREAM
  "json|libraries/json.lua|${json_url}/libraries/json.lua|38f1cb35c58f065c2044fa708c1f0467bf9630d88f6e8ef0b9d59bd534a0a4e0"
  "bracketmatch|plugins/bracketmatch.lua|${plugins_url}/plugins/bracketmatch.lua|e81490a0280dba77b4a45b50662a96d2b5369306489a29b9ab2345b1ad36f5e4"
  "language_make|plugins/language_make.lua|${plugins_url}/plugins/language_make.lua|06754ef541a72a64e2e1eb2a3c065e622057eb140a0ac3f7c01ff292306a7dfb"
  # nerdicons' font: the mapping as the library's init.lua, the font file beside it
  "font_symbols_nerdfont_mono_regular|${font_dir}/init.lua|${plugins_url}/plugins/font_symbols_nerdfont_mono_regular.lua|00a33327397b69acef69c38700f1fbb10ed8a1a469c226e778fb32039d243e16"
  "font_symbols_nerdfont_mono_regular|${font_dir}/SymbolsNerdFontMono-Regular.ttf|https://github.com/ryanoasis/nerd-fonts/raw/cf3561b1a51f70d5398eb49d603679b0f0c55d74/patched-fonts/NerdFontsSymbolsOnly/SymbolsNerdFontMono-Regular.ttf|f4f40e003e9d00000f1218a606127fab82b1faf0df2d9095a06190f4f2c32e36"
)
# which upstream add-ons the ones we install need (the ids are listed in the manifest's
# dependencies; the upstream ones have no manifest here)
set(upstream_ids json bracketmatch language_make font_symbols_nerdfont_mono_regular)
# installed on request, or as a dependency of an add-on of ours
set(UPSTREAM_DEFAULT json bracketmatch language_make)

# the native modules of ours, built into <build>/addons/plugins/<add-on>: <add-on>|<module>
set(NATIVE "terminal|libterminal" "spellcheck|hunspell")
# files the build puts beside a native module, installed with it when they're there:
# <add-on>|<file>  (terminal: Windows Terminal's ConPTY; debug: its dbgeng backend's helper)
set(NATIVE_EXTRA "terminal|conpty.dll" "terminal|OpenConsole.exe" "debug|dbgeng-mi.exe")

# ---- our add-ons, from the manifest ------------------------------------------------------
file(READ "${SRC}/manifest.json" manifest)
string(JSON count LENGTH "${manifest}" addons)
math(EXPR last "${count} - 1")
set(ours)
foreach(i RANGE ${last})
  string(JSON id GET "${manifest}" addons ${i} id)
  string(JSON path ERROR_VARIABLE err GET "${manifest}" addons ${i} path)
  if(err)   # no path: not an installable add-on
    continue()
  endif()
  list(APPEND ours ${id})
  set(path_${id} "${path}")
  set(deps_${id})
  string(JSON deps ERROR_VARIABLE err GET "${manifest}" addons ${i} dependencies)
  if(NOT err)
    string(JSON ndeps LENGTH "${deps}")
    if(ndeps GREATER 0)
      math(EXPR dlast "${ndeps} - 1")
      foreach(d RANGE ${dlast})
        string(JSON dep MEMBER "${deps}" ${d})
        string(JSON optional ERROR_VARIABLE err GET "${deps}" ${dep} optional)
        if(err OR NOT optional OR optional STREQUAL "false")
          list(APPEND deps_${id} ${dep})
        endif()
      endforeach()
    endif()
  endif()
endforeach()

# the add-ons to install: the requested ones, the upstream ones always, dependencies checked
set(wanted ${ADDONS} ${UPSTREAM_DEFAULT})
list(REMOVE_DUPLICATES wanted)
foreach(id ${ADDONS})
  foreach(dep ${deps_${id}})
    if(NOT dep IN_LIST wanted)
      if(dep IN_LIST ours OR dep IN_LIST upstream_ids)
        message(STATUS "adding ${dep}, needed by ${id}")
        list(APPEND wanted ${dep})
      else()
        message(WARNING "${id} needs ${dep}, which is neither in the manifest nor upstream here")
      endif()
    endif()
  endforeach()
endforeach()

# Downloads <url> to <dest>, checked against <sha> (SHA256), unless it's there already
function(download dest url sha)
  if(EXISTS "${dest}")
    file(SHA256 "${dest}" have)
  else()
    set(have)
  endif()
  if(NOT have STREQUAL sha)
    get_filename_component(dir "${dest}" DIRECTORY)
    file(MAKE_DIRECTORY "${dir}")
    file(DOWNLOAD "${url}" "${dest}" EXPECTED_HASH SHA256=${sha} STATUS st)
    list(GET st 0 code)
    if(NOT code EQUAL 0)
      file(REMOVE "${dest}")
      message(FATAL_ERROR "downloading ${url}: ${st}")
    endif()
  endif()
endfunction()

# Sets <var> to the files of add-on <id>'s native module in BUILD (none if it has none),
# with a warning if it has one that isn't built
function(find_native id var)
  set(found)
  foreach(entry ${NATIVE})
    string(REPLACE "|" ";" f "${entry}")
    list(GET f 0 nid)
    list(GET f 1 module)
    if(nid STREQUAL id)
      file(GLOB found "${BUILD}/addons/plugins/${id}/${module}.*-*.*")
      # (.old: one moved aside by scripts\build.bat while in use)
      list(FILTER found EXCLUDE REGEX "\\.(pdb|ilk|exp|lib|old)$")
      if(NOT found)
        message(WARNING "${id}: no ${module} in ${BUILD}/addons/plugins/${id}; build it (a default target of the CMake build)")
      endif()
    endif()
  endforeach()
  foreach(entry ${NATIVE_EXTRA})
    string(REPLACE "|" ";" f "${entry}")
    list(GET f 0 nid)
    list(GET f 1 file)
    if(nid STREQUAL id AND EXISTS "${BUILD}/addons/plugins/${id}/${file}")
      list(APPEND found "${BUILD}/addons/plugins/${id}/${file}")
    endif()
  endforeach()
  set(${var} "${found}" PARENT_SCOPE)
endfunction()

foreach(id ${wanted})
  if(id IN_LIST ours)
    if(NOT path_${id} MATCHES "^addons/(plugins|libraries|colors)/")
      message(FATAL_ERROR "${id}: unexpected path ${path_${id}} in the manifest")
    endif()
    set(kind ${CMAKE_MATCH_1})
    get_filename_component(name "${path_${id}}" NAME)
    set(from "${SRC}/${path_${id}}")
    set(dest "${USERDIR}/${kind}/${name}")
    if(NOT COPY)
      if(NOT EXISTS "${from}")
        message(FATAL_ERROR "${id}: no ${path_${id}} in ${SRC}")
      endif()
      # (a symlink, as lpm makes, is to the checkout already)
      if(EXISTS "${dest}" AND NOT IS_SYMLINK "${dest}")
        file(REMOVE_RECURSE "${dest}")
        message(STATUS "removed the copy of ${id} (${kind}/${name}): used from ${SRC}/addons")
      endif()
      if(BUILD)
        find_native(${id} modules)
      endif()
      continue()
    endif()
    file(REMOVE_RECURSE "${dest}")   # also drops files an update removed, or a hard link
    file(COPY "${from}" DESTINATION "${USERDIR}/${kind}")
    message(STATUS "installed ${id} (${kind}/${name})")
    # the add-on's native module, built into <build>/addons/plugins/<add-on>, goes into its directory
    if(BUILD)
      find_native(${id} modules)
      if(modules)
        file(COPY ${modules} DESTINATION "${dest}")
        message(STATUS "  with its native module")
      endif()
    endif()
  elseif(id IN_LIST upstream_ids)
    foreach(entry ${UPSTREAM})
      string(REPLACE "|" ";" f "${entry}")
      list(GET f 0 eid)
      if(NOT eid STREQUAL id)
        continue()
      endif()
      list(GET f 1 rel)
      list(GET f 2 url)
      list(GET f 3 sha)
      download("${USERDIR}/${rel}" "${url}" ${sha})
      message(STATUS "installed ${id} (${rel})")
    endforeach()
  else()
    message(FATAL_ERROR "unknown add-on: ${id}")
  endif()
endforeach()

# ---- spellcheck's dictionary: en_US into <USERDIR>/dictionaries (Windows) ------------------
# SCOWL's (2020.12.07, as Debian's hunspell-en-us) from LibreOffice's dictionaries, with its
# README (the license).  Linux has the system's, /usr/share/hunspell.  -DDICTIONARY=OFF skips it.
set(dict_url https://raw.githubusercontent.com/LibreOffice/dictionaries/4fa94195b8136364dd40bf2b0366a0fe32058899/en)
set(DICT_FILES
  "en_US.aff|c7a8c4d08c29d237880844b1623099f59092602f189be38ce3912e457ff38bc1"
  "en_US.dic|f0b1a234bd178bdd01875b2a392a9647f888b8fe879f79c52aae62c2759b3647"
  "README_en_US.txt|168b4c01cb841f766a72f310b065c04d09cff46376c37a81d799593ce751c371")
if(NOT DEFINED DICTIONARY)
  set(DICTIONARY ${CMAKE_HOST_WIN32})
endif()
if(DICTIONARY AND "spellcheck" IN_LIST wanted)
  foreach(entry ${DICT_FILES})
    string(REPLACE "|" ";" f "${entry}")
    list(GET f 0 name)
    list(GET f 1 sha)
    download("${USERDIR}/dictionaries/${name}" "${dict_url}/${name}" ${sha})
  endforeach()
  message(STATUS "installed the en_US dictionary (dictionaries/en_US)")
endif()

# ---- tools: clangd for the lsp plugin, into <USERDIR>/tools/clangd (Windows) --------------
# The release lpm's lsp_c would fetch (lite-xl-lsp-servers), and its hash; init.lua uses it
# when LITE_CLANGD isn't set.  -DCLANGD=OFF skips it (44 MB download, ~140 MB unpacked).
set(clangd_version 20.1.8)
set(clangd_url https://github.com/clangd/clangd/releases/download/${clangd_version}/clangd-windows-${clangd_version}.zip)
set(clangd_sha 717a0700fc660574647468b3d0b67e46a077d27e4da794d9d0c212add6ba6765)
if(NOT DEFINED CLANGD)
  set(CLANGD ${CMAKE_HOST_WIN32})
endif()
if(CLANGD)
  set(dest "${USERDIR}/tools/clangd")
  set(stamp "${dest}/.sha256")   # the zip it was unpacked from
  set(have)
  if(EXISTS "${stamp}")
    file(READ "${stamp}" have)
  endif()
  if(NOT have STREQUAL clangd_sha)
    set(zip "${USERDIR}/tools/clangd-${clangd_version}.zip")
    set(tmp "${USERDIR}/tools/clangd.tmp")
    message(STATUS "downloading clangd ${clangd_version}")
    file(DOWNLOAD "${clangd_url}" "${zip}" EXPECTED_HASH SHA256=${clangd_sha} STATUS st)
    list(GET st 0 code)
    if(NOT code EQUAL 0)
      file(REMOVE "${zip}")
      message(FATAL_ERROR "downloading ${clangd_url}: ${st}")
    endif()
    file(REMOVE_RECURSE "${tmp}" "${dest}")
    file(ARCHIVE_EXTRACT INPUT "${zip}" DESTINATION "${tmp}")
    file(RENAME "${tmp}/clangd_${clangd_version}" "${dest}")
    file(REMOVE_RECURSE "${tmp}" "${zip}")
    file(WRITE "${stamp}" "${clangd_sha}")
  endif()
  message(STATUS "installed clangd ${clangd_version} (tools/clangd)")
endif()
