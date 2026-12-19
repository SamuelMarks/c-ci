#!/bin/sh
#
# @file build_dos_watcom.sh
# @brief Cross-compiles and runs CTest on DOS (MS-DOS 4.0, MS-DOS 2.0, MS-DOS 1.25, FreeDOS) using OpenWatcom v2.
# @description
#   Incrementally configures and compiles the current CMake project (or
#   `CMAKE_PROJECT_DIR`) across `MSDOS_ARCHS` (`I86,I386` by default) in parallel
#   into per-repository `build_msdos_i86` and `build_msdos_i386` directories using
#   `Ninja` (when available) or `Watcom WMake` so `test-msdos` reuses the exact
#   build artifacts without recompiling, or delegates to `run_dos_watcom_matrix.sh`
#   when `--matrix`, `--test`, or `DOS_MATRIX_OS` is provided.
# @param $@ Optional `--matrix`/`--test` delegation flag or extra CMake configure arguments.
#
#   Copy-pasteable examples:
#     # Run opt-in MS-DOS matrix (MS-DOS 4.0, 2.0, 1.25 across I86 + I386) in Vagrant-free QEMU mode:
#     ./run_dos_watcom_matrix.sh --mode standalone --os msdos --arch I86,I386 --project .
#
#     # Run full matrix (FreeDOS + MS-DOS 4.0, 2.0, 1.25 across I86 + I386):
#     ./run_dos_watcom_matrix.sh --mode standalone --os all --arch I86,I386 --project c-str-span,c89stringutils

set -e

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

if [ "${1:-}" = "--matrix" ]; then
  shift
  exec "${SCRIPT_DIR}/run_dos_watcom_matrix.sh" "$@"
fi

if [ "${1:-}" = "--test" ]; then
  shift
  exec "${SCRIPT_DIR}/run_dos_watcom_matrix.sh" --mode standalone --os msdos --arch I86,I386 --project "${CMAKE_PROJECT_DIR:-.}" "$@"
fi

if [ -n "${DOS_MATRIX_OS:-}" ]; then
  exec "${SCRIPT_DIR}/run_dos_watcom_matrix.sh" "$@"
fi

SRC_DIR="${CMAKE_PROJECT_DIR:-$(pwd)}"
ARCH_TARGETS="${MSDOS_ARCHS:-${DOS_MATRIX_ARCH:-I86,I386}}"

if command -v ruby >/dev/null 2>&1; then
  EXTRA_FLAGS="${DOS_CMAKE_CONFIGURE_FLAGS:-}"
  for _arg in "$@"; do
    if [ -z "$EXTRA_FLAGS" ]; then
      EXTRA_FLAGS="$_arg"
    else
      EXTRA_FLAGS="${EXTRA_FLAGS} ${_arg}"
    fi
  done
  DOS_CMAKE_CONFIGURE_FLAGS="$EXTRA_FLAGS" ruby -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
    STDOUT.sync = true
    STDERR.sync = true
    src_dir     = ARGV[0]
    archs       = ARGV[1].split(",").map(&:strip).reject(&:empty?)
    base_dir    = ARGV[2]
    DosOpenWatcomCI.compile_dos_archs!(
      project_dir: src_dir,
      arch_list: archs,
      base_dir: base_dir,
      parallel: true
    )
  ' "$SRC_DIR" "$ARCH_TARGETS" "${SCRIPT_DIR}/vagrant/freedos"
  echo "OpenWatcom DOS incremental build (${ARCH_TARGETS}) completed successfully."
  exit 0
fi

WATCOM="${WATCOM:-${DOS_WATCOM_ROOT:-${SCRIPT_DIR}/vagrant/freedos/.watcom}}"
if [ ! -d "$WATCOM" ]; then
  echo "Error: OpenWatcom not found at ${WATCOM}" >&2
  exit 1
fi

echo "Setting up OpenWatcom environment at ${WATCOM}..."
export WATCOM
for _b in armo64 bino64 arml64 binl64 binl binnt64 binnt; do
  if [ -d "${WATCOM}/${_b}" ]; then
    PATH="${WATCOM}/${_b}:${WATCOM}/binw:${PATH}"
    break
  fi
done
export PATH
export INCLUDE="${WATCOM}/h"
export EDPATH="${WATCOM}/eddat"

echo "======================================================================"
echo "DOS OpenWatcom | Static Lib | ANSI"
echo "======================================================================"
BUILD_DIR="$(pwd)/build_msdos_i86"

cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G "Watcom WMake" -DCMAKE_SYSTEM_NAME=DOS -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=ON "$@"
cmake --build "$BUILD_DIR"

echo "OpenWatcom DOS build completed successfully."
