@echo off
rem Makes a lite-xl shortcut with its own taskbar group: see make-shortcut.ps1, or run
rem this without arguments for usage. (Windows' default execution policy doesn't run
rem .ps1 files; RemoteSigned runs local ones, for this process only.)
powershell -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0make-shortcut.ps1" %*
