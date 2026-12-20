#!/bin/sh
#
# @file build_msvc_wine.sh
# @brief Builds and tests CMake C projects with MSVC 2026 under an isolated per-project Wine prefix.
# @description
#   Derives a deterministic `<project_name>_<8char_sha256>` slug from the canonical
#   working directory (`realpath "$PWD"`), provisions a dedicated Copy-on-Write
#   `WINEPREFIX` under `${XDG_CACHE_HOME:-$HOME/.cache}/c-ci/wine/<slug>` so concurrent
#   pre-commit hooks across dozens of C repositories each run their own `wineserver`
#   without killing one another, configures Shared (`MDd`) and Static (`MTd`) builds,
#   and runs `ctest`.

set -e

SRC_DIR="$PWD"
BUILD_TYPE="${BUILD_TYPE:-Debug}"
PARALLEL_JOBS="${PARALLEL_JOBS:-4}"

#
# @function resolve_canonical_dir
# @description Resolves the physical canonical path of a directory (expanding symlinks).
# @param $1 Directory path to canonicalize.
# @return 0 and prints the resolved absolute path on stdout.
#
resolve_canonical_dir() {
  _target="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import os, sys; print(os.path.realpath(os.path.abspath(sys.argv[1])))' "$_target"
    return 0
  fi
  (CDPATH='' cd -P -- "$_target" && pwd)
}

#
# @function sha256_prefix8
# @description Computes the first 8 lowercase hex characters of the SHA-256 digest of `$1` (without trailing newline).
# @param $1 Input string to hash.
# @return 0 and prints the 8-character hex digest on stdout.
#
sha256_prefix8() {
  _input="$1"
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$_input" | shasum -a 256 | awk '{print substr($1, 1, 8)}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$_input" | sha256sum | awk '{print substr($1, 1, 8)}'
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest()[:8])' "$_input"
  else
    printf '%s' "$_input" | openssl dgst -sha256 | awk '{print substr($NF, 1, 8)}'
  fi
}

#
# @function sanitize_slug
# @description Normalizes an identifier to lowercase `[a-z0-9_]` matching Python and Ruby `repo_scope_slug`.
# @param $1 Raw identifier string.
# @param $2 Fallback value if sanitized result is empty (default `repo`).
# @return 0 and prints the sanitized identifier on stdout.
#
sanitize_slug() {
  _raw="$1"
  _fb="${2:-repo}"
  _clean="$(printf '%s' "$_raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_]/_/g; s/_+/_/g; s/^_+//; s/_+$//')"
  if [ -n "$_clean" ]; then
    printf '%s\n' "$_clean"
  else
    printf '%s\n' "$_fb"
  fi
}

#
# @function init_project_isolation
# @description Populates `C_CI_PROJECT_NAME`, `C_CI_CWD_HASH`, `C_CI_PROJECT_SLUG`, `C_CI_PORT_BASE`, and isolated `WINEPREFIX`.
# @param $1 Project source directory path.
# @return 0 after exporting per-project environment variables.
#
init_project_isolation() {
  _proj_dir="$1"
  _canon="$(resolve_canonical_dir "$_proj_dir")"
  _base_name="$(sanitize_slug "$(basename "$_canon")" "repo")"
  _short_base="$(printf '%s' "$_base_name" | cut -c1-24)"
  _hash8="$(sha256_prefix8 "$_canon")"

  if [ -n "${C_CI_PROJECT_SLUG:-}" ]; then
    _override_slug="$(sanitize_slug "$C_CI_PROJECT_SLUG" "")"
  else
    _override_slug=""
  fi

  export C_CI_PROJECT_NAME="$_base_name"
  export C_CI_CWD_HASH="$_hash8"
  if [ -n "$_override_slug" ]; then
    export C_CI_PROJECT_SLUG="$_override_slug"
  else
    export C_CI_PROJECT_SLUG="${_short_base}_${_hash8}"
  fi

  if [ -z "${C_CI_PORT_BASE:-}" ]; then
    _hash_dec="$(printf '%d' "0x${_hash8}")"
    _slot=$((_hash_dec % 1000))
    C_CI_PORT_BASE=$((20000 + (_slot * 20)))
  fi
  export C_CI_PORT_BASE
  export C_CI_TEST_PORT="${C_CI_TEST_PORT:-$C_CI_PORT_BASE}"
  export PORT_BASE="${PORT_BASE:-$C_CI_PORT_BASE}"

  _legacy_wp="${HOME}/.wine_cdd_c"
  _shared_wp=0
  case "${C_CI_SHARED_WINEPREFIX:-0}" in
    1|true|TRUE|yes|YES|on|ON) _shared_wp=1 ;;
  esac

  if [ "$_shared_wp" -eq 1 ]; then
    export WINEPREFIX="${WINEPREFIX:-$_legacy_wp}"
    ISOLATED_WINEPREFIX=0
  elif [ -n "${WINEPREFIX:-}" ] && [ "$WINEPREFIX" != "$_legacy_wp" ]; then
    export WINEPREFIX
    ISOLATED_WINEPREFIX=1
  else
    _wine_root="${C_CI_WINEPREFIX_ROOT:-${XDG_CACHE_HOME:-${HOME}/.cache}/c-ci/wine}"
    export WINEPREFIX="${_wine_root}/${C_CI_PROJECT_SLUG}"
    ISOLATED_WINEPREFIX=1
  fi
}

