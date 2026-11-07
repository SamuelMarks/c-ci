@echo off
REM @file fix_all.cmd
REM @brief Windows batch equivalent of fix_all.sh for removing legacy local MSVC scripts across sibling repositories.
setlocal

for %%R in (..\c-abstract-http ..\c-fs ..\c-orm ..\c-rest-framework ..\c-str-span ..\c89stringutils ..\cdd-c) do (
    if exist "%%R" (
        pushd "%%R"
        del /f /q build_msvc2005_wine.cmd build_msvc2026_wine.cmd 2>nul
        git rm --ignore-unmatch build_msvc2005_wine.cmd build_msvc2026_wine.cmd 2>nul
        git commit -m "Remove legacy local msvc scripts" 2>nul
        popd
    )
)
