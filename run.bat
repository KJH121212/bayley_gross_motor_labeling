@echo off
chcp 65001 >nul
title Bayley-4 ASS Annotator
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\server.ps1"
if errorlevel 1 pause
