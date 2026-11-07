#!/bin/sh
#
# @file run_dos_watcom_matrix.sh
# @brief Automates the OpenWatcom v2 + CMake + CTest build-and-test matrix across FreeDOS, MS-DOS 4.00, MS-DOS 2.0, and MS-DOS 1.25.
# @description
#   Cross-compiles, uploads (via 16-bit 8086 real-mode `SERGET.COM` over COM1),
#   and executes the CMake + CTest test suites for `c-str-span` and
#   `c89stringutils` across four DOS operating systems:
#     - FreeDOS 1.3 (`bento/freedos`, 16-bit Real Mode `I86` & 32-bit Protected Mode `I386` via `DOS32A.EXE`)
#     - Microsoft MS-DOS 4.00 (`bento/msdos-4.0`, 16-bit Real Mode `I86`)
#     - Microsoft MS-DOS 2.00 (`bento/msdos-2.0`, 16-bit Real Mode `I86`)
#     - Microsoft MS-DOS 1.25 (`bento/msdos-1.25`, 16-bit Real Mode `I86`)
#
#   Supports both Vagrant orchestration mode (`--mode vagrant`) and direct
#   Standalone Bento/QEMU Runner mode (`--mode standalone`).

set -e

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
OS_LIST="${DOS_MATRIX_OS:-all}"
PROJECT_LIST="${DOS_MATRIX_PROJECTS:-all}"
ARCH_LIST="${DOS_MATRIX_ARCH:-all}"
RUN_MODE="${DOS_MATRIX_MODE:-vagrant}"

#
# @description Prints command-line usage instructions.
#
usage() {
  cat <<EOF
Usage: $0 [OPTIONS]

Automates OpenWatcom v2 CMake + CTest verification across FreeDOS and MS-DOS (1.25, 2.0, 4.0).

Options:
  --os <list>        Comma-separated OS targets: freedos,msdos-4.0,msdos-2.0,msdos-1.25, or all (default: all)
  --project <list>   Comma-separated projects: c-str-span,c89stringutils, or all (default: all)
  --arch <list>      Comma-separated architectures: I86,I386, or all (default: all; MS-DOS uses I86)
  --mode <mode>      Execution mode: vagrant or standalone (default: vagrant)
  -h, --help         Show this help message and exit

Environment Variables:
  DOS_MATRIX_OS        Same as --os
  DOS_MATRIX_PROJECTS  Same as --project
  DOS_MATRIX_ARCH      Same as --arch
  DOS_MATRIX_MODE      Same as --mode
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

if [ "$OS_LIST" = "all" ]; then
  OS_LIST="freedos,msdos-4.0,msdos-2.0,msdos-1.25"
fi

if [ "$PROJECT_LIST" = "all" ]; then
  PROJECT_LIST="c-str-span,c89stringutils"
fi

if [ "$ARCH_LIST" = "all" ]; then
  ARCH_LIST="I86,I386"
fi

RUBY_BIN="ruby"
if [ -x "/opt/vagrant/embedded/bin/ruby" ]; then
  RUBY_BIN="/opt/vagrant/embedded/bin/ruby"
fi

#
# @description Resolves a project name (`c-str-span`, `c89stringutils`, or a path) to an absolute directory path.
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

#
# @description Checks if a TCP port on 127.0.0.1 is accepting connections.
#
port_is_open() {
  _port="$1"
  "$RUBY_BIN" -rsocket -e '
    begin
      s = TCPSocket.new("127.0.0.1", ARGV[0].to_i)
      s.close
      exit 0
    rescue StandardError
      exit 1
    end
  ' "$_port" >/dev/null 2>&1
}

#
# @description Ensures the requested DOS target VM is running and returns its serial port.
#
ensure_target_vm() {
  _os="$1"
  case "$_os" in
    freedos)
      _vdir="${SCRIPT_DIR}/vagrant/freedos"
      _vm="freedos"
      _pfile="${_vdir}/.vagrant/freedos_serial_port"
      _defport="2323"
      ;;
    msdos-4.0|msdos-4.00|4.0)
      _vdir="${SCRIPT_DIR}/vagrant/msdos"
      _vm="msdos_40"
      _pfile="${_vdir}/.vagrant/msdos_40_serial_port"
      _defport="2324"
      ;;
    msdos-2.0|msdos-2.00|2.0)
      _vdir="${SCRIPT_DIR}/vagrant/msdos"
      _vm="msdos_20"
      _pfile="${_vdir}/.vagrant/msdos_20_serial_port"
      _defport="2326"
      ;;
    msdos-1.25|1.25)
      _vdir="${SCRIPT_DIR}/vagrant/msdos"
      _vm="msdos_125"
      _pfile="${_vdir}/.vagrant/msdos_125_serial_port"
      _defport="2325"
      ;;
    *)
      echo "Error: Unsupported OS target '${_os}'" >&2
      return 1
      ;;
  esac

  _port="$_defport"
  if [ -f "$_pfile" ]; then
    _saved="$(tr -d '[:space:]' < "$_pfile")"
    if [ -n "$_saved" ]; then
      _port="$_saved"
    fi
  fi

  if ! port_is_open "$_port"; then
    if [ "$RUN_MODE" = "standalone" ] && [ -d "${SCRIPT_DIR}/../bento" ]; then
      case "$_os" in
        freedos)
          if [ ! -f "${SCRIPT_DIR}/../bento/builds/freedos-1.3.qcow2" ]; then
            (cd "${SCRIPT_DIR}/../bento" && ./freedos-builder.sh build >&2)
          fi
          ;;
        msdos-*)
          _mver="${_os#msdos-}"
          if [ ! -f "${SCRIPT_DIR}/../bento/builds/msdos-${_mver}.qcow2" ]; then
            (cd "${SCRIPT_DIR}/../bento" && MSDOS_VERSION="$_mver" ./msdos-builder.sh build >&2)
          fi
          ;;
      esac
    fi
    (cd "$_vdir" && vagrant up "$_vm" >&2)
    if [ -f "$_pfile" ]; then
      _saved="$(tr -d '[:space:]' < "$_pfile")"
      if [ -n "$_saved" ]; then
        _port="$_saved"
      fi
    fi
  fi

  echo "$_port"
}

