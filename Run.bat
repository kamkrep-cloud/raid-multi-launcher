@echo off
rem ============================================
rem  Raid Launcher - запуск программы
rem  Работает из любой папки: все пути
rem  вычисляются относительно этого файла.
rem ============================================
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0RaidLauncher.ps1"