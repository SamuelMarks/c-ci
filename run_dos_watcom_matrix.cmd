@echo off
REM @file run_dos_watcom_matrix.cmd
REM @brief Windows batch wrapper for the OpenWatcom v2 Multi-DOS (FreeDOS, MS-DOS 4.0, 2.0, 1.25) CMake + CTest matrix.
setlocal

set "SCRIPT_DIR=%~dp0"
if "%SCRIPT_DIR:~-1%"=="\\" set "SCRIPT_DIR=%SCRIPT_DIR:~0,-1%"

where sh >nul 2>nul
if %ERRORLEVEL% equ 0 (
    sh "%SCRIPT_DIR%\\run_dos_watcom_matrix.sh" %*
    exit /b %ERRORLEVEL%
)

echo Error: POSIX sh is required to run run_dos_watcom_matrix.sh on Windows (e.g., via Git for Windows / MSYS2).
exit /b 1
