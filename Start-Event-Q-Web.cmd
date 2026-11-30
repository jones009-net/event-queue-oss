@echo off
setlocal
if exist "%~dp0runtime\node.exe" (
  "%~dp0runtime\node.exe" "%~dp0scripts\start-web.mjs" --open
) else (
  node "%~dp0scripts\start-web.mjs" --open
)
if errorlevel 1 pause
