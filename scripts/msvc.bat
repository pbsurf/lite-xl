@echo off
rem Run a command in a Visual Studio x64 dev environment, from the root of the repository.
rem Usage: scripts\msvc.bat <command...>   e.g. scripts\msvc.bat cmake --build build
rem The newest Visual Studio 2022 or later with the C++ tools, found by vswhere (Build Tools, Community, ...).
set "vswhere=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
set "vsdir="
for /f "usebackq delims=" %%I in (`"%vswhere%" -latest -products * -version 17 -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "vsdir=%%I"
if not defined vsdir (
	echo No Visual Studio with the C++ tools found
	exit /b 1
)
call "%vsdir%\Common7\Tools\VsDevCmd.bat" -arch=x64 -host_arch=x64 -no_logo
if errorlevel 1 (
	echo VsDevCmd.bat failed
	exit /b 1
)
rem Git isn't installed on Windows, but vcpkg downloads its own. CMake uses it for the version string (git describe).
for /d %%G in ("%LOCALAPPDATA%\vcpkg\downloads\tools\git-*-windows") do if exist "%%G\cmd\git.exe" set "PATH=%%G\cmd;%PATH%"
cd /d "%~dp0.." || exit /b 1
%*
