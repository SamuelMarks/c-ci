@echo off
REM @file build_msvc2026_wine.cmd
REM @brief Windows batch build-and-test runner for the MSVC 2026 shared profile with concurrency-safe Ninja staging.
REM @description
REM   Configures the MSVC 2026 environment, atomically stages `ninja.exe` via an
REM   isolated `%TEMP%` directory if missing so concurrent multi-repo runs never clobber
REM   `%~dp0ninja-bin\ninja.exe`, writes helper scripts inside `BUILD_DIR`, and runs CTest.
REM @param %* Optional extra CMake configure flags forwarded to `cmake -S`.
setlocal EnableDelayedExpansion
set "SRC_DIR=%CD%\"
set "SRC_DIR=%SRC_DIR:~0,-1%"
set "BUILD_TYPE=Debug"

call "%~dp0vcvarsalls2026_wine.cmd"
if errorlevel 1 exit /b 1

where ninja.exe >nul 2>nul
if errorlevel 1 (
    if not exist "%~dp0ninja-bin\ninja.exe" (
        set "NINJA_TMP=%TEMP%\cci_ninja_!RANDOM!_!RANDOM!"
        mkdir "!NINJA_TMP!" 2>nul
        mkdir "%~dp0ninja-bin" 2>nul
        echo Ninja not found in PATH. Staging ninja-win.zip in !NINJA_TMP!...
        powershell -NoProfile -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; Invoke-WebRequest -Uri 'https://github.com/ninja-build/ninja/releases/download/v1.11.1/ninja-win.zip' -OutFile '!NINJA_TMP!\ninja-win.zip'; Expand-Archive -Path '!NINJA_TMP!\ninja-win.zip' -DestinationPath '!NINJA_TMP!' -Force"
        if not exist "%~dp0ninja-bin\ninja.exe" (
            move /Y "!NINJA_TMP!\ninja.exe" "%~dp0ninja-bin\ninja.exe" >nul 2>nul
        )
        rmdir /s /q "!NINJA_TMP!" 2>nul
    )
    set "PATH=%~dp0ninja-bin;%PATH%"
)

echo ======================================================================
echo Win MSVC 2026 (Native Equivalent) ^| Shared Lib (MD) ^| Unicode ^| LTO OFF ^| FetchContent
echo ======================================================================
set "BUILD_DIR=%SRC_DIR%\build_msvc2026_wine_shared"
mkdir "%BUILD_DIR%" 2>nul
set "CALL_SCRIPT=%BUILD_DIR%\cmake_call.cmd"

echo @echo off> "%CALL_SCRIPT%"
echo set "FETCH_ARGS=">> "%CALL_SCRIPT%"
if exist "..\parson" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_PARSON="%SRC_DIR%\..\parson">> "%CALL_SCRIPT%"
if exist "..\c-abstract-http" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_C-ABSTRACT-HTTP="%SRC_DIR%\..\c-abstract-http" -DFETCHCONTENT_SOURCE_DIR_C_ABSTRACT_HTTP="%SRC_DIR%\..\c-abstract-http">> "%CALL_SCRIPT%"
if exist "..\c89stringutils" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_C89STRINGUTILS="%SRC_DIR%\..\c89stringutils">> "%CALL_SCRIPT%"
if exist "..\cdd-c" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_CDD-C="%SRC_DIR%\..\cdd-c" -DFETCHCONTENT_SOURCE_DIR_CDD_C="%SRC_DIR%\..\cdd-c">> "%CALL_SCRIPT%"
if exist "..\c-str-span" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_C-STR-SPAN="%SRC_DIR%\..\c-str-span" -DFETCHCONTENT_SOURCE_DIR_C_STR_SPAN="%SRC_DIR%\..\c-str-span">> "%CALL_SCRIPT%"
if exist "..\c-orm" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_C-ORM="%SRC_DIR%\..\c-orm" -DFETCHCONTENT_SOURCE_DIR_C_ORM="%SRC_DIR%\..\c-orm">> "%CALL_SCRIPT%"
if exist "..\c-fs" echo set FETCH_ARGS=%%FETCH_ARGS%% -DFETCHCONTENT_SOURCE_DIR_CFS="%SRC_DIR%\..\c-fs" -DFETCHCONTENT_SOURCE_DIR_C_FS="%SRC_DIR%\..\c-fs">> "%CALL_SCRIPT%"

echo cmake -S "%SRC_DIR%" -B "%BUILD_DIR%" -G "NMake Makefiles" -DCMAKE_BUILD_TYPE=%BUILD_TYPE% -DBUILD_SHARED_LIBS=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DCDD_CHARSET=UNICODE -DCDD_THREADING=ON -DCDD_DEPS=FETCHCONTENT -DBUILD_TESTING=ON -DCDD_MSVC_RTC=OFF -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL -DFETCHCONTENT_UPDATES_DISCONNECTED=ON %%FETCH_ARGS%% %%*>> "%CALL_SCRIPT%"

call "%CALL_SCRIPT%" %*
if errorlevel 1 goto :fail
cmake --build "%BUILD_DIR%" --config "%BUILD_TYPE%"
if errorlevel 1 goto :fail

set "EXTRA_PATH="
if exist "%BUILD_DIR%\_deps" (
    for /d %%D in ("%BUILD_DIR%\_deps\*-build") do (
        set "EXTRA_PATH=!EXTRA_PATH!;%%D"
    )
)
set "PATH=%BUILD_DIR%;!EXTRA_PATH!;%PATH%"

pushd "%BUILD_DIR%"
ctest -C "%BUILD_TYPE%" --output-on-failure
if errorlevel 1 (
    popd
    goto :fail
)
popd

echo MSVC 2026 (Native Equivalent) variation completed successfully.
exit /b 0

:fail
echo Build failed.
exit /b 1
