@echo off
setlocal
set "FONTCONFIG_PATH=%~dp0etc\fonts"
set "FONTCONFIG_FILE=%~dp0etc\fonts\fonts.conf"
start "" "%~dp0openscad.exe" %*
