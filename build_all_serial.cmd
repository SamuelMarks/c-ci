@echo off
REM @file build_all_serial.cmd
REM @brief Runs all standard Windows/Docker CMake builds sequentially, plus MS-DOS when opted in.
REM @description
REM   Executes MSVC (2005, 2022, 2026), MinGW, Cygwin, Ubuntu Docker, and Alpine Docker
REM   builds sequentially. Runs the OpenWatcom + Bento/QEMU MS-DOS matrix only when
REM   explicitly opted in via `--msdos`, `MSDOS_TESTING=1`, or `msdos_testing: true`
REM   in `.github/workflows/*.yml`.
REM @param %1 Optional `--msdos` flag to opt into MS-DOS testing for this run.
setlocal
set "RUN_MSDOS=0"
if /I "%~1"=="--msdos" set "RUN_MSDOS=1"
if /I "%MSDOS_TESTING%"=="1" set "RUN_MSDOS=1"
if /I "%MSDOS_TESTING%"=="true" set "RUN_MSDOS=1"
if "%RUN_MSDOS%"=="0" (
    if exist ".github/workflows" (
        findstr /R /I /C:"^[ ]*msdos_testing:[ ]*true" ".github/workflows/*.yml" >nul 2>nul && set "RUN_MSDOS=1"
        findstr /R /I /C:"^[ ]*msdos_testing:[ ]*true" ".github/workflows/*.yaml" >nul 2>nul && set "RUN_MSDOS=1"
    )
)

echo Running all builds in serial...
call "%~dp0build_msvc2005.cmd"
call "%~dp0build_msvc2022.cmd"
call "%~dp0build_msvc2026.cmd"
call "%~dp0build_mingw.cmd"
call "%~dp0build_cygwin.cmd"
call "%~dp0build_docker_ubuntu.cmd"
call "%~dp0build_docker_alpine.cmd"
if "%RUN_MSDOS%"=="1" (
    echo MS-DOS testing opted in; running OpenWatcom MS-DOS matrix...
    call "%~dp0run_dos_watcom_matrix.cmd" --mode standalone --os msdos --arch I86,I386 --project .
)
echo All serial builds completed.
