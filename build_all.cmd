@echo off
REM @file build_all.cmd
REM @brief Entry-point wrapper that runs all configured local builds in serial.
REM @description
REM   Delegates to `build_all_serial.cmd`, forwarding any CLI flags (such as `--msdos`).
REM @param %* Optional flags forwarded to `build_all_serial.cmd`.
call "%~dp0build_all_serial.cmd" %*