#
# @function cow_copy_entry
# @description Copies `$1` to `$2` preserving symlinks without dereferencing, using APFS `cp -cRP` or Linux `--reflink=auto` when supported.
# @param $1 Source file or directory path.
# @param $2 Destination path.
# @return 0 on successful copy.
#
cow_copy_entry() {
  _src="$1"
  _dst="$2"
  if cp -cRP "$_src" "$_dst" 2>/dev/null; then
    return 0
  fi
  if cp -a --reflink=auto "$_src" "$_dst" 2>/dev/null; then
    return 0
  fi
  cp -RP "$_src" "$_dst"
}

#
# @function clone_wine_seed_dir
# @description Clones `drive_c` and registry hives from a seed prefix into a staging directory with clean `dosdevices` links.
# @param $1 Source seed Wine prefix containing `drive_c` and `system.reg`.
# @param $2 Destination staging Wine prefix directory (must not exist yet).
# @return 0 after staging the cloned Wine prefix.
#
clone_wine_seed_dir() {
  _seed="$1"
  _stage="$2"
  mkdir -p "$_stage"
  cow_copy_entry "${_seed}/drive_c" "${_stage}/drive_c"
  for _reg in system.reg user.reg userdef.reg .update-timestamp; do
    if [ -f "${_seed}/${_reg}" ]; then
      cow_copy_entry "${_seed}/${_reg}" "${_stage}/${_reg}"
    fi
  done
  mkdir -p "${_stage}/dosdevices"
  ln -sf ../drive_c "${_stage}/dosdevices/c:"
  ln -sf / "${_stage}/dosdevices/z:"
}

#
# @function ensure_project_wineprefix
# @description Ensures the project's `WINEPREFIX` is initialized (via fast CoW clone or `wineboot`) and non-GUI crash settings are applied.
# @param None
# @return 0 when `WINEPREFIX` is ready.
#
ensure_project_wineprefix() {
  if [ -f "${WINEPREFIX}/.cci_wine_ready" ] && [ -f "${WINEPREFIX}/system.reg" ]; then
    if command -v wineserver >/dev/null 2>&1; then
      wineserver -p >/dev/null 2>&1 || true
    fi
    return 0
  fi

  _wp_parent="$(dirname "$WINEPREFIX")"
  mkdir -p "$_wp_parent"

  _seed_cand="${C_CI_WINEPREFIX_TEMPLATE:-}"
  if [ -z "$_seed_cand" ] && [ -f "${_wp_parent}/_template/system.reg" ] && [ -d "${_wp_parent}/_template/drive_c" ]; then
    _seed_cand="${_wp_parent}/_template"
  fi
  if [ -z "$_seed_cand" ] && [ -f "${HOME}/.wine_cdd_c/system.reg" ] && [ -d "${HOME}/.wine_cdd_c/drive_c" ]; then
    _seed_cand="${HOME}/.wine_cdd_c"
  fi

  if [ ! -f "${WINEPREFIX}/system.reg" ] && [ -n "$_seed_cand" ] && [ "$_seed_cand" != "$WINEPREFIX" ]; then
    _stage_wp="${WINEPREFIX}.tmp.$$"
    rm -rf "$_stage_wp"
    clone_wine_seed_dir "$_seed_cand" "$_stage_wp"
    if [ ! -e "$WINEPREFIX" ]; then
      mv "$_stage_wp" "$WINEPREFIX" 2>/dev/null || rm -rf "$_stage_wp"
    else
      rm -rf "$_stage_wp"
    fi
  fi

  mkdir -p "$WINEPREFIX"
  if command -v wineserver >/dev/null 2>&1; then
    wineserver -p >/dev/null 2>&1 || true
    if [ ! -f "${WINEPREFIX}/system.reg" ]; then
      wine wineboot -u || true
    fi
    wine reg add "HKCU\\Software\\Wine\\WineDbg" /v ShowCrashDialog /t REG_DWORD /d 0 /f >/dev/null 2>&1 || true
    wine reg add "HKCU\\Software\\Wine\\WineDbg" /v DontShowGui /t REG_DWORD /d 1 /f >/dev/null 2>&1 || true
    : > "${WINEPREFIX}/.cci_wine_ready"
  else
    echo "Warning: wineserver not found. Skipping wine initialization."
  fi
}

