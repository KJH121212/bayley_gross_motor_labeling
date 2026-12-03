@echo off
chcp 65001 >nul
title Bayley GM ASS Annotator
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\server.ps1"
if errorlevel 1 pause
