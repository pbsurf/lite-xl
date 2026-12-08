# Assembles a development Lite XL.app: the executable copied in, Resources (the data dir)
# made of links into <build>/data (which follows the source tree), and an Info.plist from
# resources/macos/Info.plist.in whose LSEnvironment gives the app a user dir and a PATH
# with Homebrew, which apps started from Finder or Spotlight don't inherit from a shell.
# Usage: cmake -DSRC=<source dir> -DBIN=<build dir> -DAPP_DIR=<dir> -DUSERDIR=<dir>
#              -DVERSION=<x.y.z> -DLITE_MACOS_MIN=<x.y> -P MakeMacApp.cmake

set(app "${APP_DIR}/Lite XL.app")
set(contents "${app}/Contents")
file(MAKE_DIRECTORY "${contents}/MacOS" "${contents}/Resources" "${USERDIR}")

# the executable, replaced by rename so a running instance keeps its file
file(COPY_FILE "${BIN}/lite-xl" "${contents}/MacOS/lite-xl.new" ONLY_IF_DIFFERENT)
file(RENAME "${contents}/MacOS/lite-xl.new" "${contents}/MacOS/lite-xl")

# Resources: the entries of <build>/data, linked (not one link to data/: a bundle whose
# Resources leaves it can't be code signed)
file(GLOB old LIST_DIRECTORIES true "${contents}/Resources/*")
file(REMOVE_RECURSE ${old})
file(GLOB entries LIST_DIRECTORIES true "${BIN}/data/*")
foreach(e IN LISTS entries)
  get_filename_component(name "${e}" NAME)
  execute_process(COMMAND ln -sfn "${e}" "${contents}/Resources/${name}")
endforeach()
file(COPY "${SRC}/resources/icons/icon.icns" DESTINATION "${contents}/Resources")

string(TIMESTAMP CURRENT_YEAR "%Y")
set(PROJECT_VERSION "${VERSION}")
configure_file("${SRC}/resources/macos/Info.plist.in" "${contents}/Info.plist" @ONLY)
set(path "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
execute_process(COMMAND plutil -insert LSEnvironment -json
  "{\"LITE_USERDIR\":\"${USERDIR}\",\"PATH\":\"${path}\"}" "${contents}/Info.plist"
  RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "plutil could not add LSEnvironment to Info.plist")
endif()

# let Launch Services notice the app (and so Spotlight), and re-read its document types
# (Finder's "Open With" for text files and folders)
execute_process(COMMAND touch "${app}")
execute_process(COMMAND /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  -f "${app}" RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(WARNING "lsregister could not register ${app}")
endif()
message(STATUS "Made ${app}; user dir ${USERDIR}")
