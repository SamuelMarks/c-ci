@echo off
REM @file build_dos_watcom.cmd
REM @brief Cross-compiles and tests CMake projects on DOS (FreeDOS, MS-DOS 4.0, MS-DOS 2.0, MS-DOS 1.25) using OpenWatcom v2.
REM
REM Copy-pasteable multi-DOS CMake + CTest examples for `c-str-span` and `c89stringutils`:
REM   REM Full matrix across FreeDOS (I86, I386), MS-DOS 4.0 (I86), MS-DOS 2.0 (I86), and MS-DOS 1.25 (I86):
REM   call run_dos_watcom_matrix.cmd --os all --project c-str-span,c89stringutils
REM
REM   REM FreeDOS (16-bit Real Mode I86 and 32-bit Protected Mode I386):
REM   pushd vagrant\\freedos && set CMAKE_PROJECT_DIR=..\\..\\..\\c-str-span&& set DOS_TARGET_ARCH=I86&& vagrant provision --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\freedos && set CMAKE_PROJECT_DIR=..\\..\\..\\c-str-span&& set DOS_TARGET_ARCH=I386&& vagrant provision --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\freedos && set CMAKE_PROJECT_DIR=..\\..\\..\\c89stringutils&& set DOS_TARGET_ARCH=I86&& vagrant provision --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\freedos && set CMAKE_PROJECT_DIR=..\\..\\..\\c89stringutils&& set DOS_TARGET_ARCH=I386&& vagrant provision --provision-with cmake_ctest_example && popd
REM
REM   REM Microsoft MS-DOS 4.00, 2.0, and 1.25 (16-bit Real Mode I86):
REM   pushd vagrant\\msdos && set CMAKE_PROJECT_DIR=..\\..\\..\\c-str-span&& vagrant provision msdos_40 --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\msdos && set CMAKE_PROJECT_DIR=..\\..\\..\\c89stringutils&& vagrant provision msdos_40 --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\msdos && set CMAKE_PROJECT_DIR=..\\..\\..\\c-str-span&& vagrant provision msdos_20 --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\msdos && set CMAKE_PROJECT_DIR=..\\..\\..\\c89stringutils&& vagrant provision msdos_20 --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\msdos && set CMAKE_PROJECT_DIR=..\\..\\..\\c-str-span&& vagrant provision msdos_125 --provision-with cmake_ctest_example && popd
REM   pushd vagrant\\msdos && set CMAKE_PROJECT_DIR=..\\..\\..\\c89stringutils&& vagrant provision msdos_125 --provision-with cmake_ctest_example && popd
setlocal
set "SRC_DIR=%CD%\\"
set "SRC_DIR=%SRC_DIR:~0,-1%"

if "%~1"=="--matrix" (
    shift
    call "%~dp0run_dos_watcom_matrix.cmd" %1 %2 %3 %4 %5 %6 %7 %8 %9
    exit /b %ERRORLEVEL%
)

if not exist "C:\\usr\\WATCOM\\binnt" (
    echo Error: OpenWatcom not found at C:\\usr\\WATCOM
    exit /b 1
)

echo Setting up OpenWatcom environment...
set WATCOM=C:\\usr\\WATCOM
set PATH=%WATCOM%\\binnt;%WATCOM%\\binw;%PATH%
set INCLUDE=%WATCOM%\\h;%WATCOM%\\h\\nt
set EDPATH=%WATCOM%\\eddat

echo ======================================================================
echo DOS OpenWatcom ^| Static Lib ^| ANSI
echo ======================================================================
set "BUILD_DIR=%CD%\\build_dos_watcom"

cmake -S "%SRC_DIR%" -B "%BUILD_DIR%" -G "Watcom WMake" -DCMAKE_SYSTEM_NAME=DOS -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=ON %*
if errorlevel 1 exit /b 1

cmake --build "%BUILD_DIR%"
if errorlevel 1 exit /b 1

echo Build finished successfully. Run `run_dos_watcom_matrix.cmd` to execute CTest inside FreeDOS / MS-DOS VMs.
echo OpenWatcom DOS variation completed successfully.
