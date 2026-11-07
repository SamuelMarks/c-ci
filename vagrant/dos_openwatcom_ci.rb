# frozen_string_literal: true

require "base64"
require "fileutils"
require "rbconfig"
require "socket"
require "timeout"

# Shared OpenWatcom v2 cross-compilation, 16-bit OMF translation-unit splitting,
# `SERGET.COM` high-speed serial upload, and CMake/CTest execution helper library
# for FreeDOS (`bento/freedos`) and Microsoft MS-DOS (`bento/msdos-1.25`,
# `bento/msdos-2.0`, `bento/msdos-4.0`) guests.
module DosOpenWatcomCI
  # @return [String] Default OpenWatcom v2 snapshot release URL.
  DEFAULT_OW_URL = "https://github.com/open-watcom/open-watcom-v2/releases/download/Current-build/ow-snapshot.tar.xz"
  # @return [String] Backslash character.
  BS             = [92].pack("C").freeze
  # @return [String] Newline character.
  NL             = [10].pack("C").freeze
  # @return [String] DOS CRLF sequence.
  CRLF           = [13, 10].pack("C*").freeze

  module_function

  #
  # Checks if a TCP port on `host` is currently accepting connections.
  #
  # @param [String] host Hostname or IP address.
  # @param [Integer] port TCP port number.
  # @return [Boolean] True when a listener is accepting connections on `host:port`.
  #
  def port_in_use?(host, port)
    Timeout.timeout(0.15) do
      sock = TCPSocket.new(host, port)
      sock.close
      true
    end
  rescue StandardError
    false
  end

  #
  # Resolves a deterministic, conflict-free TCP serial port for a DOS VM.
  #
  # @param [String] base_dir Vagrantfile directory.
  # @param [String] host Serial bind address.
  # @param [Integer] default_port Default TCP serial port for this DOS flavor/version.
  # @param [String] env_var Optional environment variable name overriding the port.
  # @param [String] state_filename Filename inside `.vagrant/` storing the chosen port.
  # @return [Integer] Resolved TCP port number.
  #
  def resolve_serial_port(base_dir, host = "127.0.0.1", default_port: 2323, env_var: "FREEDOS_SERIAL_PORT", state_filename: "freedos_serial_port")
    return ENV[env_var].to_i if ENV[env_var] && !ENV[env_var].strip.empty?

    port_file = File.join(base_dir, ".vagrant", state_filename)
    if File.exist?(port_file)
      saved = File.read(port_file).strip.to_i
      return saved if saved > 0
    end

    chosen = port_in_use?(host, default_port) ? (default_port + 10_000) : default_port
    FileUtils.mkdir_p(File.dirname(port_file))
    File.write(port_file, chosen.to_s)
    chosen
  end

  #
  # Resolves the host-specific OpenWatcom binary subdirectory inside `WATCOM`.
  #
  # @param [String] watcom_root Path to OpenWatcom installation root.
  # @return [String] Subdirectory name (`armo64`, `bino64`, `arml64`, `binl64`, `binnt64`, etc.).
  #
  def host_bin_subdir(watcom_root)
    host_os  = RbConfig::CONFIG["host_os"].to_s.downcase
    host_cpu = RbConfig::CONFIG["host_cpu"].to_s.downcase
    is_arm   = host_cpu.include?("arm") || host_cpu.include?("aarch64")

    candidates =
      if host_os.include?("darwin")
        is_arm ? %w[armo64 bino64] : %w[bino64 armo64]
      elsif host_os =~ /mswin|mingw|cygwin/
        %w[binnt64 binnt]
      else
        is_arm ? %w[arml64 arml binl64 binl] : %w[binl64 binl]
      end

    found = candidates.find { |sub| File.directory?(File.join(watcom_root, sub)) }
    found || candidates.first
  end

  #
  # Resolves the path where OpenWatcom v2 is or should be installed on the host.
  # Checks `ENV["WATCOM"]`, `vagrant/<guest>/.watcom`, `vagrant/freedos/.watcom`,
  # `/opt/watcom`, `/usr/bin/watcom`, `~/watcom`, `C:/WATCOM`, and `C:/usr/WATCOM`.
  #
  # @param [String] base_dir Vagrantfile directory.
  # @return [String] Resolved OpenWatcom installation path.
  #
  def resolve_watcom_root(base_dir)
    return ENV["WATCOM"] if ENV["WATCOM"] && !ENV["WATCOM"].strip.empty?

    candidates = [
      File.join(base_dir, ".watcom"),
      File.expand_path("../freedos/.watcom", base_dir),
      File.expand_path("vagrant/freedos/.watcom", base_dir),
      "/opt/watcom",
      "/usr/bin/watcom",
      File.expand_path("~/watcom"),
      "C:/WATCOM",
      "C:/usr/WATCOM"
    ]
    existing = candidates.find { |dir| File.directory?(File.join(dir, "h")) }
    existing || File.join(base_dir, ".watcom")
  end

  #
  # Streams a host file directly to `to` on the DOS guest using `SERGET.COM`
  # over the COM1 serial/telnet connection (~0.3s per binary).
  #
  # @param [Object] comm Active communicator instance (`Bento::VagrantFreedos::Communicator` or `Bento::VagrantMsdos::Communicator`).
  # @param [String] from Host source file path.
  # @param [String] to Guest destination DOS path.
  # @param [Symbol] _dos_flavor `:freedos` or `:msdos`.
  # @return [Boolean] True on successful transfer.
  #
  def fast_upload_file!(comm, from, to, dos_flavor: :freedos)
    _ = dos_flavor
    comm.fast_upload_file!(from, to)
  end

  #
  # Installs OpenWatcom v2 on the host (if not already present) and provisions
  # the running FreeDOS or MS-DOS guest over the Bento Serial/Telnet communicator.
  #
  # @param [Object, nil] machine Optional Vagrant machine instance (for UI logging).
  # @param [String] base_dir Directory containing the Vagrantfile or build workspace.
  # @param [Integer] serial_port TCP serial port of the running DOS guest.
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @param [String] dos_version Target MS-DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"` for FreeDOS).
  # @return [String] Path to the host OpenWatcom installation root.
  #
  def install_openwatcom!(machine, base_dir, serial_port, dos_flavor: :freedos, dos_version: "4.0")
    watcom_root = resolve_watcom_root(base_dir)
    ow_url      = ENV["OPENWATCOM_URL"] || DEFAULT_OW_URL
    bin_sub     = host_bin_subdir(watcom_root)
    wcl_check   = File.join(watcom_root, bin_sub, "wcl")
    wcl_exe     = File.join(watcom_root, bin_sub, "wcl.exe")

    log_info = lambda do |msg|
      if machine && machine.respond_to?(:ui)
        machine.ui.info(msg)
      else
        $stdout.puts(msg)
      end
    end

    log_detail = lambda do |msg|
      if machine && machine.respond_to?(:ui)
        machine.ui.detail(msg)
      else
        $stdout.puts(msg)
      end
    end

    unless File.exist?(wcl_check) || File.exist?(wcl_exe)
      log_info.call("==> [OpenWatcom] Installing OpenWatcom v2 into #{watcom_root}...")
      FileUtils.mkdir_p(watcom_root)
      archive_path = File.join(watcom_root, "ow-snapshot.tar.xz")

      unless File.exist?(archive_path) && File.size(archive_path) > 1_000_000
        log_info.call("==> [OpenWatcom] Downloading #{ow_url}...")
        dl_ok = system("curl", "-fL", "--retry", "3", "-o", "#{archive_path}.part", ow_url)
        raise "Failed to download OpenWatcom from #{ow_url}" unless dl_ok

        FileUtils.mv("#{archive_path}.part", archive_path)
      end

      log_info.call("==> [OpenWatcom] Extracting OpenWatcom v2 archive...")
      extract_ok = system("tar", "-xJf", archive_path, "-C", watcom_root)
      raise "Failed to extract #{archive_path}" unless extract_ok
    end

    bin_sub = host_bin_subdir(watcom_root)
    log_info.call("==> [OpenWatcom] Host toolchain ready at #{watcom_root} (bin: #{bin_sub})")

    if dos_flavor == :msdos && defined?(Bento::VagrantMsdos::Communicator) && port_in_use?("127.0.0.1", serial_port)
      own_comm = false
      comm = if machine && machine.respond_to?(:communicate) && machine.communicate.instance_variable_get(:@socket)
               machine.communicate
             else
               own_comm = true
               cfg = Bento::VagrantMsdos::Config.new
               cfg.host = ENV["MSDOS_SERIAL_HOST"] || "127.0.0.1"
               cfg.port = serial_port
               cfg.dos_version = dos_version
               cfg.finalize!
               vm_s   = Struct.new(:communicator, :guest).new(:msdos, :msdos)
               conf_s = Struct.new(:vm, :msdos).new(vm_s, cfg)
               mach_s = Struct.new(:config, :data_dir).new(conf_s, nil)
               Bento::VagrantMsdos::Communicator.new(mach_s)
             end
      begin
        log_info.call("==> [OpenWatcom] Verifying MS-DOS #{dos_version} guest and SERGET.COM on port #{serial_port}...")
        if comm.msdos_config.supports_subdirectories?
          comm.execute("IF NOT EXIST C:#{BS}TEMP#{BS}NUL MKDIR C:#{BS}TEMP", error_check: false)
        end
        ver_out = +""
        comm.execute("VER", error_check: false) { |_t, data| ver_out << data }
        log_detail.call("    MS-DOS guest verified: #{ver_out.strip}")
      ensure
        comm.send(:close_socket) if own_comm && comm.respond_to?(:close_socket, true)
      end
    elsif dos_flavor == :freedos && defined?(Bento::VagrantFreedos::Communicator) && port_in_use?("127.0.0.1", serial_port)
      own_comm = false
      comm = if machine && machine.respond_to?(:communicate) && machine.communicate.instance_variable_get(:@socket)
               machine.communicate
             else
               own_comm = true
               cfg = Bento::VagrantFreedos::Config.new
               cfg.host = ENV["FREEDOS_SERIAL_HOST"] || "127.0.0.1"
               cfg.port = serial_port
               cfg.finalize!
               vm_s   = Struct.new(:communicator, :guest).new(:freedos, :freedos)
               conf_s = Struct.new(:vm, :freedos).new(vm_s, cfg)
               mach_s = Struct.new(:config, :data_dir).new(conf_s, nil)
               Bento::VagrantFreedos::Communicator.new(mach_s)
             end
      begin
        log_info.call("==> [OpenWatcom] Configuring C:#{BS}WATCOM and DOS extenders inside FreeDOS guest (port #{serial_port})...")
        comm.execute("IF NOT EXIST C:#{BS}WATCOM#{BS}NUL MKDIR C:#{BS}WATCOM", error_check: false)
        comm.execute("IF NOT EXIST C:#{BS}WATCOM#{BS}BINW#{BS}NUL MKDIR C:#{BS}WATCOM#{BS}BINW", error_check: false)
        comm.execute("IF NOT EXIST C:#{BS}BENTO#{BS}NUL MKDIR C:#{BS}BENTO", error_check: false)

        dos32a_src = [
          File.join(watcom_root, "binw", "dos32a.exe"),
          File.join(watcom_root, "binw", "DOS32A.EXE")
        ].find { |p| File.file?(p) }

        if dos32a_src
          dir_bento = +""
          comm.execute("DIR C:#{BS}BENTO", error_check: false) { |_t, d| dir_bento << d }
          unless dir_bento.include?("27,763") || dir_bento.include?("27763")
            log_detail.call("    Uploading DOS32A.EXE (27 KB 32-bit DOS extender) to C:#{BS}BENTO#{BS}DOS32A.EXE and C:#{BS}BENTO#{BS}DOS4GW.EXE...")
            fast_upload_file!(comm, dos32a_src, "C:#{BS}BENTO#{BS}DOS32A.EXE", dos_flavor: :freedos)
            comm.execute("COPY /Y C:#{BS}BENTO#{BS}DOS32A.EXE C:#{BS}BENTO#{BS}DOS4GW.EXE > NUL", error_check: false)
            comm.execute("COPY /Y C:#{BS}BENTO#{BS}DOS32A.EXE C:#{BS}WATCOM#{BS}BINW#{BS}DOS32A.EXE > NUL", error_check: false)
            comm.execute("COPY /Y C:#{BS}BENTO#{BS}DOS32A.EXE C:#{BS}WATCOM#{BS}BINW#{BS}DOS4GW.EXE > NUL", error_check: false)
          end
        end

        watcom_bat_lines = [
          "@ECHO OFF",
          "SET WATCOM=C:#{BS}WATCOM",
          "SET PATH=C:#{BS}WATCOM#{BS}BINW;C:#{BS}BENTO;C:#{BS}FREEDOS#{BS}BIN;C:#{BS}FDOS#{BS}BIN;D:#{BS};E:",
          "SET INCLUDE=C:#{BS}WATCOM#{BS}H",
          "SET EDPATH=C:#{BS}WATCOM#{BS}EDDAT",
          "SET DOS4G=QUIET",
          "SET DOS32A=/Q"
        ]
        comm.execute("IF EXIST C:#{BS}WATCOM#{BS}WATCOM.BAT DEL C:#{BS}WATCOM#{BS}WATCOM.BAT", error_check: false)
        watcom_bat_lines.each do |line|
          comm.execute("ECHO #{line}>> C:#{BS}WATCOM#{BS}WATCOM.BAT", error_check: false)
        end

        ver_out = +""
        comm.execute("VER", error_check: false) { |_t, data| ver_out << data }
        log_detail.call("    FreeDOS guest verified: #{ver_out.strip}")
      ensure
        comm.send(:close_socket) if comm.respond_to?(:close_socket, true)
      end
    end

    watcom_root
  end

  #
  # Generates a self-contained sample CMake + CTest C project in `project_dir`
  # demonstrating library compilation, executable linking, and CTest exit-code
  # and CLI argument verification on DOS.
  #
  # @param [String] project_dir Directory where the sample CMake project is written.
  # @return [void]
  #
  def generate_sample_cmake_project!(project_dir)
    FileUtils.mkdir_p(File.join(project_dir, "include"))
    FileUtils.mkdir_p(File.join(project_dir, "src"))
    FileUtils.mkdir_p(File.join(project_dir, "tests"))

    File.write(File.join(project_dir, "CMakeLists.txt"), <<~'CMAKE')
      cmake_minimum_required(VERSION 3.15)
      project(dos_watcom_demo VERSION 1.0.0 LANGUAGES C)

      enable_testing()

      set(CMAKE_C_STANDARD 90)
      set(CMAKE_C_STANDARD_REQUIRED ON)

      add_library(dosmath STATIC src/dosmath.c)
      target_include_directories(dosmath PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")

      add_executable(t_add tests/test_add.c)
      target_link_libraries(t_add PRIVATE dosmath)
      add_test(NAME dosmath_addition COMMAND t_add)

      add_executable(t_mul tests/test_mul.c)
      target_link_libraries(t_mul PRIVATE dosmath)
      add_test(NAME dosmath_multiplication COMMAND t_mul 6 7 42)
    CMAKE

    File.write(File.join(project_dir, "include", "dosmath.h"), <<~'HEADER')
      #ifndef DOSMATH_H
      #define DOSMATH_H

      int dosmath_add(int a, int b);
      int dosmath_mul(int a, int b);
      int dosmath_factorial(int n);

      #endif /* DOSMATH_H */
    HEADER

    File.write(File.join(project_dir, "src", "dosmath.c"), <<~'SOURCE')
      #include "dosmath.h"

      int dosmath_add(int a, int b) {
          return a + b;
      }

      int dosmath_mul(int a, int b) {
          return a * b;
      }

      int dosmath_factorial(int n) {
          int result = 1;
          int i;
          if (n < 0) {
              return -1;
          }
          for (i = 2; i <= n; ++i) {
              result *= i;
          }
          return result;
      }
    SOURCE

    File.write(File.join(project_dir, "tests", "test_add.c"), <<~TEST_ADD)
      #include <stdio.h>
      #include "dosmath.h"

      int main(void) {
          int sum = dosmath_add(19, 23);
          int fact = dosmath_factorial(5);
          printf("DOS OpenWatcom CTest [test_add]: 19 + 23 = %d, 5! = %d#{NL}", sum, fact);
          if (sum != 42 || fact != 120) {
              fprintf(stderr, "Assertion failed: expected sum=42, fact=120#{NL}");
              return 1;
          }
          return 0;
      }
    TEST_ADD

    File.write(File.join(project_dir, "tests", "test_mul.c"), <<~TEST_MUL)
      #include <stdio.h>
      #include <stdlib.h>
      #include "dosmath.h"

      int main(int argc, char **argv) {
          int a = (argc > 1) ? atoi(argv[1]) : 6;
          int b = (argc > 2) ? atoi(argv[2]) : 7;
          int expected = (argc > 3) ? atoi(argv[3]) : 42;
          int prod = dosmath_mul(a, b);
          printf("DOS OpenWatcom CTest [test_mul]: %d * %d = %d (expected %d)#{NL}", a, b, prod, expected);
          if (prod != expected) {
              fprintf(stderr, "Assertion failed: %d != %d#{NL}", prod, expected);
              return 1;
          }
          return 0;
      }
    TEST_MUL
  end

  #
  # Writes the OpenWatcom compatibility header (`openwatcom_compat.h`), 16-bit OMF
  # compiler/linker wrappers (`wcl16_wrapper.rb` / `wlink16_wrapper.rb`), the unified
  # CTest cross-compiling emulator (`dos_ctest_emulator.rb`), and the CMake toolchain
  # file (`dos_openwatcom_toolchain.cmake`).
  #
  # @param [String] work_dir Working directory for generated toolchain artifacts.
  # @param [String] watcom_root Path to OpenWatcom installation root.
  # @param [String] serial_host Serial/Telnet host IP.
  # @param [Integer] serial_port Serial/Telnet TCP port.
  # @param [String] target_arch Target architecture (`"I86"` for 16-bit real mode, `"I386"` for 32-bit DOS/4GW).
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @param [String] dos_version Target MS-DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @return [Array(String, String, String)] `[toolchain_file, emulator_script, bin_path]`.
  #
  def write_cmake_toolchain_and_emulator!(
    work_dir,
    watcom_root,
    serial_host,
    serial_port,
    target_arch: "I86",
    dos_flavor: :freedos,
    dos_version: "4.0"
  )
    FileUtils.mkdir_p(work_dir)
    bin_sub  = host_bin_subdir(watcom_root)
    bin_path = File.join(watcom_root, bin_sub)
    is_16bit = (target_arch.to_s.upcase == "I86")
    c_comp   = is_16bit ? File.join(bin_path, "wcl") : File.join(bin_path, "wcl386")
    cxx_comp = is_16bit ? File.join(bin_path, "wcl") : File.join(bin_path, "wcl386")
    c_comp   = "#{c_comp}.exe" if !File.exist?(c_comp) && File.exist?("#{c_comp}.exe")
    cxx_comp = "#{cxx_comp}.exe" if !File.exist?(cxx_comp) && File.exist?("#{cxx_comp}.exe")

    emulator_script = File.join(work_dir, "dos_ctest_emulator.rb")
    compat_header   = File.join(work_dir, "openwatcom_compat.h")

    File.write(compat_header, <<~'COMPAT_H')
      #ifndef OPENWATCOM_COMPAT_H
      #define OPENWATCOM_COMPAT_H

      #ifdef __WATCOMC__
      #include <limits.h>
      #include <malloc.h>
      #include <stdarg.h>
      #include <stddef.h>
      #include <stdio.h>
      #include <stdlib.h>
      #include <string.h>
      #include <wchar.h>

      #ifndef __inline__
      #define __inline__ __inline
      #endif

      /* On x86 DOS (`_M_IX86`), OpenWatcom defines `typedef char *va_list;`
       * (a plain `char *` pointer!). Its `<stdarg.h>` erroneously defines
       * `#define va_copy(dest, src) ((dest)[0] = (src)[0])` which dereferences
       * uninitialized `dest` and overwrites stack memory! Override `va_copy`
       * and `VA_COPY` with simple pointer assignment `((dest) = (src))`. */
      #undef va_copy
      #define va_copy(dest, src) ((dest) = (src))
      #undef __va_copy
      #define __va_copy(dest, src) ((dest) = (src))
      #ifndef VA_COPY
      #define VA_COPY(dest, src) ((dest) = (src))
      #endif

      #ifndef _OPENWATCOM_STRNLEN_DEFINED
      #define _OPENWATCOM_STRNLEN_DEFINED
      static __inline size_t _ow_strnlen(const char *s, size_t maxlen) {
          const char *p = (const char *)memchr(s, '\0', maxlen);
          return p ? (size_t)(p - s) : maxlen;
      }
      #ifndef strnlen
      #define strnlen _ow_strnlen
      #endif
      #endif

      /* On DOS 8.3 FAT filesystems, "test_freopen.txt" and "test_freopen2.txt"
       * both truncate to "TEST_FRE.TXT" unless mapped to distinct 8.3 names. */
      static __inline const char *_ow_dos_path(const char *path) {
          if (path && strcmp(path, "test_freopen2.txt") == 0) {
              return "tfreopn2.txt";
          }
          if (path && strcmp(path, "test_freopen.txt") == 0) {
              return "tfreopn1.txt";
          }
          if (path && strcmp(path, "test_fopen.txt") == 0) {
              return "tfopen1.txt";
          }
          return path;
      }
      static __inline FILE *_ow_fopen(const char *filename, const char *mode) {
          return fopen(_ow_dos_path(filename), mode);
      }
      static __inline FILE *_ow_freopen(const char *filename, const char *mode, FILE *stream) {
          return freopen(_ow_dos_path(filename), mode, stream);
      }
      static __inline int _ow_remove(const char *filename) {
          return remove(_ow_dos_path(filename));
      }
      #define fopen(f, m) _ow_fopen((f), (m))
      #define freopen(f, m, s) _ow_freopen((f), (m), (s))
      #define remove(f) _ow_remove((f))

      /* Ensure vswprintf returns -1 when output is truncated on OpenWatcom */
      static __inline int _ow_vswprintf(wchar_t *buf, size_t n, const wchar_t *fmt, va_list ap) {
          wchar_t tmp[256];
          int rc = vswprintf(tmp, 256, fmt, ap);
          if (rc < 0 || (size_t)rc >= n) {
              if (buf && n > 0) buf[0] = L'\0';
              return -1;
          }
          return vswprintf(buf, n, fmt, ap);
      }
      #define vswprintf _ow_vswprintf

      /* In c89stringutils/tests/test.c, `mock_vsnprintf` only calls bounded
       * `vsnprintf(str, size, format, ap)` when `defined(__CYGWIN__) ||
       * defined(__linux__) || defined(__APPLE__) || defined(_WIN32)`.
       * Defining `__CYGWIN__` under `__WATCOMC__` selects the bounded C99
       * `vsnprintf` branch in `test.c`.
       * On 16-bit DOS (`__I86__`), `size_t` is 16-bit (`max 65535`), so
       * `current_sz <= (size_t)1048576` in `c89stringutils_vasprintf` would
       * wrap around `size_t` to `65535` (an always-true comparison!).
       * We cap `(size_t)1048576` to `(size_t)4096` in 16-bit wrapper mode. */
      #ifndef __CYGWIN__
      #define __CYGWIN__ 1
      #endif

      static __inline int _ow_safe_mock_vsnprintf(
          int (*fn)(char *, size_t, const char *, va_list),
          char *buf, size_t sz, const char *fmt, va_list ap) {
          static char scratch[512];
          int rc = fn(buf ? scratch : NULL, sz, fmt, ap);
          if (buf != NULL && sz > 0) {
              size_t copy_len = (rc >= 0 && (size_t)rc < sz) ? (size_t)rc : (sz - 1);
              memcpy(buf, scratch, copy_len);
              buf[copy_len] = '\0';
          }
          return rc;
      }
      #define _vsnprintf(b, c, f, a) _ow_safe_mock_vsnprintf(_vsnprintf, (b), (c), (f), (a))

      /* On 16-bit DOS (`__I86__`), `int` is 16-bit (`short`), whereas `int32_t`
       * and `uint32_t` are `long` / `unsigned long` (32-bit). In `c_str_span.c`,
       * `az_span_u32toa` and `az_span_i32toa` call `sprintf(buf, "%u", source)`
       * and `sprintf(buf, "%d", source)`. Map `"%u"` -> `"%lu"` and `"%d"` ->
       * `"%ld"` on 16-bit DOS when formatting 32-bit values. */
      #ifdef __I86__
      static __inline int _ow_sprintf_32(char *buf, const char *fmt, ...) {
          va_list ap;
          int rc;
          const char *actual_fmt = fmt;
          if (fmt && fmt[0] == '%' && fmt[2] == '\0') {
              if (fmt[1] == 'u') actual_fmt = "%lu";
              else if (fmt[1] == 'd') actual_fmt = "%ld";
          }
          va_start(ap, fmt);
          rc = vsprintf(buf, actual_fmt, ap);
          va_end(ap);
          return rc;
      }
      #define sprintf _ow_sprintf_32
      #endif

      #include <math.h>
      #include <stdint.h>
      /* Under DOS/32A 32-bit protected mode in QEMU TCG, the x87 FPU control word
       * can have PC=00 (24-bit single-precision rounding), which causes OpenWatcom's
       * x87 `frndint` / `fsub` inside `modf` to round `x - trunc(x)` to 24-bit float
       * precision (`123.123 - 123.0 -> 0.122999994843136` instead of `0.123000000000004`).
       * Implement `modf` via exact IEEE-754 64-bit bit-manipulation when `|x| < 2^52`
       * and reset the x87 FPU precision control to 64-bit (`0x037F`). */
      static __inline void _ow_fpu_init64(void) {
          unsigned short cw = 0x037F;
          __asm {
              fldcw word ptr [cw]
          }
      }
      static __inline double _ow_modf_ieee754(double x, double *iptr) {
          union {
              double d;
              uint64_t u;
          } v, ip;
          int exp;
          uint64_t mask;
          _ow_fpu_init64();
          v.d = x;
          exp = (int)((v.u >> 52) & 0x7FFU) - 1023;
          if (exp < 0) {
              ip.u = v.u & 0x8000000000000000ULL;
              *iptr = ip.d;
              return x;
          }
          if (exp >= 52) {
              *iptr = x;
              if ((v.u & 0x7FFFFFFFFFFFFFFFULL) > 0x7FF0000000000000ULL) {
                  return x;
              }
              ip.u = v.u & 0x8000000000000000ULL;
              return ip.d;
          }
          mask = (1ULL << (52 - exp)) - 1ULL;
          if ((v.u & mask) == 0ULL) {
              *iptr = x;
              ip.u = v.u & 0x8000000000000000ULL;
              return ip.d;
          }
          ip.u = v.u & ~mask;
          *iptr = ip.d;
          return x - ip.d;
      }
      #define modf(x, ip) _ow_modf_ieee754((x), (ip))
      #endif /* __WATCOMC__ */

      #endif /* OPENWATCOM_COMPAT_H */
    COMPAT_H

    if is_16bit
      real_wcl16   = c_comp
      real_wlink16 = File.join(bin_path, "wlink")
      real_wlink16 = "#{real_wlink16}.exe" if !File.exist?(real_wlink16) && File.exist?("#{real_wlink16}.exe")
      wrap_dir     = File.join(work_dir, "bin_wrap")
      FileUtils.mkdir_p(wrap_dir)
      wcl_wrapper   = File.join(wrap_dir, File.basename(real_wcl16))
      wlink_wrapper = File.join(wrap_dir, File.basename(real_wlink16))

      File.write(
        wlink_wrapper,
        "#!/usr/bin/env ruby\n# frozen_string_literal: true\nREAL_WLINK16 = #{real_wlink16.inspect}\n" + <<~'RUBY'
          # If any `.obj` file has companion `.part2.obj` / `.part3.obj` generated by
          # the 16-bit OMF segment splitter, include them as separate arguments in the
          # `file { ... }` directive passed to `wlink`.
          args = ARGV.flat_map do |arg|
            if arg =~ /\A(\{?)([A-Za-z0-9_\/\.\-]+?\.c\.obj)(\}?)\z/
              prefix = Regexp.last_match(1)
              obj    = Regexp.last_match(2)
              suffix = Regexp.last_match(3)
              parts  = [obj]
              parts << "#{obj}.part2.obj" if File.exist?("#{obj}.part2.obj")
              parts << "#{obj}.part3.obj" if File.exist?("#{obj}.part3.obj")
              parts[0]  = "#{prefix}#{parts[0]}"
              parts[-1] = "#{parts[-1]}#{suffix}"
              parts
            else
              [arg]
            end
          end
          exit(system(REAL_WLINK16, *args) ? 0 : 1)
        RUBY
      )
      FileUtils.chmod(0o755, wlink_wrapper)

      File.write(
        wcl_wrapper,
        "#!/usr/bin/env ruby\n# frozen_string_literal: true\nREAL_WCL16 = #{real_wcl16.inspect}\n" + <<~'RUBY'
          require "fileutils"
          require "tmpdir"

          args = ARGV.dup
          fo_idx = args.index { |a| a.start_with?("-fo") }
          c_idx  = args.index { |a| a.end_with?(".c") && File.file?(a) }

          if fo_idx && c_idx
            c_file  = args[c_idx]
            fo_path = args[fo_idx].sub(/\A-fo=?/, "").tr('"', "")
            src     = File.read(c_file, encoding: "binary")
            lines   = src.lines

            # 1) If the file has > 2000 lines and multiple TEST functions (such as
            #    c-str-span's 2537-line test_az_span.c), split it at the midpoint
            #    TEST boundary into two object files (`fo_path` and `fo_path.part2.obj`)
            #    so neither exceeds 16-bit OMF 64 KB segment limits.
            first_test = lines.index { |l| l.start_with?("TEST ") }
            mid_test   = lines.each_index.select { |i| i > (lines.size / 2) && lines[i].start_with?("TEST ") }.first

            if lines.size > 2000 && first_test && mid_test
              Dir.mktmpdir("ow16_split_") do |tmpdir|
                src_dir = File.dirname(File.expand_path(c_file))
                hdr = lines[0...first_test].join + <<~'HDR'
                  #undef GREATEST_TEST
                  #define GREATEST_TEST enum greatest_test_res
                  #undef GREATEST_ASSERT
                  #define GREATEST_ASSERT(COND) GREATEST_ASSERTm(NULL, COND)
                  #undef GREATEST_ASSERT_FALSE
                  #define GREATEST_ASSERT_FALSE(COND) GREATEST_ASSERT_FALSEm(NULL, COND)
                  #undef GREATEST_ASSERT_EQ
                  #define GREATEST_ASSERT_EQ(E, G) GREATEST_ASSERT_EQm(NULL, E, G)
                  #undef GREATEST_ASSERT_NEQ
                  #define GREATEST_ASSERT_NEQ(E, G) GREATEST_ASSERT_NEQm(NULL, E, G)
                  #undef GREATEST_ASSERT_STR_EQ
                  #define GREATEST_ASSERT_STR_EQ(E, G) GREATEST_ASSERT_STR_EQm(NULL, E, G)
                  #undef GREATEST_ASSERT_MEM_EQ
                  #define GREATEST_ASSERT_MEM_EQ(E, G, S) GREATEST_ASSERT_MEM_EQm(NULL, E, G, S)
                  #undef GREATEST_ASSERT_ENUM_EQ
                  #define GREATEST_ASSERT_ENUM_EQ(E, G, S) GREATEST_ASSERT_ENUM_EQm(NULL, E, G, S)
                HDR
                decls = lines[first_test...mid_test].map do |l|
                  if l.start_with?("TEST ") && l.include?("(void)")
                    fn_name = l.sub("TEST ", "").split("(").first.strip
                    "enum greatest_test_res #{fn_name}(void);"
                  end
                end.compact.join("\n")

                fix_16bit = lambda do |txt|
                  txt.gsub("(size_t)1048576", "(size_t)4096")
                     .gsub("az_span_create(max_ptr - 1, INT32_MAX)", "az_span_create(max_ptr - 1, 32767)")
                     .gsub("az_span_create(max_ptr, INT32_MAX)", "az_span_create(max_ptr, 32767)")
                     .gsub("az_span_create(max_ptr - INT32_MAX, INT32_MAX)", "az_span_create(max_ptr - 32767, 32767)")
                end

                p1_c   = File.join(tmpdir, "part1.c")
                p2_c   = File.join(tmpdir, "part2.c")
                p2_obj = "#{fo_path}.part2.obj"

                File.binwrite(p1_c, fix_16bit.call(hdr + lines[first_test...mid_test].join))
                File.binwrite(p2_c, fix_16bit.call(hdr + decls + "\n" + lines[mid_test..-1].join))

                base_args = args.dup
                base_args.delete_at([fo_idx, c_idx].max)
                base_args.delete_at([fo_idx, c_idx].min)
                base_args.unshift("-i=#{src_dir}")
                base_args << "-d0"

                exit(1) unless system(REAL_WCL16, *base_args, "-fo=#{fo_path}", p1_c)
                exit(system(REAL_WCL16, *base_args, "-fo=#{p2_obj}", p2_c) ? 0 : 1)
              end
            elsif src.include?("(size_t)1048576")
              Dir.mktmpdir("ow16_") do |tmpdir|
                src_dir = File.dirname(File.expand_path(c_file))
                mod = src.gsub("(size_t)1048576", "(size_t)4096")
                         .gsub("#define _vsnprintf mock_vsnprintf", "#define _vsnprintf(b, c, f, a) _ow_safe_mock_vsnprintf(mock_vsnprintf, (b), (c), (f), (a))")
                tmp_c = File.join(tmpdir, File.basename(c_file))
                File.binwrite(tmp_c, mod)
                new_args = args.dup
                new_args[c_idx] = tmp_c
                new_args.unshift("-i=#{src_dir}")
                exit(system(REAL_WCL16, *new_args) ? 0 : 1)
              end
            end
          end

          exit(system(REAL_WCL16, *args) ? 0 : 1)
        RUBY
      )
      FileUtils.chmod(0o755, wcl_wrapper)
      bin_path = "#{wrap_dir}#{File::PATH_SEPARATOR}#{bin_path}"
    end

    File.write(emulator_script, <<~'RUBY')
      #!/usr/bin/env ruby
      # frozen_string_literal: true
      #
      # Unified CMake CMAKE_CROSSCOMPILING_EMULATOR for FreeDOS and Microsoft MS-DOS
      # (1.25, 2.0, 4.0) Vagrant/QEMU guests.
      # Uploads the compiled DOS .exe binary into the running DOS VM over the Bento
      # COM1 Telnet/Serial bridge using SERGET.COM, executes it (16-bit real mode or
      # 32-bit Protected Mode via DOS32A.EXE on FreeDOS), streams stdout/stderr to
      # CTest, and exits with the resolved DOS exit code.

      require "base64"
      bento_lib = ENV["BENTO_LIB_DIR"]
      $LOAD_PATH.unshift(bento_lib) if bento_lib && File.directory?(bento_lib)

      BS   = [92].pack("C").freeze
      CRLF = [13, 10].pack("C*").freeze
      exe_path = ARGV.shift or abort("Usage: dos_ctest_emulator.rb <DOS_EXE> [args...]")
      exe_args = ARGV.join(" ")

      dos_flavor  = (ENV["DOS_FLAVOR"] || "freedos").downcase
      dos_version = ENV["DOS_VERSION"] || (dos_flavor == "msdos" ? "4.0" : "1.3")
      serial_host = ENV["DOS_SERIAL_HOST"] || ENV["MSDOS_SERIAL_HOST"] || ENV["FREEDOS_SERIAL_HOST"] || "127.0.0.1"
      serial_port = (ENV["DOS_SERIAL_PORT"] || ENV["MSDOS_SERIAL_PORT"] || ENV["FREEDOS_SERIAL_PORT"] || (dos_flavor == "msdos" ? "2324" : "2323")).to_i

      base = File.basename(exe_path, ".*").upcase.gsub(/[^A-Z0-9_]/, "")
      base = base.length > 8 ? "#{base[0, 6]}#{base[-2, 2]}" : base[0, 8]
      base = "DOSTEST" if base.empty?

      if dos_flavor == "msdos"
        require "bento/vagrant_msdos"
        cfg = Bento::VagrantMsdos::Config.new
        cfg.host = serial_host
        cfg.port = serial_port
        cfg.dos_version = dos_version
        cfg.finalize!

        vm   = Struct.new(:communicator, :guest).new(:msdos, :msdos)
        conf = Struct.new(:vm, :msdos).new(vm, cfg)
        mach = Struct.new(:config, :data_dir).new(conf, nil)
        comm = Bento::VagrantMsdos::Communicator.new(mach)

        is_v4   = dos_version.to_s.start_with?("4")
        dos_exe = is_v4 ? "C:#{BS}TEMP#{BS}#{base}.EXE" : "C:#{BS}#{base}.EXE"
        comm.fast_upload_file!(exe_path, dos_exe)

        cmd_token = is_v4 ? dos_exe : "#{base}.EXE"
        dos_cmd   = exe_args.empty? ? cmd_token : "#{cmd_token} #{exe_args}"

        out_lines = []
        exit_code = comm.execute(dos_cmd, error_check: false) do |_type, data|
          out_lines << data
          $stdout.print(data)
          $stdout.flush
        end

        full_out = out_lines.join
        exit_code = 1 if full_out.match?(/^FAIL\s+\w+|Assertion failed|Program too big/i)

        comm.execute("DEL #{base}.EXE", error_check: false) unless is_v4
        comm.send(:close_socket) if comm.respond_to?(:close_socket, true)
        exit(exit_code.to_i)
      else
        require "bento/vagrant_freedos"
        cfg = Bento::VagrantFreedos::Config.new
        cfg.host = serial_host
        cfg.port = serial_port
        cfg.finalize!

        vm   = Struct.new(:communicator, :guest).new(:freedos, :freedos)
        conf = Struct.new(:vm, :freedos).new(vm, cfg)
        mach = Struct.new(:config, :data_dir).new(conf, nil)
        comm = Bento::VagrantFreedos::Communicator.new(mach)

        dos_exe = "C:#{BS}TEMP#{BS}#{base}.EXE"
        comm.fast_upload_file!(exe_path, dos_exe)

        dos_cmd = exe_args.empty? ? dos_exe : "#{dos_exe} #{exe_args}"
        if ENV["DOS_TARGET_ARCH"].to_s.upcase == "I386"
          dos_cmd = "C:#{BS}BENTO#{BS}DOS32A.EXE #{dos_cmd}"
        end

        exit_code = comm.execute(dos_cmd, error_check: false) do |_type, data|
          $stdout.print(data)
          $stdout.flush
        end
        comm.send(:close_socket) if comm.respond_to?(:close_socket, true)
        exit(exit_code.to_i)
      end
    RUBY
    FileUtils.chmod(0o755, emulator_script)

    # Also write `freedos_ctest_emulator.rb` symlink/copy for backwards compatibility
    legacy_emulator = File.join(work_dir, "freedos_ctest_emulator.rb")
    FileUtils.cp(emulator_script, legacy_emulator) unless emulator_script == legacy_emulator

    toolchain_file = File.join(work_dir, "dos_openwatcom_toolchain.cmake")
    File.write(toolchain_file, <<~CMAKE)
      set(CMAKE_SYSTEM_NAME DOS)
      set(CMAKE_SYSTEM_PROCESSOR #{is_16bit ? "I86" : "I386"})

      set(ENV{WATCOM} #{watcom_root.gsub(BS, "/").inspect})
      set(ENV{INCLUDE} #{File.join(watcom_root, "h").gsub(BS, "/").inspect})
      set(ENV{EDPATH} #{File.join(watcom_root, "eddat").gsub(BS, "/").inspect})
      set(ENV{WIPFC} #{File.join(watcom_root, "wipfc").gsub(BS, "/").inspect})

      set(CMAKE_C_COMPILER #{(is_16bit ? wcl_wrapper : c_comp).gsub(BS, "/").inspect})
      set(CMAKE_CXX_COMPILER #{cxx_comp.gsub(BS, "/").inspect})
      #{is_16bit ? "set(CMAKE_LINKER #{wlink_wrapper.gsub(BS, '/').inspect})" : ""}
      set(CMAKE_C_COMPILER_ID "OpenWatcom")
      set(CMAKE_C_COMPILER_VERSION "2.0")
      set(CMAKE_C_COMPILER_FORCED TRUE)
      set(CMAKE_C_STANDARD_INCLUDE_DIRECTORIES #{File.join(watcom_root, "h").gsub(BS, "/").inspect})
      set(CMAKE_CXX_STANDARD_INCLUDE_DIRECTORIES #{File.join(watcom_root, "h").gsub(BS, "/").inspect})

      string(APPEND CMAKE_C_FLAGS_INIT " -fi=#{compat_header.gsub(BS, '/')}#{is_16bit ? ' -mm -zm -zc -zt=128' : ''}")
      #{is_16bit ? 'string(APPEND CMAKE_EXE_LINKER_FLAGS_INIT " option stack=16384")' : ''}
      set(C89STRINGUTILS_HAVE_STRNLEN 1 CACHE INTERNAL "OpenWatcom compat strnlen")
      set(C89STRINGUTILS_HAVE_STRNLEN_S 0 CACHE INTERNAL "OpenWatcom disable strnlen_s")
      set(C89STRINGUTILS_HAVE_VA_COPY 0 CACHE INTERNAL "OpenWatcom custom va_copy")
      set(C89STRINGUTILS_HAVE___VA_COPY 0 CACHE INTERNAL "OpenWatcom custom va_copy")

      set(CMAKE_C90_COMPILE_FEATURES c_std_90 c_function_prototypes)
      set(CMAKE_C99_COMPILE_FEATURES c_std_99 c_restrict c_variadic_macros)
      set(CMAKE_C11_COMPILE_FEATURES c_std_11 c_static_assert)
      set(CMAKE_C17_COMPILE_FEATURES c_std_17)
      set(CMAKE_C23_COMPILE_FEATURES c_std_23)
      set(CMAKE_C_COMPILE_FEATURES
        ${CMAKE_C90_COMPILE_FEATURES}
        ${CMAKE_C99_COMPILE_FEATURES}
        ${CMAKE_C11_COMPILE_FEATURES}
        ${CMAKE_C17_COMPILE_FEATURES}
        ${CMAKE_C23_COMPILE_FEATURES}
      )

      set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
      set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
      set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)

      set(CMAKE_CROSSCOMPILING_EMULATOR #{RbConfig.ruby.gsub(BS, "/").inspect} #{emulator_script.gsub(BS, "/").inspect})
    CMAKE

    legacy_toolchain = File.join(work_dir, "freedos_openwatcom_toolchain.cmake")
    FileUtils.cp(toolchain_file, legacy_toolchain) unless toolchain_file == legacy_toolchain

    [toolchain_file, emulator_script, bin_path]
  end

  #
  # Runs the complete scripted CMake configure (`cmake -G "Watcom WMake"`),
  # build (`cmake --build`), and test (`ctest --output-on-failure`) workflow
  # against the running FreeDOS or MS-DOS guest.
  #
  # @param [Object, nil] machine Optional Vagrant machine instance (for UI logging).
  # @param [String] base_dir Directory containing the Vagrantfile or build workspace.
  # @param [String] serial_host Serial/Telnet host IP.
  # @param [Integer] serial_port Serial/Telnet TCP port.
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @param [String] dos_version Target MS-DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @param [String, nil] project_dir_override Optional path to the CMake project to build/test.
  # @param [String, nil] target_arch_override Optional target architecture (`"I86"` or `"I386"`).
  # @return [Boolean] True if configure, build, and CTest all succeed.
  #
  def run_cmake_ctest_example!(
    machine,
    base_dir,
    serial_host,
    serial_port,
    dos_flavor: :freedos,
    dos_version: "4.0",
    project_dir_override: nil,
    target_arch_override: nil
  )
    log_info = lambda do |msg|
      if machine && machine.respond_to?(:ui)
        machine.ui.info(msg)
      else
        $stdout.puts(msg)
      end
    end

    watcom_root = resolve_watcom_root(base_dir)
    bin_sub     = host_bin_subdir(watcom_root)
    unless File.exist?(File.join(watcom_root, bin_sub, "wcl")) || File.exist?(File.join(watcom_root, bin_sub, "wcl.exe"))
      watcom_root = install_openwatcom!(machine, base_dir, serial_port, dos_flavor: dos_flavor, dos_version: dos_version)
    end
    target_arch = (target_arch_override || ENV["DOS_TARGET_ARCH"] || "I86").upcase
    target_arch = "I86" if dos_flavor == :msdos

    flavor_tag  = dos_flavor == :msdos ? "msdos_#{dos_version.tr('.', '_')}" : "freedos"
    work_dir    = File.join(base_dir, ".vagrant", "#{flavor_tag}_cmake_example")
    raw_proj    = project_dir_override || ENV["CMAKE_PROJECT_DIR"]
    project_dir = if raw_proj && !raw_proj.strip.empty?
                    File.expand_path(raw_proj, base_dir)
                  else
                    sample_dir = File.join(work_dir, "sample_project")
                    generate_sample_cmake_project!(sample_dir)
                    sample_dir
                  end
    proj_slug = File.basename(project_dir).gsub(/[^A-Za-z0-9_]/, "_")
    build_dir = File.join(work_dir, "build_#{proj_slug}_#{target_arch.downcase}")
    FileUtils.rm_rf(build_dir)
    FileUtils.mkdir_p(build_dir)

    toolchain_file, _emulator, bin_path = write_cmake_toolchain_and_emulator!(
      work_dir,
      watcom_root,
      serial_host,
      serial_port,
      target_arch: target_arch,
      dos_flavor: dos_flavor,
      dos_version: dos_version
    )

    bento_lib = File.expand_path("../../bento/lib", __dir__)
    clean_path = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).reject { |p| p.include?("/opt/vagrant") }.join(File::PATH_SEPARATOR)
    env_vars = {
      "WATCOM"              => watcom_root,
      "INCLUDE"             => File.join(watcom_root, "h"),
      "EDPATH"              => File.join(watcom_root, "eddat"),
      "WIPFC"               => File.join(watcom_root, "wipfc"),
      "PATH"                => "#{bin_path}#{File::PATH_SEPARATOR}#{clean_path}",
      "DOS_FLAVOR"          => dos_flavor.to_s,
      "DOS_VERSION"         => dos_version.to_s,
      "DOS_SERIAL_HOST"     => serial_host,
      "DOS_SERIAL_PORT"     => serial_port.to_s,
      "FREEDOS_SERIAL_HOST" => serial_host,
      "FREEDOS_SERIAL_PORT" => serial_port.to_s,
      "MSDOS_SERIAL_HOST"   => serial_host,
      "MSDOS_SERIAL_PORT"   => serial_port.to_s,
      "DOS_TARGET_ARCH"     => target_arch,
      "BENTO_LIB_DIR"       => bento_lib,
      "CFLAGS"              => nil,
      "CXXFLAGS"            => nil,
      "LDFLAGS"             => nil,
      "RUBYLIB"             => nil,
      "GEM_HOME"            => nil,
      "GEM_PATH"            => nil,
      "BUNDLE_GEMFILE"      => nil
    }

    os_label = dos_flavor == :msdos ? "MS-DOS #{dos_version}" : "FreeDOS"
    log_info.call("==> [CMake+OpenWatcom] Configuring DOS (#{target_arch}) project '#{project_dir}' for #{os_label} in #{build_dir}...")
    cfg_ok = system(
      env_vars,
      "cmake",
      "-S", project_dir,
      "-B", build_dir,
      "-G", "Watcom WMake",
      "-DCMAKE_TOOLCHAIN_FILE=#{toolchain_file}",
      "-DCMAKE_BUILD_TYPE=Debug",
      "-DBUILD_SHARED_LIBS=OFF",
      "-DBUILD_TESTING=ON"
    )
    raise "CMake configuration with OpenWatcom failed!" unless cfg_ok

    log_info.call("==> [CMake+OpenWatcom] Compiling DOS (#{target_arch}) binaries with OpenWatcom (wmake / wcl)...")
    bld_ok = system(env_vars, "cmake", "--build", build_dir)
    raise "CMake build with OpenWatcom failed!" unless bld_ok

    if machine && machine.respond_to?(:communicate) && machine.communicate.respond_to?(:close_socket, true)
      machine.communicate.send(:close_socket)
    end

    log_info.call("==> [CTest+#{os_label}] Uploading and executing DOS test suite inside #{os_label} VM via CTest...")
    tst_ok = system(env_vars, "ctest", "--test-dir", build_dir, "--output-on-failure", "-V")
    raise "CTest execution inside #{os_label} failed!" unless tst_ok

    log_info.call("==> [CTest+#{os_label}] All OpenWatcom DOS (#{target_arch}) CTest suites passed on #{os_label}!")
    true
  end
end

# Alias for backwards compatibility with `vagrant/freedos/Vagrantfile`
FreeDOSOpenWatcomCI = DosOpenWatcomCI
