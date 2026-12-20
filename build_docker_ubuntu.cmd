@echo off
REM @file build_docker_ubuntu.cmd
REM @brief Builds and tests the current CMake project inside an isolated per-project Ubuntu Docker container.
REM @description
REM   Derives a deterministic `<project_name>_<8char_sha256>` slug and `C_CI_PORT_BASE`
REM   from `%CD%`, tags the Docker image and container with that project slug so multiple
REM   repositories and git worktrees run concurrently without container name collisions,
REM   keeps temporary runner scripts out of `SRC_DIR`, and isolates container `vcpkg`
REM   bootstrapping from the read-only host `vcpkg` checkout.
REM @param %* Optional extra CMake configure arguments forwarded to each matrix profile.
setlocal enabledelayedexpansion

set "SRC_DIR=%CD%\"
set "SRC_DIR=!SRC_DIR:~0,-1!"

for /f "usebackq tokens=1,2" %%a in (`powershell -NoProfile -Command "$p = (Resolve-Path -LiteralPath '.').Path; $b = [System.IO.Path]::GetFileName($p).ToLower() -replace '[^a-z0-9_]', '_' -replace '_+', '_'; $b = $b.Trim('_'); if (-not $b) { $b = 'repo' }; if ($b.Length -gt 24) { $b = $b.Substring(0, 24) }; $sha = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($p))).Replace('-', '').ToLower().Substring(0, 8); $slot = [Convert]::ToUInt64($sha, 16) %% 1000; $port = 20000 + ($slot * 20); Write-Output \"$($b)_$($sha) $port\""`) do (
    set "PROJECT_SLUG=%%a"
    set "PORT_BASE=%%b"
)
if not defined PROJECT_SLUG set "PROJECT_SLUG=repo_00000000"
if not defined PORT_BASE set "PORT_BASE=20000"

set "IMAGE_NAME=!PROJECT_SLUG!_ubuntu"
set "CONTAINER_NAME=!PROJECT_SLUG!_ubuntu_!RANDOM!"
set "STAGE_DIR=%TEMP%\cci_docker_!PROJECT_SLUG!_!RANDOM!"
mkdir "!STAGE_DIR!" 2>nul

echo Building image !IMAGE_NAME!...
docker build -t !IMAGE_NAME! -f "%~dp0ubuntu.Dockerfile" "!SRC_DIR!"
set BUILD_ERR=!ERRORLEVEL!
if !BUILD_ERR! neq 0 goto :cleanup

