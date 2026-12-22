#!/bin/sh
#
# @file run_dos_watcom_matrix.sh
# @brief Automates the OpenWatcom v2 + CMake + CTest build-and-test matrix across MS-DOS (4.00, 2.0, 1.25) and FreeDOS.
# @description
#   Compiles each requested `(project, arch)` once incrementally (using parallel
#   `Ninja` builds inside isolated per-repository `build_msdos_<arch>` directories),
#   uploads test binaries (with per-VM upload deduplication via `SERGET.COM` over
#   isolated Unix domain serial sockets or lockfile-reserved TCP ports), and executes
#   CTest concurrently across four DOS operating systems:
#     - Microsoft MS-DOS 4.00 (`bento/msdos-4.0`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via `DOS32A.EXE`)
#     - Microsoft MS-DOS 2.00 (`bento/msdos-2.0`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via patched `DOS32A.EXE`)
#     - Microsoft MS-DOS 1.25 (`bento/msdos-1.25`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via patched `DOS32A.EXE`)
#     - FreeDOS 1.3 (`bento/freedos`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via `DOS32A.EXE`)
#
#   Supports both Vagrant orchestration mode (`--mode vagrant`, with automatic
#   per-repo VM, `.vagrant`, and port isolation by default; set `DOS_VAGRANT_PER_REPO=0`
#   to share global VMs) and Vagrant-free headless QEMU mode (`--mode standalone`,
#   running OS VMs in parallel by default).

set -e

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
OS_LIST="${DOS_MATRIX_OS:-all}"
PROJECT_LIST="${DOS_MATRIX_PROJECTS:-auto}"
ARCH_LIST="${DOS_MATRIX_ARCH:-all}"
RUN_MODE="${DOS_MATRIX_MODE:-vagrant}"
BENTO_DIR_ARG="${BENTO_DIR:-}"
PARALLEL_VMS="${DOS_PARALLEL_VMS:-1}"
SMOKE_VM=""

#
# @function usage
# @description Prints command-line usage instructions to standard output.
# @param None
# @return 0 on completion.
#
usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Automates OpenWatcom v2 CMake + CTest verification across MS-DOS (4.0, 2.0, 1.25) and FreeDOS.

Options:
  --os <list>          Comma-separated OS targets: msdos-4.0,msdos-2.0,msdos-1.25,freedos, msdos, or all (default: all)
  --project <list>     Comma-separated project paths or names, or auto/all (default: auto)
  --arch <list>        Comma-separated architectures: I86,I386, or all (default: all)
  --mode <mode>        Execution mode: vagrant or standalone (default: vagrant)
  --bento-dir <path>   Path to bento repository checkout (default: \$BENTO_DIR or ../bento)
  --parallel-vms       Run standalone OS VMs in parallel (default)
  --serial-vms         Run standalone OS VMs sequentially
  --smoke-vm <os>      Boot and tear down a single standalone DOS VM to verify QEMU readiness
  -h, --help           Show this help message and exit

Environment Variables:
  DOS_MATRIX_OS        Same as --os
  DOS_MATRIX_PROJECTS  Same as --project
  DOS_MATRIX_ARCH      Same as --arch
  DOS_MATRIX_MODE      Same as --mode
  DOS_PARALLEL_VMS     Set to 0 to disable parallel VM execution in standalone mode
  DOS_VAGRANT_PER_REPO Per-repo Vagrant VM/state/port isolation (default: 1; set 0 to disable)
  BENTO_DIR            Same as --bento-dir
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --os)
      OS_LIST="$2"
      shift 2
      ;;
    --os=*)
      OS_LIST="${1#*=}"
      shift
      ;;
    --project|--projects)
      PROJECT_LIST="$2"
      shift 2
      ;;
    --project=*|--projects=*)
      PROJECT_LIST="${1#*=}"
      shift
      ;;
    --arch)
      ARCH_LIST="$2"
      shift 2
      ;;
    --arch=*)
      ARCH_LIST="${1#*=}"
      shift
      ;;
    --mode)
      RUN_MODE="$2"
      shift 2
      ;;
    --mode=*)
      RUN_MODE="${1#*=}"
      shift
      ;;
    --bento-dir)
      BENTO_DIR_ARG="$2"
      shift 2
      ;;
    --bento-dir=*)
      BENTO_DIR_ARG="${1#*=}"
      shift
      ;;
    --parallel-vms)
      PARALLEL_VMS="1"
      shift
      ;;
    --serial-vms)
      PARALLEL_VMS="0"
      shift
      ;;
    --smoke-vm)
      SMOKE_VM="$2"
      shift 2
      ;;
    --smoke-vm=*)
      SMOKE_VM="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$OS_LIST" in
  all)
    OS_LIST="freedos,msdos-4.0,msdos-2.0,msdos-1.25"
    ;;
  msdos)
    OS_LIST="msdos-4.0,msdos-2.0,msdos-1.25"
    ;;
esac

