@echo off
rem Configure build\ with Ninja (RelWithDebInfo by default). Usage: scripts\configure.bat [extra cmake args...]
call "%~dp0msvc.bat" cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=RelWithDebInfo -DCMAKE_EXPORT_COMPILE_COMMANDS=ON %*
