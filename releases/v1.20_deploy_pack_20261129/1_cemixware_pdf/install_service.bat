@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install_pdf_service.ps1"
echo.
pause
