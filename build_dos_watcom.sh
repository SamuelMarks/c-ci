#!/bin/sh
#
# @file build_dos_watcom.sh
# @brief Cross-compiles and runs CTest on DOS (FreeDOS, MS-DOS 4.0, MS-DOS 2.0, MS-DOS 1.25) using OpenWatcom v2.
# @description
#   Configures and builds the current CMake project (or the specified
#   `CMAKE_PROJECT_DIR`) with OpenWatcom v2 (`Watcom WMake`), or delegates to
#   `run_dos_watcom_matrix.sh` when `--matrix` or `DOS_MATRIX_OS` is provided.
#
#   Copy-pasteable examples for `c-str-span` and `c89stringutils`:
#     # Run full matrix (FreeDOS I86+I386, MS-DOS 4.0 I86, MS-DOS 2.0 I86, MS-DOS 1.25 I86):
#     ./run_dos_watcom_matrix.sh --os all --project c-str-span,c89stringutils
#
#     # FreeDOS (16-bit I86 & 32-bit I386):
#     (cd vagrant/freedos && CMAKE_PROJECT_DIR=../../../c-str-span DOS_TARGET_ARCH=I86 vagrant provision --provision-with cmake_ctest_example)
#     (cd vagrant/freedos && CMAKE_PROJECT_DIR=../../../c-str-span DOS_TARGET_ARCH=I386 vagrant provision --provision-with cmake_ctest_example)
#     (cd vagrant/freedos && CMAKE_PROJECT_DIR=../../../c89stringutils DOS_TARGET_ARCH=I86 vagrant provision --provision-with cmake_ctest_example)
#     (cd vagrant/freedos && CMAKE_PROJECT_DIR=../../../c89stringutils DOS_TARGET_ARCH=I386 vagrant provision --provision-with cmake_ctest_example)
#
#     # Microsoft MS-DOS 4.00, 2.0, and 1.25 (16-bit I86):
#     (cd vagrant/msdos && CMAKE_PROJECT_DIR=../../../c-str-span vagrant provision msdos_40 --provision-with cmake_ctest_example)
#     (cd vagrant/msdos && CMAKE_PROJECT_DIR=../../../c89stringutils vagrant provision msdos_40 --provision-with cmake_ctest_example)
#     (cd vagrant/msdos && CMAKE_PROJECT_DIR=../../../c-str-span vagrant provision msdos_20 --provision-with cmake_ctest_example)
#     (cd vagrant/msdos && CMAKE_PROJECT_DIR=../../../c89stringutils vagrant provision msdos_20 --provision-with cmake_ctest_example)
#     (cd vagrant/msdos && CMAKE_PROJECT_DIR=../../../c-str-span vagrant provision msdos_125 --provision-with cmake_ctest_example)
#     (cd vagrant/msdos && CMAKE_PROJECT_DIR=../../../c89stringutils vagrant provision msdos_125 --provision-with cmake_ctest_example)

set -e

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

if [ "${1:-}" = "--matrix" ]; then
  shift
  exec "${SCRIPT_DIR}/run_dos_watcom_matrix.sh" "$@"
fi

if [ -n "${DOS_MATRIX_OS:-}" ]; then
  exec "${SCRIPT_DIR}/run_dos_watcom_matrix.sh" "$@"
fi

SRC_DIR="${CMAKE_PROJECT_DIR:-$(pwd)}"
WATCOM="${WATCOM:-${SCRIPT_DIR}/vagrant/freedos/.watcom}"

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
