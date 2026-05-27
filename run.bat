@echo off
cd /d "%~dp0"
echo Starting Bunker Supply Cost Server...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1"
pause
