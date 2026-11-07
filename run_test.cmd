@echo off
REM @file run_test.cmd
REM @brief Windows batch equivalent of run_test.sh for running the build-msvc-2005-wine pre-commit hook.
setlocal

if exist "%USERPROFILE%\\repos\\c-rest-framework" (
    cd /d "%USERPROFILE%\\repos\\c-rest-framework" || exit /b 1
) else if exist "..\\c-rest-framework" (
    cd /d "..\\c-rest-framework" || exit /b 1
) else (
    exit /b 1
)

pre-commit run build-msvc-2005-wine --all-files > pcout.txt 2>&1
echo Done
