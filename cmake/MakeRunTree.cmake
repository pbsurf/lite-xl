# Makes the build directory runnable in place: a data/ directory next to the executable
# (where it looks for it) that follows the source tree. plugins, colors, fonts, configs and
# lpm are links to the source, so Lua edits there need only a restart. scripts/run.sh runs
# a copy of the executable with this data/.
# Usage: cmake -DSRC=<source dir> -DBIN=<build dir> -P MakeRunTree.cmake

set(data "${BIN}/data")
file(MAKE_DIRECTORY "${data}")

# Makes `link` follow `target`: a symlink; on Windows a junction for a directory (no
# privilege needed, unlike a symlink) and a copy of a file (refreshed at every build).
function(link_to target link)
  if(CMAKE_HOST_WIN32)
    if(IS_DIRECTORY "${target}")
      if(EXISTS "${link}")
        return()
      endif()
      file(TO_NATIVE_PATH "${link}" link_native)
      file(TO_NATIVE_PATH "${target}" target_native)
      execute_process(COMMAND cmd /c mklink /J "${link_native}" "${target_native}"
                      OUTPUT_QUIET RESULT_VARIABLE rc)
    else()
      file(COPY_FILE "${target}" "${link}" ONLY_IF_DIFFERENT RESULT rc)
    endif()
  else()
    # a directory merge_dirs made there, now to be a link (it holds links, which
    # REMOVE_RECURSE removes without following)
    if(IS_DIRECTORY "${link}" AND NOT IS_SYMLINK "${link}")
      file(REMOVE_RECURSE "${link}")
    endif()
    execute_process(COMMAND ln -sfn "${target}" "${link}" RESULT_VARIABLE rc)
  endif()
  if(NOT rc EQUAL 0)
    message(WARNING "could not link ${link}; copying instead")
    if(IS_DIRECTORY "${target}")
      file(COPY "${target}/" DESTINATION "${link}")
    else()
      file(COPY_FILE "${target}" "${link}")
    endif()
  endif()
endfunction()

# Removes the links in `dir` whose targets are gone (file(REMOVE) removes a link itself).
function(remove_dangling dir)
  file(GLOB links LIST_DIRECTORIES true "${dir}/*")
  foreach(link ${links})
    if(IS_SYMLINK "${link}" AND NOT EXISTS "${link}")
      file(REMOVE "${link}")
    endif()
  endforeach()
endfunction()

# A directory of links to the entries of the directories `ARGN` (a copy made by an earlier
# build, or a link, is replaced: neither removes any source).
function(merge_dirs dir)
  if(IS_SYMLINK "${dir}")
    file(REMOVE "${dir}")
  elseif(EXISTS "${dir}" AND NOT CMAKE_HOST_WIN32)
    file(GLOB entries "${dir}/*")
    foreach(entry ${entries})
      if(NOT IS_SYMLINK "${entry}")
        file(REMOVE_RECURSE "${dir}")
        break()
      endif()
    endforeach()
  endif()
  file(MAKE_DIRECTORY "${dir}")
  remove_dangling("${dir}")
  foreach(source ${ARGN})
    file(GLOB entries LIST_DIRECTORIES true "${source}/*")
    foreach(target ${entries})
      get_filename_component(name "${target}" NAME)
      link_to("${target}" "${dir}/${name}")
    endforeach()
  endforeach()
endfunction()

foreach(d plugins colors fonts configs)
  link_to("${SRC}/data/${d}" "${data}/${d}")
endforeach()
# lpm.lua and tools.lua for `lite-xl lpm` (lpm/src, which also has lpm.c)
link_to("${SRC}/lpm/src" "${data}/lpm")

# core: the source's, and start.lua from the build; on Windows a copy, refreshed at every
# build (a junction can't hold a file of its own)
if(CMAKE_HOST_WIN32)
  file(REMOVE_RECURSE "${data}/core")
  file(COPY "${SRC}/data/core" DESTINATION "${data}" PATTERN start.lua EXCLUDE)
  file(COPY "${BIN}/start.lua" DESTINATION "${data}/core")
else()
  merge_dirs("${data}/core" "${SRC}/data/core")
  link_to("${BIN}/start.lua" "${data}/core/start.lua")
endif()

# addons: our add-ons as a package has them (CMakeLists.txt's install), opt-in: addons/,
# manifest.json, and the native modules built in BIN/addons beside their plugins' Lua
set(addons "${data}/addons")
file(MAKE_DIRECTORY "${addons}/plugins")
link_to("${SRC}/manifest.json" "${addons}/manifest.json")
foreach(d libraries colors)
  link_to("${SRC}/addons/${d}" "${addons}/${d}")
endforeach()
remove_dangling("${addons}/plugins")
file(GLOB plugins LIST_DIRECTORIES true "${SRC}/addons/plugins/*")
foreach(target ${plugins})
  get_filename_component(name "${target}" NAME)
  if(IS_DIRECTORY "${BIN}/addons/plugins/${name}")
    merge_dirs("${addons}/plugins/${name}" "${target}" "${BIN}/addons/plugins/${name}")
  else()
    link_to("${target}" "${addons}/plugins/${name}")
  endif()
endforeach()
