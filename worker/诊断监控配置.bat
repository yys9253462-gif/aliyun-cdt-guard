@echo off
rem ===========================================================================
rem  Diagnostic launcher - inspect why "monitoring config" is not detected.
rem  NOTE: intentionally pure ASCII + CRLF for cmd.exe compatibility.
rem ===========================================================================
setlocal disabledelayedexpansion
title CDT Guard - Diagnose Monitoring Config

set "BASH="

if exist "%ProgramFiles%\Git\bin\bash.exe" set "BASH=%ProgramFiles%\Git\bin\bash.exe"
if not defined BASH if exist "%ProgramFiles(x86)%\Git\bin\bash.exe" set "BASH=%ProgramFiles(x86)%\Git\bin\bash.exe"
if not defined BASH if exist "%LOCALAPPDATA%\Programs\Git\bin\bash.exe" set "BASH=%LOCALAPPDATA%\Programs\Git\bin\bash.exe"
if not defined BASH if exist "%ProgramFiles%\Git\usr\bin\bash.exe" set "BASH=%ProgramFiles%\Git\usr\bin\bash.exe"

if not defined BASH for /f "delims=" %%G in ('where git.exe 2^>nul') do call :try_git "%%G"

if not defined BASH goto :err_no_bash

set "CHERE_INVOKING=1"
cd /d "%~dp0"
if errorlevel 1 goto :err_cd

"%BASH%" --login -i "%~dp0diagnose-config.sh"
set "RC=%ERRORLEVEL%"

echo.
pause
endlocal & exit /b %RC%

:try_git
if defined BASH exit /b 0
for %%D in ("%~dp1..") do set "GITROOT=%%~fD"
if exist "%GITROOT%\bin\bash.exe" set "BASH=%GITROOT%\bin\bash.exe"
if not defined BASH if exist "%GITROOT%\usr\bin\bash.exe" set "BASH=%GITROOT%\usr\bin\bash.exe"
exit /b 0

:err_no_bash
echo.
echo [ERROR] Git Bash not found. Please install Git for Windows first.
echo.
pause
exit /b 1

:err_cd
echo.
echo [ERROR] Failed to enter the diagnostic script folder.
echo.
pause
exit /b 1