#
# @function cleanup_project_wineserver
# @description Shuts down the project-scoped `wineserver` on exit without touching any other project's Wine prefix.
# @param None
# @return 0 after cleanup.
#
cleanup_project_wineserver() {
  if [ "${ISOLATED_WINEPREFIX:-0}" -eq 1 ] && [ "${C_CI_KEEP_WINESERVER:-0}" != "1" ]; then
    if command -v wineserver >/dev/null 2>&1; then
      wineserver -k >/dev/null 2>&1 || true
    fi
  fi
}

#
# @function prepare_build_dir
# @description Ensures a build directory (or dangling symlink target) exists on disk.
# @param $1 Logical build directory path.
# @return 0 after ensuring directory exists.
#
prepare_build_dir() {
  _bdir="$1"
  if [ -L "$_bdir" ] && [ ! -d "$_bdir" ]; then
    mkdir -p "$(readlink "$_bdir")"
  else
    mkdir -p "$_bdir"
  fi
}

#
# @function configure_msvc_wine_variant
# @description Invokes `cmake` with MSVC-Wine toolchain flags and local sibling `FETCHCONTENT_SOURCE_DIR_*` overrides.
# @param $1 Build directory path.
# @param $2 `BUILD_SHARED_LIBS` value (`ON` or `OFF`).
# @param $3 `CMAKE_MSVC_RUNTIME_LIBRARY` value (`MultiThreadedDebugDLL` or `MultiThreadedDebug`).
# @param $@ Extra user CMake arguments forwarded from the CLI.
# @return 0 on successful CMake configuration.
#
configure_msvc_wine_variant() {
  _bdir="$1"
  _shared="$2"
  _crt="$3"
  shift 3

  set -- \
    -S "$SRC_DIR" \
    -B "$_bdir" \
    "-DCMAKE_BUILD_TYPE=${BUILD_TYPE}" \
    -DCMAKE_SYSTEM_NAME=Windows \
    -DCMAKE_C_COMPILER=cl \
    -DCMAKE_CXX_COMPILER=cl \
    -DCMAKE_MSVC_DEBUG_INFORMATION_FORMAT=Embedded \
    -DCMAKE_CROSSCOMPILING_EMULATOR=wine \
    "-DBUILD_SHARED_LIBS=${_shared}" \
    -DCMAKE_INTERPROCEDURAL_OPTIMIZATION=OFF \
    -DBUILD_TESTING=ON \
    "-DCMAKE_MSVC_RUNTIME_LIBRARY=${_crt}" \
    "$@"

  [ -d "../parson" ] && set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_PARSON=${SRC_DIR}/../parson"
  if [ -d "../c-abstract-http" ]; then
    set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_C-ABSTRACT-HTTP=${SRC_DIR}/../c-abstract-http" \
                "-DFETCHCONTENT_SOURCE_DIR_C_ABSTRACT_HTTP=${SRC_DIR}/../c-abstract-http"
  fi
  [ -d "../c89stringutils" ] && set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_C89STRINGUTILS=${SRC_DIR}/../c89stringutils"
  if [ -d "../cdd-c" ]; then
    set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_CDD-C=${SRC_DIR}/../cdd-c" \
                "-DFETCHCONTENT_SOURCE_DIR_CDD_C=${SRC_DIR}/../cdd-c"
  fi
  if [ -d "../c-str-span" ]; then
    set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_C-STR-SPAN=${SRC_DIR}/../c-str-span" \
                "-DFETCHCONTENT_SOURCE_DIR_C_STR_SPAN=${SRC_DIR}/../c-str-span"
  fi
  if [ -d "../c-orm" ]; then
    set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_C-ORM=${SRC_DIR}/../c-orm" \
                "-DFETCHCONTENT_SOURCE_DIR_C_ORM=${SRC_DIR}/../c-orm"
  fi
  if [ -d "../c-fs" ]; then
    set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_CFS=${SRC_DIR}/../c-fs" \
                "-DFETCHCONTENT_SOURCE_DIR_C_FS=${SRC_DIR}/../c-fs"
  fi
  if [ -d "../auto-win-msvc" ]; then
    set -- "$@" "-DFETCHCONTENT_SOURCE_DIR_AUTO_WIN_MSVC=${SRC_DIR}/../auto-win-msvc" \
                "-DFETCHCONTENT_SOURCE_DIR_AUTO-WIN-MSVC=${SRC_DIR}/../auto-win-msvc"
  fi

  cmake "$@"
}

