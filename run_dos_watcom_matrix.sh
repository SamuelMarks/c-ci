#!/bin/sh
#
# @file run_dos_watcom_matrix.sh
# @brief Automates the OpenWatcom v2 + CMake + CTest build-and-test matrix across MS-DOS (4.00, 2.0, 1.25) and FreeDOS.
# @description
#   Cross-compiles, uploads (via 16-bit 8086 real-mode `SERGET.COM` over COM1),
#   and executes CMake + CTest test suites across four DOS operating systems:
#     - Microsoft MS-DOS 4.00 (`bento/msdos-4.0`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via `DOS32A.EXE`)
#     - Microsoft MS-DOS 2.00 (`bento/msdos-2.0`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via patched `DOS32A.EXE`)
#     - Microsoft MS-DOS 1.25 (`bento/msdos-1.25`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via patched `DOS32A.EXE`)
#     - FreeDOS 1.3 (`bento/freedos`, `I86` 16-bit Real Mode & `I386` 32-bit Protected Mode via `DOS32A.EXE`)
#
#   Supports both Vagrant orchestration mode (`--mode vagrant`) and Vagrant-free
#   headless QEMU mode (`--mode standalone`, suitable for GitHub Actions and local CI).

set -e

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
OS_LIST="${DOS_MATRIX_OS:-all}"
PROJECT_LIST="${DOS_MATRIX_PROJECTS:-auto}"
ARCH_LIST="${DOS_MATRIX_ARCH:-all}"
RUN_MODE="${DOS_MATRIX_MODE:-vagrant}"
BENTO_DIR_ARG="${BENTO_DIR:-}"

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
  -h, --help           Show this help message and exit

Environment Variables:
  DOS_MATRIX_OS        Same as --os
  DOS_MATRIX_PROJECTS  Same as --project
  DOS_MATRIX_ARCH      Same as --arch
  DOS_MATRIX_MODE      Same as --mode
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

#
# @function port_is_open
# @description Checks if a TCP port on 127.0.0.1 is currently accepting connections.
# @param $1 TCP port number to probe.
# @return 0 when accepting connections; 1 otherwise.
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

SUMMARY_FILE="$(mktemp "${TMPDIR:-/tmp}/dos_matrix_summary.XXXXXX")"
SESSION_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dos_matrix_vms.XXXXXX")"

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
        sync_disk: meta["sync_disk"]
      )
    ' "$_sfile" >/dev/null 2>&1 || true
    rm -f "$_sfile"
  fi
}

