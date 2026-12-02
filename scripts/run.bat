@echo off
rem Windows counterpart of run.sh: build build\ (scripts\configure.bat first, once), then run
rem lite-xl.exe in place from build\ (build\data follows the source tree) with the config repo
rem beside this checkout as the user dir.
rem Usage: scripts\run.bat [lite-xl args...]
setlocal
call "%~dp0build.bat" || exit /b 1
if not defined LITE_USERDIR set "LITE_USERDIR=%~dp0..\..\lite-xl-config"
if not defined LITE_BUILD set "LITE_BUILD=%~dp0..\build"
start "" "%~dp0..\build\lite-xl.exe" %*
