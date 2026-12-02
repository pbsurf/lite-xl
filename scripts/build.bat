@echo off
rem Builds build\ with ninja at below normal priority, so the PC stays usable during the build.
rem The compiler and linker processes inherit the priority. The build is just as fast when the PC is otherwise idle.
rem Usage: scripts\build.bat [ninja arguments...]   e.g. scripts\build.bat -j 10, scripts\build.bat lite-xl
rem
rem A running lite-xl.exe (or a native add-on module it loaded) can't be overwritten, but it can be
rem renamed: those in use are moved aside to <name>.<n>.old, so the build links a new one in their
rem place and running instances carry on. The .old files are deleted once nothing uses them.
setlocal EnableDelayedExpansion
set "build=%~dp0..\build"
if exist "%build%" (
  del /q "%build%\*.old" 2>nul
  for /r "%build%\addons" %%F in (*.old) do del /q "%%F" 2>nul
  for %%F in ("%build%\lite-xl.exe") do call :move_if_in_use "%%~fF"
  for /r "%build%\addons" %%F in (*.dll) do call :move_if_in_use "%%~fF"
)
call "%~dp0msvc.bat" start "" /b /wait /belownormal ninja -C build %*
exit /b %errorlevel%

:move_if_in_use
if not exist "%~1" exit /b 0
rem opening the file for appending (which writes nothing) fails while it's in use
2>nul (>>"%~1" call ) && exit /b 0
move /y "%~1" "%~1.!RANDOM!.old" >nul
exit /b 0
