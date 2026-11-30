@echo off
setlocal
if exist "%~dp0runtime\node.exe" (
  "%~dp0runtime\node.exe" "%~dp0scripts\start-demo.mjs"
) else (
  node "%~dp0scripts\start-demo.mjs"
)
if errorlevel 1 pause
