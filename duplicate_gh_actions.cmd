@echo off
REM @file duplicate_gh_actions.cmd
REM @brief Replicates core GitHub Actions Windows builds locally, plus MS-DOS when opted in.
REM @description
REM   Executes MSVC 2026, MSVC 2022, MSVC 2005, MinGW, and Cygwin builds sequentially,
REM   and runs the OpenWatcom + Bento/QEMU MS-DOS matrix only when `--msdos`,
REM   `MSDOS_TESTING=1`, or `msdos_testing: true` in `.github/workflows/*.yml` is present.
REM @param %* Optional CMake configure flags (or `--msdos` as first argument).
setlocal
set "VCPKG_INSTALLATION_ROOT="
set "VCPKG_ROOT=C:/Users/samue/repos/vcpkg"
set "RUN_MSDOS=0"
if /I "%~1"=="--msdos" (
    set "RUN_MSDOS=1"
    shift
)
if /I "%MSDOS_TESTING%"=="1" set "RUN_MSDOS=1"
if /I "%MSDOS_TESTING%"=="true" set "RUN_MSDOS=1"
if "%RUN_MSDOS%"=="0" (
    if exist ".github/workflows" (
        findstr /R /I /C:"^[ ]*msdos_testing:[ ]*true" ".github/workflows/*.yml" >nul 2>nul && set "RUN_MSDOS=1"
        findstr /R /I /C:"^[ ]*msdos_testing:[ ]*true" ".github/workflows/*.yaml" >nul 2>nul && set "RUN_MSDOS=1"
    )
)

call "%~dp0build_msvc2026.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
if errorlevel 1 goto :error
call "%~dp0build_msvc2022.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
if errorlevel 1 goto :error
call "%~dp0build_msvc2005.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
if errorlevel 1 goto :error
call "%~dp0build_mingw.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
if errorlevel 1 goto :error
call "%~dp0build_cygwin.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
if errorlevel 1 goto :error
if "%RUN_MSDOS%"=="1" (
    call "%~dp0run_dos_watcom_matrix.cmd" --mode standalone --os msdos --arch I86,I386 --project .
    if errorlevel 1 goto :error
)
exit /b 0
:error
exit /b 1
