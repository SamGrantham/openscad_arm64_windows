@echo off
setlocal
if not exist "%~dp0openscad.exe" (
  echo OpenSCAD ARM64 executable not found. 1>&2
  exit /b 1
)
if not exist "C:\msys64\clangarm64\bin\Qt6Core.dll" (
  echo MSYS2 ARM64 dependencies not found in C:\msys64. 1>&2
  exit /b 1
)
set "PATH=C:\msys64\clangarm64\bin;C:\msys64\usr\bin;%PATH%"
start "" "%~dp0openscad.exe" %*