SUMMARY_FILE="$(mktemp "${TMPDIR:-/tmp}/dos_matrix_summary.XXXXXX")"
# shellcheck disable=SC2329
cleanup() {
  rm -f "$SUMMARY_FILE"
}
trap cleanup EXIT INT TERM

OVERALL_RC=0

OLD_IFS="$IFS"
IFS=","
# shellcheck disable=SC2086
set -- $OS_LIST
IFS="$OLD_IFS"

for os_target in "$@"; do
  [ -z "$os_target" ] && continue

  case "$os_target" in
    freedos)
      dos_flavor="freedos"
      dos_ver="1.3"
      vagrant_dir="${SCRIPT_DIR}/vagrant/freedos"
      vm_name="freedos"
      valid_archs="$ARCH_LIST"
      ;;
    msdos-4.0|msdos-4.00|4.0)
      os_target="msdos-4.0"
      dos_flavor="msdos"
      dos_ver="4.0"
      vagrant_dir="${SCRIPT_DIR}/vagrant/msdos"
      vm_name="msdos_40"
      valid_archs="I86"
      ;;
    msdos-2.0|msdos-2.00|2.0)
      os_target="msdos-2.0"
      dos_flavor="msdos"
      dos_ver="2.0"
      vagrant_dir="${SCRIPT_DIR}/vagrant/msdos"
      vm_name="msdos_20"
      valid_archs="I86"
      ;;
    msdos-1.25|1.25)
      os_target="msdos-1.25"
      dos_flavor="msdos"
      dos_ver="1.25"
      vagrant_dir="${SCRIPT_DIR}/vagrant/msdos"
      vm_name="msdos_125"
      valid_archs="I86"
      ;;
    *)
      echo "Error: Unknown OS target '$os_target'" >&2
      exit 1
      ;;
  esac

  serial_port="$(ensure_target_vm "$os_target")"

  ver_str="$("$RUBY_BIN" -I"${SCRIPT_DIR}/../bento/lib" -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
    flavor = ARGV[0].to_sym
    ver    = ARGV[1]
    port   = ARGV[2].to_i
    if flavor == :msdos
      require "bento/vagrant_msdos"
      cfg = Bento::VagrantMsdos::Config.new
      cfg.host = "127.0.0.1"
      cfg.port = port
      cfg.dos_version = ver
      cfg.finalize!
      vm = Struct.new(:communicator, :guest).new(:msdos, :msdos)
      conf = Struct.new(:vm, :msdos).new(vm, cfg)
      comm = Bento::VagrantMsdos::Communicator.new(Struct.new(:config, :data_dir).new(conf, nil))
    else
      require "bento/vagrant_freedos"
      cfg = Bento::VagrantFreedos::Config.new
      cfg.host = "127.0.0.1"
      cfg.port = port
      cfg.finalize!
      vm = Struct.new(:communicator, :guest).new(:freedos, :freedos)
      conf = Struct.new(:vm, :freedos).new(vm, cfg)
      comm = Bento::VagrantFreedos::Communicator.new(Struct.new(:config, :data_dir).new(conf, nil))
    end
    out = +""
    comm.execute("VER", error_check: false) { |_, d| out << d }
    line = out.lines.map(&:strip).reject(&:empty?).first || "#{flavor.to_s.upcase} #{ver}"
    puts line
  ' "$dos_flavor" "$dos_ver" "$serial_port" 2>/dev/null || echo "$os_target $dos_ver")"

  OLD_IFS="$IFS"
  IFS=","
  for proj_item in $PROJECT_LIST; do
    [ -z "$proj_item" ] && continue
    proj_dir="$(resolve_project_dir "$proj_item")"
    proj_name="$(basename "$proj_dir")"

    for arch_item in $valid_archs; do
      [ -z "$arch_item" ] && continue
      arch_upper="$(printf "%s" "$arch_item" | tr '[:lower:]' '[:upper:]')"
      if [ "$dos_flavor" = "msdos" ] && [ "$arch_upper" != "I86" ]; then
        continue
      fi

      echo "================================================================================"
      echo "==> [DOS Matrix] OS=${os_target} (${ver_str}) | Project=${proj_name} | Arch=${arch_upper} | Mode=${RUN_MODE}"
      echo "================================================================================"

      start_ts="$("$RUBY_BIN" -e 'puts format("%.2f", Time.now.to_f)')"
      status_str="PASSED"

      if [ "$RUN_MODE" = "vagrant" ]; then
        if (cd "$vagrant_dir" && CMAKE_PROJECT_DIR="$proj_dir" DOS_TARGET_ARCH="$arch_upper" MSDOS_VERSION="$dos_ver" vagrant provision "$vm_name" --provision-with cmake_ctest_example); then
          status_str="PASSED"
        else
          status_str="FAILED"
          OVERALL_RC=1
        fi
      else
        if "$RUBY_BIN" -I"${SCRIPT_DIR}/../bento/lib" -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
          ENV["CMAKE_PROJECT_DIR"] = ARGV[0]
          ENV["DOS_TARGET_ARCH"]   = ARGV[1]
          vdir   = ARGV[2]
          port   = ARGV[3].to_i
          flavor = ARGV[4].to_sym
          ver    = ARGV[5]
          DosOpenWatcomCI.install_openwatcom!(nil, vdir, port, dos_flavor: flavor, dos_version: ver)
          DosOpenWatcomCI.run_cmake_ctest_example!(nil, vdir, "127.0.0.1", port, dos_flavor: flavor, dos_version: ver)
        ' "$proj_dir" "$arch_upper" "$vagrant_dir" "$serial_port" "$dos_flavor" "$dos_ver"; then
          status_str="PASSED"
        else
          status_str="FAILED"
          OVERALL_RC=1
        fi
      fi

      end_ts="$("$RUBY_BIN" -e 'puts format("%.2f", Time.now.to_f)')"
      elapsed="$("$RUBY_BIN" -e 'puts format("%.2fs", ARGV[1].to_f - ARGV[0].to_f)' "$start_ts" "$end_ts")"

      "$RUBY_BIN" -e 'puts format("%-12s | %-34s | %-15s | %-5s | %-7s | %-8s", *ARGV)' "$os_target" "$ver_str" "$proj_name" "$arch_upper" "$status_str" "$elapsed" >> "$SUMMARY_FILE"
    done
  done
  IFS="$OLD_IFS"
done

echo ""
echo "============================================================================================================"
"$RUBY_BIN" -e 'puts format("%-12s | %-34s | %-15s | %-5s | %-7s | %-8s", "OS Target", "DOS VER Output", "Project", "Arch", "CTest", "Time")'
echo "------------------------------------------------------------------------------------------------------------"
cat "$SUMMARY_FILE"
echo "============================================================================================================"

exit "$OVERALL_RC"
