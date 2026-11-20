#!/bin/sh
#
# @file build_dos_watcom.sh
# @brief Cross-compiles and runs CTest on DOS (MS-DOS 4.0, MS-DOS 2.0, MS-DOS 1.25, FreeDOS) using OpenWatcom v2.
# @description
#   Configures and builds the current CMake project (or `CMAKE_PROJECT_DIR`)
#   with OpenWatcom v2 (`Watcom WMake`), or delegates to `run_dos_watcom_matrix.sh`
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
WATCOM="${WATCOM:-${DOS_WATCOM_ROOT:-${SCRIPT_DIR}/vagrant/freedos/.watcom}}"

if [ ! -d "${WATCOM}/h" ] && command -v ruby >/dev/null 2>&1; then
  WATCOM="$(ruby -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e 'puts DosOpenWatcomCI.ensure_host_openwatcom!(ARGV[0])' "${SCRIPT_DIR}/vagrant/freedos")"
fi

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
BUILD_DIR="$(pwd)/build_dos_watcom"

cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G "Watcom WMake" -DCMAKE_SYSTEM_NAME=DOS -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=ON "$@"

cmake --build "$BUILD_DIR"

echo "OpenWatcom DOS build completed successfully."
