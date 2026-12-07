@echo off
rem ===========================================================================
rem  CDT Guard - Windows launcher shim (double-click me)
rem ---------------------------------------------------------------------------
rem  ENCODING: intentionally pure ASCII + CRLF.
rem  cmd.exe decodes .bat using the system ANSI/GBK code page, so any non-ASCII
rem  byte can turn into mojibake or unintended commands. All Chinese messages
rem  live in the UTF-8 (with BOM) .ps1 launcher.
rem
rem  PATH SAFETY:
rem    - Uses disabledelayedexpansion so '!' in folder names is never stripped.
rem    - Uses "for /f" over "dir /b" with a subroutine call (no paren blocks)
rem      so folder names containing "(1)", "[1]", "'", "!", or spaces work.
rem ===========================================================================

setlocal disabledelayedexpansion

title CDT Guard - Installer

cd /d "%~dp0"
if errorlevel 1 goto :err_cd

set "PS1="
set "PS1COUNT=0"
for /f "delims=" %%F in ('dir /b /a-d "*.ps1" 2^>nul') do call :pick_ps1 "%%F"

if not defined PS1 goto :err_no_ps1
if not "%PS1COUNT%"=="1" goto :err_multi_ps1

set "PSEXE="
where powershell.exe >nul 2>nul && set "PSEXE=powershell.exe"
if not defined PSEXE if exist "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" set "PSEXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not defined PSEXE where pwsh.exe >nul 2>nul && set "PSEXE=pwsh.exe"
if not defined PSEXE goto :err_no_ps

rem STEP 1: strip NTFS Zone.Identifier (Mark of the Web) inside the .ps1
"%PSEXE%" -NoProfile -ExecutionPolicy Bypass -File "%PS1%" -UnblockOnly >nul 2>nul

rem STEP 2: launch the real PowerShell installer menu
"%PSEXE%" -NoProfile -ExecutionPolicy Bypass -File "%PS1%"
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" call :show_nonzero "%RC%"
pause
exit /b %RC%

:pick_ps1
set "PS1=%~dp0%~1"
set /a PS1COUNT+=1
exit /b 0

:show_nonzero
echo [INFO] The launcher exited with code %~1.
echo        Scroll up to read the messages above.
exit /b 0

:err_cd
echo.
echo [ERROR] Failed to enter the launcher folder.
echo         Please extract the archive to a shorter local path and try again.
echo.
pause
exit /b 1

:err_no_ps1
echo.
echo [ERROR] No .ps1 launcher found in this folder.
echo         Please make sure you extracted the WHOLE archive,
echo         not just this single file.
echo.
echo         Current folder:
cd
echo.
pause
exit /b 1

:err_multi_ps1
echo.
echo [ERROR] Found %PS1COUNT% .ps1 files in this folder; expected exactly 1.
echo         Please keep only the launcher that came with this package.
echo.
pause
exit /b 1

:err_no_ps
echo.
echo [ERROR] PowerShell was not found on this computer.
echo.
echo   Windows normally ships with it. If it is really missing,
echo   please install PowerShell 7 from:
echo     https://aka.ms/powershell
echo.
pause
exit /b 1