#
# @function cleanup
# @description Signal/exit trap handler that stops any active standalone QEMU VMs and removes temporary files.
# @param None
# @return 0 after cleanup completes.
#
cleanup() {
  if [ -d "$SESSION_DIR" ]; then
    for _sf in "${SESSION_DIR}"/*.json; do
      [ -f "$_sf" ] && stop_standalone_vm "$_sf"
    done
    rm -rf "$SESSION_DIR"
  fi
  rm -f "$SUMMARY_FILE"
}
trap 'cleanup' INT TERM

#
# @function start_standalone_vm
# @description Builds (if uncached) and boots an ephemeral Vagrant-free QEMU VM for the target DOS OS, printing its TCP serial port.
# @param $1 Canonical OS target (`freedos`, `msdos-4.0`, `msdos-2.0`, or `msdos-1.25`).
# @param $2 DOS flavor (`freedos` or `msdos`).
# @param $3 Normalized DOS version (`1.3`, `4.0`, `2.0`, or `1.25`).
# @return 0 and prints the bound TCP serial port on stdout; non-zero on failure.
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

  "$RUBY_BIN" -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["serial_port"]' "$_sfile"
}

#
# @function ensure_target_vm
# @description Ensures the requested DOS VM is running (via Vagrant in `vagrant` mode or headless QEMU in `standalone` mode) and prints its serial port.
# @param $1 Canonical OS target (`freedos`, `msdos-4.0`, `msdos-2.0`, or `msdos-1.25`).
# @param $2 DOS flavor (`freedos` or `msdos`).
# @param $3 Normalized DOS version (`1.3`, `4.0`, `2.0`, or `1.25`).
# @return 0 and prints the TCP serial port on stdout; 1 on failure.
#
ensure_target_vm() {
  _os="$1"
  _flavor="$2"
  _ver="$3"

  if [ "$RUN_MODE" = "standalone" ]; then
    start_standalone_vm "$_os" "$_flavor" "$_ver"
    return $?
  fi

  case "$_os" in
    freedos)
      _vdir="${SCRIPT_DIR}/vagrant/freedos"
      _vm="freedos"
      _pfile="${_vdir}/.vagrant/freedos_serial_port"
      _defport="2323"
      ;;
    msdos-4.0)
      _vdir="${SCRIPT_DIR}/vagrant/msdos"
      _vm="msdos_40"
      _pfile="${_vdir}/.vagrant/msdos_40_serial_port"
      _defport="2324"
      ;;
    msdos-2.0)
      _vdir="${SCRIPT_DIR}/vagrant/msdos"
      _vm="msdos_20"
      _pfile="${_vdir}/.vagrant/msdos_20_serial_port"
      _defport="2326"
      ;;
    msdos-1.25)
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

OVERALL_RC=0
_os_rem="${OS_LIST},"

while [ -n "$_os_rem" ]; do
  os_target="${_os_rem%%,*}"
  _os_rem="${_os_rem#*,}"
  [ -z "$os_target" ] && continue

  case "$os_target" in
    freedos)
      os_target="freedos"
      dos_flavor="freedos"
      dos_ver="1.3"
      vagrant_dir="${SCRIPT_DIR}/vagrant/freedos"
      vm_name="freedos"
      ;;
    msdos-4.0|msdos-4.00|4.0)
      os_target="msdos-4.0"
      dos_flavor="msdos"
      dos_ver="4.0"
      vagrant_dir="${SCRIPT_DIR}/vagrant/msdos"
      vm_name="msdos_40"
      ;;
    msdos-2.0|msdos-2.00|2.0)
      os_target="msdos-2.0"
      dos_flavor="msdos"
      dos_ver="2.0"
      vagrant_dir="${SCRIPT_DIR}/vagrant/msdos"
      vm_name="msdos_20"
      ;;
    msdos-1.25|1.25)
      os_target="msdos-1.25"
      dos_flavor="msdos"
      dos_ver="1.25"
      vagrant_dir="${SCRIPT_DIR}/vagrant/msdos"
      vm_name="msdos_125"
      ;;
    *)
      echo "Error: Unknown OS target '$os_target'" >&2
      exit 1
      ;;
  esac

  serial_port="$(ensure_target_vm "$os_target" "$dos_flavor" "$dos_ver")"

  ver_str="$("$RUBY_BIN" -I"${RESOLVED_BENTO_DIR}/lib" -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
    flavor = ARGV[0].to_sym
    ver    = ARGV[1]
    port   = ARGV[2].to_i
    bento  = ARGV[3]
    DosOpenWatcomCI.load_bento_plugins!(bento)
    if flavor == :msdos
      cfg = Bento::VagrantMsdos::Config.new
      cfg.host = "127.0.0.1"
      cfg.port = port
      cfg.dos_version = ver
      cfg.finalize!
      vm = Struct.new(:communicator, :guest).new(:msdos, :msdos)
      conf = Struct.new(:vm, :msdos).new(vm, cfg)
      comm = Bento::VagrantMsdos::Communicator.new(Struct.new(:config, :data_dir).new(conf, nil))
    else
      cfg = Bento::VagrantFreedos::Config.new
      cfg.host = "127.0.0.1"
      cfg.port = port
      cfg.finalize!
      vm = Struct.new(:communicator, :guest).new(:freedos, :freedos)
      conf = Struct.new(:vm, :freedos).new(vm, cfg)
      comm = Bento::VagrantFreedos::Communicator.new(Struct.new(:config, :data_dir).new(conf, nil))
    end
    begin
      out = +""
      comm.execute("VER", error_check: false) { |_, d| out << d }
      line = out.lines.map(&:strip).reject(&:empty?).first || "#{flavor.to_s.upcase} #{ver}"
      puts line
    ensure
      comm.send(:close_socket) if comm.respond_to?(:close_socket, true)
    end
  ' "$dos_flavor" "$dos_ver" "$serial_port" "$RESOLVED_BENTO_DIR" 2>/dev/null || echo "$os_target $dos_ver")"

  OLD_IFS="$IFS"
  IFS=","
  for proj_item in $PROJECT_LIST; do
    [ -z "$proj_item" ] && continue
    proj_dir="$(resolve_project_dir "$proj_item")"
    proj_name="$(basename "$proj_dir")"

    for arch_item in $ARCH_LIST; do
      [ -z "$arch_item" ] && continue
      arch_upper="$(printf "%s" "$arch_item" | tr '[:lower:]' '[:upper:]')"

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
        if "$RUBY_BIN" -I"${RESOLVED_BENTO_DIR}/lib" -r"${SCRIPT_DIR}/vagrant/dos_openwatcom_ci" -e '
          proj_dir  = ARGV[0]
          arch      = ARGV[1]
          vdir      = ARGV[2]
          port      = ARGV[3].to_i
          flavor    = ARGV[4].to_sym
          ver       = ARGV[5]
          bento_dir = ARGV[6]
          DosOpenWatcomCI.run_cmake_ctest_example!(
            nil,
            vdir,
            "127.0.0.1",
            port,
            dos_flavor: flavor,
            dos_version: ver,
            project_dir_override: proj_dir,
            target_arch_override: arch,
            bento_dir: bento_dir
          )
        ' "$proj_dir" "$arch_upper" "$vagrant_dir" "$serial_port" "$dos_flavor" "$dos_ver" "$RESOLVED_BENTO_DIR"; then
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

  if [ "$RUN_MODE" = "standalone" ]; then
    stop_standalone_vm "${SESSION_DIR}/${os_target}.json"
  fi
done

echo ""
echo "============================================================================================================"
"$RUBY_BIN" -e 'puts format("%-12s | %-34s | %-15s | %-5s | %-7s | %-8s", "OS Target", "DOS VER Output", "Project", "Arch", "CTest", "Time")'
echo "------------------------------------------------------------------------------------------------------------"
cat "$SUMMARY_FILE"
echo "============================================================================================================"

cleanup
exit "$OVERALL_RC"