if [ "$PROJECT_LIST" = "auto" ]; then
  if [ -n "${CMAKE_PROJECT_DIR:-}" ]; then
    PROJECT_LIST="$CMAKE_PROJECT_DIR"
  elif [ -f "./CMakeLists.txt" ]; then
    PROJECT_LIST="."
  else
    PROJECT_LIST="c-str-span,c89stringutils"
  fi
elif [ "$PROJECT_LIST" = "all" ]; then
  PROJECT_LIST="c-str-span,c89stringutils"
fi

if [ "$ARCH_LIST" = "all" ]; then
  ARCH_LIST="I86,I386"
fi

RUBY_BIN="ruby"
if [ "$RUN_MODE" = "vagrant" ] && [ -x "/opt/vagrant/embedded/bin/ruby" ]; then
  RUBY_BIN="/opt/vagrant/embedded/bin/ruby"
elif ! command -v ruby >/dev/null 2>&1 && [ -x "/opt/vagrant/embedded/bin/ruby" ]; then
  RUBY_BIN="/opt/vagrant/embedded/bin/ruby"
fi

#
# @function resolve_bento_dir
# @description Resolves the sibling or explicit `bento` repository path containing `msdos-builder.sh`.
# @param $1 Optional explicit `bento` directory override.
# @return 0 and prints the resolved path on success; 1 on failure.
#
resolve_bento_dir() {
  _cand="$1"
  for _d in "$_cand" "${SCRIPT_DIR}/../bento" "${SCRIPT_DIR}/../../bento" "${SCRIPT_DIR}/../../../bento"; do
    if [ -n "$_d" ] && [ -f "${_d}/msdos-builder.sh" ]; then
      (CDPATH='' cd -- "$_d" && pwd)
      return 0
    fi
  done
  echo "Error: Could not locate bento repository (msdos-builder.sh). Pass --bento-dir <path> or set BENTO_DIR." >&2
  return 1
}

RESOLVED_BENTO_DIR="$(resolve_bento_dir "$BENTO_DIR_ARG")"
export BENTO_DIR="$RESOLVED_BENTO_DIR"
export DOS_SESSION_OWNER_PID="$$"
export DOS_PARALLEL_VMS="$PARALLEL_VMS"

#
# @function resolve_project_dir
# @description Resolves a project name (`c-str-span`, `c89stringutils`, or a filesystem path) to an absolute directory.
# @param $1 Project identifier or relative/absolute directory path.
# @return 0 and prints the resolved directory path on success; 1 on failure.
#
resolve_project_dir() {
  _proj="$1"
  if [ -d "$_proj" ]; then
    (CDPATH='' cd -- "$_proj" && pwd)
    return 0
  fi
  if [ -d "${SCRIPT_DIR}/../${_proj}" ]; then
    (CDPATH='' cd -- "${SCRIPT_DIR}/../${_proj}" && pwd)
    return 0
  fi
  if [ -d "${SCRIPT_DIR}/../../../${_proj}" ]; then
    (CDPATH='' cd -- "${SCRIPT_DIR}/../../../${_proj}" && pwd)
    return 0
  fi
  echo "Error: Could not resolve project directory for '${_proj}'" >&2
  return 1
}

MATRIX_SLUG="$("$RUBY_BIN" -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e 'puts DosOpenWatcomCI.repo_scope_slug(ENV["CMAKE_PROJECT_DIR"] || Dir.pwd)' 2>/dev/null || printf 'repo')"
SUMMARY_FILE="$(mktemp "${TMPDIR:-/tmp}/dos_matrix_${MATRIX_SLUG}_summary.XXXXXX")"
SESSION_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dos_matrix_${MATRIX_SLUG}_vms.XXXXXX")"
_CLEANED_UP=0

#
# @function stop_standalone_vm
# @description Terminates an ephemeral headless QEMU VM tracked by a session JSON file in `SESSION_DIR`.
# @param $1 Path to the session JSON metadata file created by `start_standalone_vm`.
# @return 0 after cleanup completes.
#
stop_standalone_vm() {
  _sfile="$1"
  if [ -f "$_sfile" ]; then
    "$RUBY_BIN" -rjson -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
      meta = JSON.parse(File.read(ARGV[0]))
      DosOpenWatcomCI.stop_headless_qemu_vm!(
        pid_file: meta["pid_file"],
        overlay_disk: meta["overlay_disk"],
        sync_disk: meta["sync_disk"],
        serial_socket: meta["serial_socket"],
        socket_dir: meta["socket_dir"],
        reserved_port: meta["reserved_port"]
      )
    ' "$_sfile" >/dev/null 2>&1 || true
    rm -f "$_sfile"
  fi
}