#
# @function run_ctest_in_build_dir
# @description Computes `WINEPATH` including `_deps/*-build` DLL directories and runs `ctest` inside `$1`.
# @param $1 Target build directory.
# @return 0 when all CTest suites pass.
#
run_ctest_in_build_dir() {
  _bdir="$1"
  _extra_wp=""
  if [ -d "${_bdir}/_deps" ]; then
    for _dep in "${_bdir}"/_deps/*-build; do
      if [ -d "$_dep" ]; then
        _extra_wp="${_extra_wp};${_dep}"
      fi
    done
  fi
  (
    cd "$_bdir" || exit 1
    export WINEPATH="${_bdir}${_extra_wp};${MSVC_WINE_PATH}/bin/x64;${MSVC_WINE_PATH}/VC/Redist/MSVC/14.51.36231/debug_nonredist/x64/Microsoft.VC145.DebugCRT;${MSVC_WINE_PATH}/Windows Kits/10/bin/10.0.26100.0/x64/ucrt"
    ctest -C "$BUILD_TYPE" --output-on-failure --timeout 180
  )
}

init_project_isolation "$SRC_DIR"

if [ "${1:-}" = "--print-isolation" ]; then
  if [ "${2:-}" = "--bootstrap-wine" ]; then
    ensure_project_wineprefix
  fi
  printf 'C_CI_PROJECT_NAME=%s\n' "$C_CI_PROJECT_NAME"
  printf 'C_CI_CWD_HASH=%s\n' "$C_CI_CWD_HASH"
  printf 'C_CI_PROJECT_SLUG=%s\n' "$C_CI_PROJECT_SLUG"
  printf 'C_CI_PORT_BASE=%s\n' "$C_CI_PORT_BASE"
  printf 'WINEPREFIX=%s\n' "$WINEPREFIX"
  exit 0
fi

if [ -z "${MSVC_WINE_PATH:-}" ]; then
  if [ -d "${HOME}/my_msvc/bin/x64" ]; then
    MSVC_WINE_PATH="${HOME}/my_msvc"
  elif [ -d "${HOME}/my_msvc/opt/msvc/bin/x64" ]; then
    MSVC_WINE_PATH="${HOME}/my_msvc/opt/msvc"
  elif [ -d "/opt/msvc/bin/x64" ]; then
    MSVC_WINE_PATH="/opt/msvc"
  else
    MSVC_WINE_PATH="${HOME}/my_msvc"
  fi
fi

export PATH="${MSVC_WINE_PATH}/bin/x64:${PATH}"
export MVK_CONFIG_LOG_LEVEL=0
export WINEDEBUG=-all
export WINEDLLOVERRIDES="mscoree,mshtml=;winemac.drv=d;x11drv=d;explorer.exe=d;rpcss.exe=d;plugplay.exe=d"
export WINE_AUTO_INSTALL=0

trap 'cleanup_project_wineserver' EXIT INT TERM HUP
echo "Preparing isolated Wine prefix (${C_CI_PROJECT_SLUG}) at ${WINEPREFIX}..."
ensure_project_wineprefix

echo "======================================================================"
echo "MSVC-Wine (${C_CI_PROJECT_SLUG}) | Shared Lib (MDd) | LTO OFF | Multi-thread | RTCs"
echo "======================================================================"
SHARED_BUILD_DIR="${SRC_DIR}/build_msvc_wine_shared"
prepare_build_dir "$SHARED_BUILD_DIR"
configure_msvc_wine_variant "$SHARED_BUILD_DIR" "ON" "MultiThreadedDebugDLL" "$@"
cmake --build "$SHARED_BUILD_DIR" --config "$BUILD_TYPE" --parallel "$PARALLEL_JOBS"
run_ctest_in_build_dir "$SHARED_BUILD_DIR"

echo "======================================================================"
echo "MSVC-Wine (${C_CI_PROJECT_SLUG}) | Static Lib (MTd) | LTO OFF | Single-thread | RTC1"
echo "======================================================================"
STATIC_BUILD_DIR="${SRC_DIR}/build_msvc_wine_static"
prepare_build_dir "$STATIC_BUILD_DIR"
configure_msvc_wine_variant "$STATIC_BUILD_DIR" "OFF" "MultiThreadedDebug" "$@"
cmake --build "$STATIC_BUILD_DIR" --config "$BUILD_TYPE" --parallel "$PARALLEL_JOBS"
run_ctest_in_build_dir "$STATIC_BUILD_DIR"

echo "All MSVC-Wine variations completed successfully for ${C_CI_PROJECT_SLUG}."
