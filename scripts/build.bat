@echo off
rem Builds build\ with ninja at below normal priority, so the PC stays usable during the build.
rem The compiler and linker processes inherit the priority. The build is just as fast when the PC is otherwise idle.
rem Usage: scripts\build.bat [ninja arguments...]   e.g. scripts\build.bat -j 10, scripts\build.bat lite-xl
rem
rem A running lite-xl.exe (or a native add-on module it loaded) can't be overwritten, but it can be
rem renamed: those in use are moved aside to <name>.<n>.old, and copied back in their place, so the
rem build can link a new one there and running instances carry on, while a build of other targets
rem leaves a working one. The .old files are deleted once nothing uses them.
setlocal EnableDelayedExpansion
set "build=%~dp0..\build"
if exist "%build%" (
  del /q "%build%\*.old" 2>nul
  rem build\addons: the modules built; build\data\addons: the run tree's copies of them
  for /r "%build%\addons" %%F in (*.old) do del /q "%%F" 2>nul
  for /r "%build%\data\addons" %%F in (*.old) do del /q "%%F" 2>nul
  for %%F in ("%build%\lite-xl.exe") do call :move_if_in_use "%%~fF"
  for /r "%build%\addons" %%F in (*.dll) do call :move_if_in_use "%%~fF"
  for /r "%build%\data\addons" %%F in (*.dll) do call :move_if_in_use "%%~fF"
)
call "%~dp0msvc.bat" start "" /b /wait /belownormal ninja -C build %*
exit /b %errorlevel%

:move_if_in_use
if not exist "%~1" exit /b 0
rem opening the file for appending (which writes nothing) fails while it's in use
2>nul (>>"%~1" call ) && exit /b 0
set "old=%~1.!RANDOM!.old"
move /y "%~1" "!old!" >nul
rem a copy in its place (with its time), so that a build of other targets leaves a working one
copy /y "!old!" "%~1" >nul
exit /b 0