echo Generating isolated run script in !STAGE_DIR!...
set "RUN_SCRIPT=!STAGE_DIR!\run_ubuntu_tests.sh"
(
echo set -e
echo rm -rf /workspace_build/build_linux_*
echo export BUILD_TYPE="Debug"
echo echo "Setting up container-local VCPKG from read-only host cache..."
echo mkdir -p /tmp/vcpkg
echo cp -a /vcpkg_host/. /tmp/vcpkg/
echo if [ ! -x /tmp/vcpkg/vcpkg ]; then
echo   /tmp/vcpkg/bootstrap-vcpkg.sh -disableMetrics
echo fi
echo export VCPKG_ROOT=/tmp/vcpkg
echo export VCPKG_INSTALLATION_ROOT=/tmp/vcpkg
echo.
echo echo "======================================================================"
echo echo "Linux GCC | Shared Lib | Unicode | Multi-thread | LTO OFF | Vcpkg"
echo echo "======================================================================"
echo export CC=gcc
echo export CXX=g++
echo cmake -S /workspace_src -B /workspace_build/build_linux_gcc_shared -DCMAKE_BUILD_TYPE="${BUILD_TYPE}" -DBUILD_SHARED_LIBS=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DCDD_CHARSET=UNICODE -DCDD_THREADING=ON -DCDD_DEPS=VCPKG -DBUILD_TESTING=ON -DCDD_MSVC_RTC=OFF -DCMAKE_TOOLCHAIN_FILE=${VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake %*
echo cmake --build /workspace_build/build_linux_gcc_shared --config "${BUILD_TYPE}" --parallel 4
echo cd /workspace_build/build_linux_gcc_shared ^&^& ctest -C "${BUILD_TYPE}" --output-on-failure
echo cd /workspace_build/build_linux_gcc_shared ^&^& ctest -T memcheck --output-on-failure
echo cd /workspace_build
echo.
echo echo "======================================================================"
echo echo "Linux GCC | Static Lib | ANSI | Single-thread | LTO ON | FetchContent"
echo echo "======================================================================"
echo export CC=gcc
echo export CXX=g++
echo cmake -S /workspace_src -B /workspace_build/build_linux_gcc_static -DCMAKE_BUILD_TYPE="${BUILD_TYPE}" -DBUILD_SHARED_LIBS=OFF -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON -DCDD_CHARSET=ANSI -DCDD_THREADING=OFF -DCDD_DEPS=FETCHCONTENT -DBUILD_TESTING=ON -DCDD_MSVC_RTC=OFF %*
echo cmake --build /workspace_build/build_linux_gcc_static --config "${BUILD_TYPE}" --parallel 4
echo cd /workspace_build/build_linux_gcc_static ^&^& ctest -C "${BUILD_TYPE}" --output-on-failure
echo cd /workspace_build/build_linux_gcc_static ^&^& ctest -T memcheck --output-on-failure
echo cd /workspace_build
echo.
echo echo "======================================================================"
echo echo "Linux Clang | Static Lib | ANSI | Single-thread | LTO ON | System"
echo echo "======================================================================"
echo export CC=clang
echo export CXX=clang++
echo cmake -S /workspace_src -B /workspace_build/build_linux_clang_static -DCMAKE_BUILD_TYPE="${BUILD_TYPE}" -DBUILD_SHARED_LIBS=OFF -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=ON -DCDD_CHARSET=ANSI -DCDD_THREADING=OFF -DCDD_DEPS=SYSTEM -DBUILD_TESTING=ON -DCDD_MSVC_RTC=OFF %*
echo cmake --build /workspace_build/build_linux_clang_static --config "${BUILD_TYPE}" --parallel 4
echo cd /workspace_build/build_linux_clang_static ^&^& ctest -C "${BUILD_TYPE}" --output-on-failure
echo cd /workspace_build/build_linux_clang_static ^&^& ctest -T memcheck --output-on-failure
echo cd /workspace_build
echo.
echo echo "======================================================================"
echo echo "Linux Clang | Shared Lib | Unicode | Multi-thread | LTO OFF | Vcpkg"
echo echo "======================================================================"
echo export CC=clang
echo export CXX=clang++
echo cmake -S /workspace_src -B /workspace_build/build_linux_clang_shared -DCMAKE_BUILD_TYPE="${BUILD_TYPE}" -DBUILD_SHARED_LIBS=ON -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF -DCDD_CHARSET=UNICODE -DCDD_THREADING=ON -DCDD_DEPS=VCPKG -DBUILD_TESTING=ON -DCDD_MSVC_RTC=OFF -DCMAKE_TOOLCHAIN_FILE=${VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake %*
echo cmake --build /workspace_build/build_linux_clang_shared --config "${BUILD_TYPE}" --parallel 4
echo cd /workspace_build/build_linux_clang_shared ^&^& ctest -C "${BUILD_TYPE}" --output-on-failure
echo cd /workspace_build/build_linux_clang_shared ^&^& ctest -T memcheck --output-on-failure
echo cd /workspace_build
) > "!RUN_SCRIPT!"

set "HOST_VCPKG=%VCPKG_ROOT%"
if not defined HOST_VCPKG set "HOST_VCPKG=C:/Users/samue/repos/vcpkg"

echo Running container !CONTAINER_NAME! (port base !PORT_BASE!)...
docker run --name !CONTAINER_NAME! -e "C_CI_PROJECT_SLUG=!PROJECT_SLUG!" -e "C_CI_PORT_BASE=!PORT_BASE!" -e "C_CI_TEST_PORT=!PORT_BASE!" -v "%CD%:/workspace_build" -v "!SRC_DIR!:/workspace_src" -v "!STAGE_DIR!:/cci_run:ro" -v "!HOST_VCPKG!:/vcpkg_host:ro" !IMAGE_NAME! bash -c "tr -d '\r' < /cci_run/run_ubuntu_tests.sh | bash"
set RUN_ERR=!ERRORLEVEL!

:cleanup
echo Cleaning up container !CONTAINER_NAME! and staging dir !STAGE_DIR!...
docker rm -f !CONTAINER_NAME! 2>nul
if exist "!STAGE_DIR!" rmdir /s /q "!STAGE_DIR!" 2>nul

if !BUILD_ERR! neq 0 exit /b !BUILD_ERR!
if !RUN_ERR! neq 0 exit /b !RUN_ERR!
echo Ubuntu variations completed successfully for !PROJECT_SLUG!.
exit /b 0
