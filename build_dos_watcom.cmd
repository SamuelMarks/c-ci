@echo off
REM @file build_dos_watcom.cmd
REM @brief Cross-compiles and tests CMake projects on DOS (MS-DOS 4.0, MS-DOS 2.0, MS-DOS 1.25, FreeDOS) using OpenWatcom v2.
REM @description
REM   Configures and builds the current directory's CMake project using OpenWatcom v2
REM   (`Watcom WMake`), or delegates to `run_dos_watcom_matrix.cmd` when `--matrix`
REM   or `--test` is passed.
REM @param %* Optional `--matrix` / `--test` flag or extra CMake configure flags.
REM
REM Copy-pasteable multi-DOS CMake + CTest examples:
REM   REM Headless MS-DOS 4.0, 2.0, and 1.25 matrix (I86 + I386):
REM   call run_dos_watcom_matrix.cmd --mode standalone --os msdos --arch I86,I386 --project .
REM
REM   REM Full matrix across FreeDOS + MS-DOS 4.0, 2.0, 1.25 (I86 + I386):
REM   call run_dos_watcom_matrix.cmd --mode standalone --os all --arch I86,I386 --project c-str-span,c89stringutils
setlocal
set "SRC_DIR=%CD%"

if "%~1"=="--matrix" (
    shift
    call "%~dp0run_dos_watcom_matrix.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
    exit /b %ERRORLEVEL%
)

if "%~1"=="--test" (
    shift
    call "%~dp0run_dos_watcom_matrix.cmd" --mode standalone --os msdos --arch I86,I386 --project . %1 %2 %3 %4 %5 %6 %7 %8 %9
    exit /b %ERRORLEVEL%
)

where ruby >nul 2>nul
if %ERRORLEVEL% equ 0 (
    set "DOS_CMAKE_CONFIGURE_FLAGS=%*"
    ruby -r"%~dp0vagrant/dos_openwatcom_ci" -e "STDOUT.sync=true; archs=(ENV['MSDOS_ARCHS'] || ENV['DOS_MATRIX_ARCH'] || 'I86,I386').split(','); DosOpenWatcomCI.compile_dos_archs!(project_dir: ARGV[0], arch_list: archs, base_dir: ARGV[1], parallel: true)" "%SRC_DIR%" "%~dp0vagrant/freedos"
    exit /b %ERRORLEVEL%
)

if defined WATCOM (
    if exist "%WATCOM%/binnt64" (
        set "OW_BIN=%WATCOM%/binnt64"
    ) else if exist "%WATCOM%/binnt" (
        set "OW_BIN=%WATCOM%/binnt"
    )
)
if not defined OW_BIN (
    if exist "C:/WATCOM/binnt64" (
        set "WATCOM=C:/WATCOM"
        set "OW_BIN=C:/WATCOM/binnt64"
    ) else if exist "C:/WATCOM/binnt" (
        set "WATCOM=C:/WATCOM"
        set "OW_BIN=C:/WATCOM/binnt"
    ) else if exist "C:/usr/WATCOM/binnt64" (
        set "WATCOM=C:/usr/WATCOM"
        set "OW_BIN=C:/usr/WATCOM/binnt64"
    ) else if exist "C:/usr/WATCOM/binnt" (
        set "WATCOM=C:/usr/WATCOM"
        set "OW_BIN=C:/usr/WATCOM/binnt"
    ) else (
        echo Error: OpenWatcom not found at WATCOM, C:/WATCOM, or C:/usr/WATCOM
        exit /b 1
    )
)

echo Setting up OpenWatcom environment at %WATCOM%...
set "PATH=%OW_BIN%;%WATCOM%/binw;%PATH%"
set "INCLUDE=%WATCOM%/h"
set "EDPATH=%WATCOM%/eddat"

echo ======================================================================
echo DOS OpenWatcom ^| Static Lib ^| ANSI
echo ======================================================================
set "BUILD_DIR=%CD%/build_msdos_i86"

cmake -S "%SRC_DIR%" -B "%BUILD_DIR%" -G "Watcom WMake" -DCMAKE_SYSTEM_NAME=DOS -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=ON %*
if errorlevel 1 exit /b 1

cmake --build "%BUILD_DIR%"
if errorlevel 1 exit /b 1

echo Build finished successfully. Run `run_dos_watcom_matrix.cmd` to execute CTest inside MS-DOS / FreeDOS VMs.
echo OpenWatcom DOS variation completed successfully.