#
# @function cleanup
# @description Idempotent exit and signal trap handler that stops active standalone QEMU VMs and removes temporary files.
# @param None
# @return 0 after cleanup completes.
#
cleanup() {
  if [ "$_CLEANED_UP" -eq 1 ]; then
    return 0
  fi
  _CLEANED_UP=1
  if [ -d "$SESSION_DIR" ]; then
    for _sf in "${SESSION_DIR}"/*.json; do
      [ -f "$_sf" ] && stop_standalone_vm "$_sf"
    done
    rm -rf "$SESSION_DIR"
  fi
  rm -f "$SUMMARY_FILE"
}
trap 'cleanup' EXIT INT TERM HUP

#
# @function start_standalone_vm
# @description Builds (if uncached) and boots an ephemeral Vagrant-free QEMU VM for the target DOS OS, printing its serial endpoint.
# @param $1 Canonical OS target (`freedos`, `msdos-4.0`, `msdos-2.0`, or `msdos-1.25`).
# @param $2 DOS flavor (`freedos` or `msdos`).
# @param $3 Normalized DOS version (`1.3`, `4.0`, `2.0`, or `1.25`).
# @return 0 and prints the bound Unix serial socket path (or TCP serial port) on stdout; non-zero on failure.
#
start_standalone_vm() {
  _os_tag="$1"
  _flavor="$2"
  _ver="$3"
  _sfile="${SESSION_DIR}/${_os_tag}.json"
  _wdir="${SESSION_DIR}/work_${_os_tag}"

  "$RUBY_BIN" -I"${RESOLVED_BENTO_DIR}/lib" -rjson -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
    STDOUT.sync = true
    STDERR.sync = true
    work_dir  = ARGV[0]
    bento_dir = ARGV[1]
    flavor    = ARGV[2].to_sym
    ver       = ARGV[3]
    out_json  = ARGV[4]

    session = DosOpenWatcomCI.boot_headless_qemu_vm!(
      work_dir: work_dir,
      bento_dir: bento_dir,
      dos_flavor: flavor,
      dos_version: ver
    )
    File.write(out_json, JSON.generate(session.transform_keys(&:to_s)))
  ' "$_wdir" "$RESOLVED_BENTO_DIR" "$_flavor" "$_ver" "$_sfile" >&2

  "$RUBY_BIN" -rjson -e '
    meta = JSON.parse(File.read(ARGV[0]))
    sock = meta["serial_socket"].to_s.strip
    puts(sock.empty? ? meta["serial_port"] : sock)
  ' "$_sfile"
}

if [ -n "$SMOKE_VM" ]; then
  case "$SMOKE_VM" in
    freedos) _sm_tag="freedos"; _sm_fl="freedos"; _sm_ver="1.3" ;;
    msdos-4.0|4.0|4.00) _sm_tag="msdos-4.0"; _sm_fl="msdos"; _sm_ver="4.0" ;;
    msdos-2.0|2.0|2.00) _sm_tag="msdos-2.0"; _sm_fl="msdos"; _sm_ver="2.0" ;;
    msdos-1.25|1.25) _sm_tag="msdos-1.25"; _sm_fl="msdos"; _sm_ver="1.25" ;;
    *) echo "Error: Unsupported --smoke-vm target '${SMOKE_VM}'" >&2; exit 1 ;;
  esac
  start_standalone_vm "$_sm_tag" "$_sm_fl" "$_sm_ver"
  stop_standalone_vm "${SESSION_DIR}/${_sm_tag}.json"
  cleanup
  exit 0
fi

RESOLVED_PROJECTS=""
OLD_IFS="$IFS"
IFS=","
for proj_item in $PROJECT_LIST; do
  [ -z "$proj_item" ] && continue
  IFS="$OLD_IFS"
  resolved_p="$(resolve_project_dir "$proj_item")"
  if [ -z "$RESOLVED_PROJECTS" ]; then
    RESOLVED_PROJECTS="$resolved_p"
  else
    RESOLVED_PROJECTS="${RESOLVED_PROJECTS},${resolved_p}"
  fi
  IFS=","
done
IFS="$OLD_IFS"

if "$RUBY_BIN" -I"${RESOLVED_BENTO_DIR}/lib" -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
  STDOUT.sync   = true
  STDERR.sync   = true
  os_list       = ARGV[0]
  proj_csv      = ARGV[1].split(",").reject(&:empty?)
  arch_list     = ARGV[2]
  run_mode      = ARGV[3]
  bento_dir     = ARGV[4]
  script_dir    = ARGV[5]
  parallel_flag = ARGV[6] != "0"
  summary_path  = ARGV[7]

  ok = DosOpenWatcomCI.run_dos_matrix!(
    os_targets: os_list,
    project_dirs: proj_csv,
    arch_list: arch_list,
    run_mode: run_mode,
    bento_dir: bento_dir,
    script_dir: script_dir,
    parallel_vms: parallel_flag,
    summary_file: summary_path
  )
  exit(ok ? 0 : 1)
' "$OS_LIST" "$RESOLVED_PROJECTS" "$ARCH_LIST" "$RUN_MODE" "$RESOLVED_BENTO_DIR" "$SCRIPT_DIR" "$PARALLEL_VMS" "$SUMMARY_FILE"; then
  OVERALL_RC=0
else
  OVERALL_RC=1
fi

cleanup
exit "$OVERALL_RC"
