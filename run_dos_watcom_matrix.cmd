@echo off
REM @file run_dos_watcom_matrix.cmd
REM @brief Windows batch wrapper for the OpenWatcom v2 Multi-DOS (MS-DOS 4.0, 2.0, 1.25, FreeDOS) CMake + CTest matrix.
REM @description
REM   Forwards all CLI options (--os, --project, --arch, --mode, --bento-dir)
REM   to run_dos_watcom_matrix.sh via POSIX sh (Git for Windows / MSYS2).
REM @param %* Optional matrix CLI flags forwarded directly to run_dos_watcom_matrix.sh.
setlocal

where sh >nul 2>nul
if %ERRORLEVEL% equ 0 (
    sh "%~dp0run_dos_watcom_matrix.sh" %*
    exit /b %ERRORLEVEL%
)

echo Error: POSIX sh is required to run run_dos_watcom_matrix.sh on Windows (e.g., via Git for Windows / MSYS2).
exit /b 1
