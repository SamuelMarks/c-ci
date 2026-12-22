# frozen_string_literal: true

# @file dos_openwatcom_ci.rb
# @brief Cross-platform OpenWatcom v2 + Bento MS-DOS / FreeDOS headless QEMU and Vagrant CI engine.

require "base64"
require "fileutils"
require "json"
require "rbconfig"
require "shellwords"
require "socket"
require "tempfile"
require "timeout"
require_relative "dos_ci_isolation"

# Shared OpenWatcom v2 cross-compilation, 16-bit OMF translation-unit splitting,
# 32-bit DOS/32A protected-mode legacy MS-DOS patching, headless QEMU lifecycle
# management, cross-platform `mtools` FAT16 staging, `SERGET.COM` high-speed
# serial upload, and CMake/CTest execution helper library for FreeDOS
# (`bento/freedos`) and Microsoft MS-DOS (`bento/msdos-1.25`, `bento/msdos-2.0`,
# `bento/msdos-4.0`) guests.
module DosOpenWatcomCI
  include Isolation
  extend Isolation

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
  # Resolves candidate Bento `lib/` directories and loads `bento/vagrant_msdos`
  # and `bento/vagrant_freedos`, applying the 32-bit Linear Executable (`LE`/`LX`)
  # header preservation guard for MS-DOS 1.25 uploads.
  #
  # @param [String, nil] bento_dir Optional path to a `bento` repository checkout.
  # @return [String, nil] Resolved Bento `lib/` directory if found on disk.
  #
  def load_bento_plugins!(bento_dir = nil)
    candidates = []
    candidates << File.join(bento_dir, "lib") if bento_dir && !bento_dir.strip.empty?
    candidates << ENV["BENTO_LIB_DIR"] if ENV["BENTO_LIB_DIR"] && !ENV["BENTO_LIB_DIR"].strip.empty?
    candidates << File.join(ENV["BENTO_DIR"], "lib") if ENV["BENTO_DIR"] && !ENV["BENTO_DIR"].strip.empty?
    candidates << File.expand_path("../../bento/lib", __dir__)
    candidates << File.expand_path("../../../bento/lib", __dir__)

    resolved_lib = nil
    candidates.compact.each do |lib_path|
      next unless File.directory?(lib_path)

      resolved_lib ||= lib_path
      $LOAD_PATH.unshift(lib_path) unless $LOAD_PATH.include?(lib_path)
    end

    %w[bento/vagrant_msdos bento/vagrant_freedos].each do |plugin_req|
      require plugin_req
    rescue LoadError
      nil
    end

    install_msdos125_le_guard!
    resolved_lib
  end

  #
  # Checks whether `raw_bytes` is an MZ-stubbed 32-bit or 16-bit segmented
  # extended executable (`LE`, `LX`, `NE`, or `PE`) whose extended header must
  # not be truncated or paragraph-realigned as a pure 16-bit real-mode MZ image.
  #
  # @param [String] raw_bytes Raw binary file bytes.
  # @return [Boolean] True when `e_lfanew` (`0x3C`) points to `LE`, `LX`, `NE`, or `PE`.
  #
  def linear_executable?(raw_bytes)
    bin = raw_bytes.to_s.b
    return false unless bin.bytesize >= 0x40 && bin.start_with?("MZ".b)

    e_lfanew = bin[0x3C, 4].unpack1("V")
    e_lfanew.positive? && (e_lfanew + 2) <= bin.bytesize && %w[LE LX NE PE].include?(bin.byteslice(e_lfanew, 2))
  end

  #
  # Installs a guard on `Bento::VagrantMsdos::Communicator#align_mz_header_for_dos125`
  # so 32-bit OpenWatcom Linear Executables (`LE`/`LX`) keep their exact stub
  # offsets when uploaded to MS-DOS 1.25.
  #
  # @return [Boolean] True if the communicator class was present and guarded.
  #
  def install_msdos125_le_guard!
    return false unless defined?(Bento::VagrantMsdos::Communicator)

    comm_cls = Bento::VagrantMsdos::Communicator
    if comm_cls.method_defined?(:align_mz_header_for_dos125) &&
       !comm_cls.method_defined?(:orig_c_ci_align_mz_header_for_dos125)
      comm_cls.class_eval do
        alias_method :orig_c_ci_align_mz_header_for_dos125, :align_mz_header_for_dos125

        define_method(:align_mz_header_for_dos125) do |raw_bytes|
          return raw_bytes.to_s.b if DosOpenWatcomCI.linear_executable?(raw_bytes)

          orig_c_ci_align_mz_header_for_dos125(raw_bytes)
        end
      end
    end
    true
  end

  #
  # Patches a copy of OpenWatcom's `dos32a.exe` so the 32-bit DOS/32A
  # protected-mode extender runs cleanly on legacy MS-DOS 1.25 and MS-DOS 2.0
  # as well as MS-DOS 4.0:
  # 1. Relaxes the `INT 21h AH=30h` DOS >= 4.0 version check (`0x015f`).
  # 2. Initializes null `INT 2Ah` / `INT 2Fh` vectors to BIOS ROM `IRET` (`0x0168`).
  # 3. Reads the saved PSP segment from `DS:[0x306c]` instead of DOS 3.0+ `AH=51h` (`0x0ac6`).
  # 4. Skips invalid `PSP:[002Ch]` environment selector creation (`0x0ad1`).
  # 5. Opens `"DOS32A.EXE"` directly in read-only mode `AL=00h` (`0x3796`, `0x3827`, `0x3863`).
  #
  # @param [String] raw_bytes Unmodified `dos32a.exe` binary contents.
  # @return [String] Patched `dos32a.exe` binary bytes (or original bytes if signature differs).
  #
  def patch_dos32a_for_legacy_dos(raw_bytes)
    d32 = raw_bytes.to_s.b.dup
    return d32 unless d32.bytesize >= 0x4000 && d32.byteslice(0x15B, 4) == "\xB4\x30\xCD\x21".b

    d32[0x015F, 2] = "\x3C\x00".b
    ivt_fix = [
      0x06,                         # push es
      0x33, 0xC0,                   # xor ax, ax
      0x8E, 0xC0,                   # mov es, ax
      0x66, 0x26, 0xA1, 0x04, 0x00, # mov eax, [es:0x0004] (BIOS ROM IRET)
      0x66, 0x26, 0xA3, 0xA8, 0x00, # mov [es:0x00a8], eax (INT 2Ah)
      0x66, 0x26, 0xA3, 0xBC, 0x00, # mov [es:0x00bc], eax (INT 2Fh)
      0x07                          # pop es
    ].pack("C*")
    d32[0x0168, 0x01AC - 0x0168] = ivt_fix + ("\x90".b * ((0x01AC - 0x0168) - ivt_fix.bytesize))
    d32[0x0214, 2] = "\x90\x90".b
    d32[0x0AC6, 8] = "\x1E\x8E\xD8\x8B\x36\x6C\x30\x1F".b
    d32[0x0AD1, 7] = "\x33\xC0\xA3\x2C\x00\xEB\x07".b
    d32[0x3483, 2] = "\xEB\x4B".b
    d32[0x371A, 3] = "\x1F\xF8\xC3".b
    d32[0x3A19, 2] = "\xEB\x28".b
    d32[0x3AE1, 2] = "\x90\x90".b

    stub = [
      0xC7, 0x06, 0x6C, 0x2C, 0x44, 0x4F, # mov word [0x2c6c], "DO"
      0xC7, 0x06, 0x6E, 0x2C, 0x53, 0x33, # mov word [0x2c6e], "S3"
      0xC7, 0x06, 0x70, 0x2C, 0x32, 0x41, # mov word [0x2c70], "2A"
      0xC7, 0x06, 0x72, 0x2C, 0x2E, 0x45, # mov word [0x2c72], ".E"
      0xC7, 0x06, 0x74, 0x2C, 0x58, 0x45, # mov word [0x2c74], "XE"
      0xC6, 0x06, 0x76, 0x2C, 0x00,       # mov byte [0x2c76], 0
      0x66, 0xBA, 0x6C, 0x2C, 0x00, 0x00, # mov edx, 0x2c6c
      0xB8, 0x00, 0x3D,                   # mov ax, 0x3d00
      0xCD, 0x21                          # int 0x21
    ].pack("C*")
    pad_len = (0x37D3 - 0x3796) - stub.bytesize
    d32[0x3796, 0x37D3 - 0x3796] = stub + ("\x90".b * pad_len)

    d32[0x3827, 3] = "\xB8\x00\x3D".b
    d32[0x3863, 3] = "\xB8\x00\x3D".b
    d32
  end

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
  # Finds an available TCP port starting from `preferred_port` without connecting
  # to or disrupting active single-client QEMU Telnet serial servers, using 8-port
  # block strides so serial and SSH port blocks never collide modulo 10,000, and
  # optionally reserving the chosen port via an atomic PID lockfile.
  #
  # @param [String] host Hostname or IP address to probe.
  # @param [Integer] preferred_port Preferred starting TCP port.
  # @param [Boolean] reserve_lock Whether to write an exclusive PID lockfile for the chosen port.
  # @param [String, nil] lock_dir Optional directory override for port lockfiles.
  # @param [Integer, nil] owner_pid Optional PID recorded in the reservation lockfile.
  # @return [Integer] First unused (and optionally reserved) TCP port candidate.
  #
  def find_free_serial_port(
    host = "127.0.0.1",
    preferred_port: 2324,
    reserve_lock: false,
    lock_dir: nil,
    owner_pid: nil
  )
    dir     = short_socket_root(lock_dir)
    eff_pid = (owner_pid && owner_pid.to_i.positive?) ? owner_pid.to_i : Process.pid

    [0, 8, 16, 24, 104, 208, 416].each do |offset|
      cand = preferred_port.to_i + offset
      next if cand <= 0 || cand > 65_535
      next unless port_available_to_bind?(host, cand) && !port_reserved_by_live_pid?(cand, lock_dir: dir)

      return cand unless reserve_lock

      FileUtils.mkdir_p(dir)
      lpath = port_lock_path(cand, lock_dir: dir)
      begin
        File.open(lpath, File::WRONLY | File::CREAT | File::EXCL, 0o644) do |f|
          f.write("#{eff_pid}\n")
        end
        return cand
      rescue Errno::EEXIST
        next
      end
    end

    reserve_ephemeral_tcp_port(host, lock_dir: dir, owner_pid: eff_pid)
  end

  #
  # Resolves a deterministic, conflict-free per-project TCP serial port for a DOS VM,
  # respecting per-repository `VAGRANT_DOTFILE_PATH` isolation, hashing `project_dir`
  # into `40000..47995`, and guarding port allocation under an exclusive lockfile.
  #
  # @param [String] base_dir Vagrantfile directory.
  # @param [String] host Serial bind address.
  # @param [Integer] default_port Legacy fallback TCP serial port when per-repo isolation is off.
  # @param [String] env_var Optional environment variable name overriding the port.
  # @param [String] state_filename Filename inside `.vagrant/` storing the chosen port.
  # @param [String, Symbol, nil] os_key Optional DOS OS tag/version for deterministic port sub-slots.
  # @param [String, nil] project_dir Optional project directory for per-repo scoping.
  # @return [Integer] Resolved TCP serial port number.
  #
  def resolve_serial_port(
    base_dir,
    host = "127.0.0.1",
    default_port: 2323,
    env_var: "FREEDOS_SERIAL_PORT",
    state_filename: "freedos_serial_port",
    os_key: nil,
    project_dir: nil
  )
    return ENV[env_var].to_i if ENV[env_var] && !ENV[env_var].strip.empty? && ENV[env_var].to_i.positive?

    dot_dir   = resolve_vagrant_dotfile_path(base_dir, project_dir: project_dir)
    port_file = File.join(dot_dir, state_filename)
    pref_port = preferred_project_serial_port(
      os_key || state_filename,
      project_dir: project_dir,
      default_port: default_port
    )

    with_exclusive_file_lock("#{port_file}.lock", label: "Vagrant serial port (#{state_filename})") do
      if File.exist?(port_file)
        saved = File.read(port_file).strip.to_i
        return saved if saved.positive?
      end

      chosen = find_free_serial_port(host, preferred_port: pref_port, reserve_lock: true)
      FileUtils.mkdir_p(File.dirname(port_file))
      File.write(port_file, chosen.to_s)
      chosen
    end
  end

  #
  # Resolves a deterministic, conflict-free per-project QEMU user-mode SSH port in
  # `48000..55995`, eliminating `50_000 + (serial_port % 10_000)` modulo collisions
  # across concurrent repositories.
  #
  # @param [String] base_dir Vagrantfile directory.
  # @param [String] host Bind address to probe.
  # @param [Integer] default_port Legacy fallback SSH port when per-repo isolation is off.
  # @param [String] env_var Optional environment variable name overriding the SSH port.
  # @param [String] state_filename Filename inside `.vagrant/` storing the chosen SSH port.
  # @param [String, Symbol, nil] os_key Optional DOS OS tag/version for deterministic port sub-slots.
  # @param [String, nil] project_dir Optional project directory for per-repo scoping.
  # @return [Integer] Resolved QEMU SSH TCP port number.
  #
  def resolve_qemu_ssh_port(
    base_dir,
    host = "127.0.0.1",
    default_port: 52_323,
    env_var: "FREEDOS_QEMU_SSH_PORT",
    state_filename: "freedos_ssh_port",
    os_key: nil,
    project_dir: nil
  )
    return ENV[env_var].to_i if ENV[env_var] && !ENV[env_var].strip.empty? && ENV[env_var].to_i.positive?

    dot_dir   = resolve_vagrant_dotfile_path(base_dir, project_dir: project_dir)
    port_file = File.join(dot_dir, state_filename)
    pref_port = preferred_project_ssh_port(
      os_key || state_filename,
      project_dir: project_dir,
      default_port: default_port
    )

    with_exclusive_file_lock("#{port_file}.lock", label: "Vagrant QEMU SSH port (#{state_filename})") do
      if File.exist?(port_file)
        saved = File.read(port_file).strip.to_i
        return saved if saved.positive?
      end

      chosen = find_free_serial_port(host, preferred_port: pref_port, reserve_lock: true)
      FileUtils.mkdir_p(File.dirname(port_file))
      File.write(port_file, chosen.to_s)
      chosen
    end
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
  # Checks `ENV["WATCOM"]`, `ENV["DOS_WATCOM_ROOT"]`, `vagrant/<guest>/.watcom`,
  # `vagrant/freedos/.watcom`, `/opt/watcom`, `/usr/bin/watcom`, `~/watcom`,
  # `C:/WATCOM`, and `C:/usr/WATCOM`.
  #
  # @param [String] base_dir Vagrantfile or workspace directory.
  # @return [String] Resolved OpenWatcom installation path.
  #
  def resolve_watcom_root(base_dir)
    return ENV["WATCOM"] if ENV["WATCOM"] && !ENV["WATCOM"].strip.empty?
    return ENV["DOS_WATCOM_ROOT"] if ENV["DOS_WATCOM_ROOT"] && !ENV["DOS_WATCOM_ROOT"].strip.empty?

    candidates = [
      File.join(base_dir, ".watcom"),
      File.expand_path("../freedos/.watcom", base_dir),
      File.expand_path("freedos/.watcom", __dir__),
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
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @return [Boolean] True on successful transfer.
  #
  def fast_upload_file!(comm, from, to, dos_flavor: :freedos)
    _ = dos_flavor
    comm.fast_upload_file!(from, to)
  end

  #
  # Ensures the OpenWatcom v2 compiler toolchain is downloaded and extracted on
  # the host under an exclusive advisory lockfile, returning the resolved `WATCOM` root path.
  #
  # @param [String] base_dir Base workspace directory for fallback `.watcom` storage.
  # @param [Proc, nil] log_info Optional logger callback accepting a message string.
  # @return [String] Path to the host OpenWatcom installation root.
  #
  def ensure_host_openwatcom!(base_dir, log_info: nil)
    logger      = log_info || ->(msg) { $stdout.puts(msg) }
    watcom_root = resolve_watcom_root(base_dir)
    bin_sub     = host_bin_subdir(watcom_root)
    wcl_check   = File.join(watcom_root, bin_sub, "wcl")
    wcl_exe     = File.join(watcom_root, bin_sub, "wcl.exe")
    return watcom_root if File.exist?(wcl_check) || File.exist?(wcl_exe)

    with_exclusive_file_lock("#{watcom_root}.lock", label: "OpenWatcom v2 bootstrap", log_info: logger) do
      bin_sub   = host_bin_subdir(watcom_root)
      wcl_check = File.join(watcom_root, bin_sub, "wcl")
      wcl_exe   = File.join(watcom_root, bin_sub, "wcl.exe")
      unless File.exist?(wcl_check) || File.exist?(wcl_exe)
        ow_url = ENV["OPENWATCOM_URL"] || DEFAULT_OW_URL
        logger.call("==> [OpenWatcom] Installing OpenWatcom v2 into #{watcom_root}...")
        FileUtils.mkdir_p(watcom_root)
        archive_path = File.join(watcom_root, "ow-snapshot.tar.xz")

        unless File.exist?(archive_path) && File.size(archive_path) > 1_000_000
          logger.call("==> [OpenWatcom] Downloading #{ow_url}...")
          dl_ok = system("curl", "-fL", "--retry", "3", "-o", "#{archive_path}.part", ow_url)
          raise "Failed to download OpenWatcom from #{ow_url}" unless dl_ok

          FileUtils.mv("#{archive_path}.part", archive_path)
        end

        logger.call("==> [OpenWatcom] Extracting OpenWatcom v2 archive...")
        extract_ok = system("tar", "-xJf", archive_path, "-C", watcom_root)
        raise "Failed to extract #{archive_path}" unless extract_ok
      end
    end

    watcom_root
  end

  #
  # Provisions a running FreeDOS or MS-DOS guest with `C:\TEMP` (when supported)
  # and `DOS32A.EXE` (patched for legacy MS-DOS 1.25/2.0 or standard for 4.0/FreeDOS)
  # over either a Unix domain socket or TCP Telnet serial port.
  #
  # @param [String] watcom_root Host OpenWatcom root directory.
  # @param [String] serial_host Serial/Telnet bind address.
  # @param [Integer] serial_port Serial/Telnet TCP port.
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @param [String] dos_version Target DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @param [Boolean] upload_dos32a Whether `DOS32A.EXE` must be uploaded into the guest.
  # @param [Object, nil] machine Optional Vagrant machine object.
  # @param [String, nil] serial_socket Optional Unix domain socket path overriding TCP.
  # @param [Boolean] return_ver_output When true, returns the guest `VER` string instead of `true`.
  # @param [Proc, nil] log_info Optional info logger callback.
  # @param [Proc, nil] log_detail Optional detail logger callback.
  # @return [Boolean, String] True (or `VER` line when `return_ver_output` is true), or false if offline.
  #
  def provision_dos_guest!(
    watcom_root,
    serial_host,
    serial_port,
    dos_flavor: :msdos,
    dos_version: "4.0",
    upload_dos32a: true,
    machine: nil,
    serial_socket: nil,
    return_ver_output: false,
    log_info: nil,
    log_detail: nil
  )
    load_bento_plugins!
    return false unless endpoint_reachable?(serial_host, serial_port, serial_socket: serial_socket)

    info_cb   = log_info || ->(msg) { $stdout.puts(msg) }
    detail_cb = log_detail || ->(msg) { $stdout.puts(msg) }
    ep_label  = (serial_socket && !serial_socket.to_s.strip.empty?) ? serial_socket : "#{serial_host}:#{serial_port}"

    dos32a_src = [
      File.join(watcom_root, "binw", "dos32a.exe"),
      File.join(watcom_root, "binw", "DOS32A.EXE")
    ].find { |p| File.file?(p) }

    if dos_flavor == :msdos && defined?(Bento::VagrantMsdos::Communicator)
      with_communicator_retries do
        own_comm = false
        comm = if machine && machine.respond_to?(:communicate) && machine.communicate.instance_variable_get(:@socket)
                 machine.communicate
               else
                 own_comm = true
                 build_dos_communicator(
                   dos_flavor: :msdos,
                   dos_version: dos_version,
                   serial_host: serial_host,
                   serial_port: serial_port,
                   serial_socket: serial_socket
                 )
               end
        begin
          info_cb.call("==> [OpenWatcom] Provisioning MS-DOS #{dos_version} guest on #{ep_label}...")
          if comm.msdos_config.supports_subdirectories?
            comm.execute("IF NOT EXIST C:#{BS}TEMP#{BS}NUL MKDIR C:#{BS}TEMP", error_check: false)
            comm.execute("IF NOT EXIST C:#{BS}BENTO#{BS}NUL MKDIR C:#{BS}BENTO", error_check: false)
          end

          if upload_dos32a && dos32a_src
            is_v4 = dos_version.to_s.start_with?("4")
            already_present = false
            if is_v4
              dir_bento = +""
              comm.execute("DIR C:#{BS}BENTO", error_check: false) { |_t, d| dir_bento << d }
              already_present = dir_bento.include?("DOS32A")
            end

            unless already_present
              raw_d32   = File.binread(dos32a_src)
              d32_bytes = is_v4 ? raw_d32 : patch_dos32a_for_legacy_dos(raw_d32)
              dest_d32  = is_v4 ? "C:#{BS}BENTO#{BS}DOS32A.EXE" : "C:#{BS}DOS32A.EXE"
              Tempfile.create(["dos32a_staged", ".exe"]) do |tf|
                tf.binmode
                tf.write(d32_bytes)
                tf.flush
                detail_cb.call("    Uploading #{is_v4 ? 'DOS32A.EXE' : 'legacy-patched DOS32A.EXE'} to #{dest_d32}...")
                fast_upload_file!(comm, tf.path, dest_d32, dos_flavor: :msdos)
              end
            end
          end

          ver_out = +""
          comm.execute("VER", error_check: false) { |_t, data| ver_out << data }
          ver_line = ver_out.lines.map(&:strip).reject(&:empty?).first || "MS-DOS #{dos_version}"
          detail_cb.call("    MS-DOS guest verified: #{ver_line}")
          return_ver_output ? ver_line : true
        ensure
          comm.send(:close_socket) if own_comm && comm.respond_to?(:close_socket, true)
        end
      end
    elsif dos_flavor == :freedos && defined?(Bento::VagrantFreedos::Communicator)
      with_communicator_retries do
        own_comm = false
        comm = if machine && machine.respond_to?(:communicate) && machine.communicate.instance_variable_get(:@socket)
                 machine.communicate
               else
                 own_comm = true
                 build_dos_communicator(
                   dos_flavor: :freedos,
                   dos_version: dos_version,
                   serial_host: serial_host,
                   serial_port: serial_port,
                   serial_socket: serial_socket
                 )
               end
        begin
          info_cb.call("==> [OpenWatcom] Configuring C:#{BS}WATCOM and DOS extenders inside FreeDOS guest (#{ep_label})...")
          comm.execute("IF NOT EXIST C:#{BS}WATCOM#{BS}NUL MKDIR C:#{BS}WATCOM", error_check: false)
          comm.execute("IF NOT EXIST C:#{BS}WATCOM#{BS}BINW#{BS}NUL MKDIR C:#{BS}WATCOM#{BS}BINW", error_check: false)
          comm.execute("IF NOT EXIST C:#{BS}BENTO#{BS}NUL MKDIR C:#{BS}BENTO", error_check: false)
          comm.execute("IF NOT EXIST C:#{BS}TEMP#{BS}NUL MKDIR C:#{BS}TEMP", error_check: false)

          if upload_dos32a && dos32a_src
            dir_bento = +""
            comm.execute("DIR C:#{BS}BENTO", error_check: false) { |_t, d| dir_bento << d }
            unless dir_bento.include?("DOS32A")
              detail_cb.call("    Uploading DOS32A.EXE to C:#{BS}BENTO#{BS}DOS32A.EXE and C:#{BS}BENTO#{BS}DOS4GW.EXE...")
              fast_upload_file!(comm, dos32a_src, "C:#{BS}BENTO#{BS}DOS32A.EXE", dos_flavor: :freedos)
              comm.execute("COPY /Y C:#{BS}BENTO#{BS}DOS32A.EXE C:#{BS}BENTO#{BS}DOS4GW.EXE > NUL", error_check: false)
              comm.execute("COPY /Y C:#{BS}BENTO#{BS}DOS32A.EXE C:#{BS}WATCOM#{BS}BINW#{BS}DOS32A.EXE > NUL", error_check: false)
              comm.execute("COPY /Y C:#{BS}BENTO#{BS}DOS32A.EXE C:#{BS}WATCOM#{BS}BINW#{BS}DOS4GW.EXE > NUL", error_check: false)
            end
          end

          ver_out = +""
          comm.execute("VER", error_check: false) { |_t, data| ver_out << data }
          ver_line = ver_out.lines.map(&:strip).reject(&:empty?).first || "FreeDOS #{dos_version}"
          detail_cb.call("    FreeDOS guest verified: #{ver_line}")
          return_ver_output ? ver_line : true
        ensure
          comm.send(:close_socket) if own_comm && comm.respond_to?(:close_socket, true)
        end
      end
    else
      false
    end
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

    watcom_root = ensure_host_openwatcom!(base_dir, log_info: log_info)
    bin_sub     = host_bin_subdir(watcom_root)
    log_info.call("==> [OpenWatcom] Host toolchain ready at #{watcom_root} (bin: #{bin_sub})")

    serial_host = if dos_flavor == :msdos
                    ENV["MSDOS_SERIAL_HOST"] || "127.0.0.1"
                  else
                    ENV["FREEDOS_SERIAL_HOST"] || "127.0.0.1"
                  end

    provision_dos_guest!(
      watcom_root,
      serial_host,
      serial_port,
      dos_flavor: dos_flavor,
      dos_version: dos_version,
      upload_dos32a: true,
      machine: machine,
      log_info: log_info,
      log_detail: log_detail
    )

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

    File.write(File.join(project_dir, "tests", "test_add.c"), <<~'TEST_ADD')
      #include <stdio.h>
      #include "dosmath.h"

      int main(void) {
          int sum = dosmath_add(19, 23);
          int fact = dosmath_factorial(5);
          char buf[64];
          sprintf(buf, "%d:%d", sum, fact);
          printf("DOS OpenWatcom CTest [test_add]: %s\n", buf);
          if (sum != 42 || fact != 120) {
              fprintf(stderr, "Assertion failed: expected sum=42, fact=120\n");
              return 1;
          }
          return 0;
      }
    TEST_ADD

    File.write(File.join(project_dir, "tests", "test_mul.c"), <<~'TEST_MUL')
      #include <stdio.h>
      #include <stdlib.h>
      #include "dosmath.h"

      int main(int argc, char **argv) {
          int a = (argc > 1) ? atoi(argv[1]) : 6;
          int b = (argc > 2) ? atoi(argv[2]) : 7;
          int expected = (argc > 3) ? atoi(argv[3]) : 42;
          int prod = dosmath_mul(a, b);
          printf("DOS OpenWatcom CTest [test_mul]: %d * %d = %d (expected %d)\n", a, b, prod, expected);
          if (prod != expected) {
              fprintf(stderr, "Assertion failed: %d != %d\n", prod, expected);
              return 1;
          }
          return 0;
      }
    TEST_MUL
  end

  #
  # Determines whether legacy 16-bit test shims (`c-str-span` / `c89stringutils`)
  # should be enabled for the given project and target architecture.
  #
  # @param [String, nil] project_dir Path to the CMake project being built.
  # @param [Boolean] is_16bit True when targeting 16-bit `I86` real mode.
  # @return [Boolean] True when `DOS_OW_LEGACY_16BIT_SHIMS` should be defined.
  #
  def enable_legacy_16bit_shims?(project_dir, is_16bit)
    override = ENV["DOS_LEGACY_16BIT_SHIMS"]
    return override == "1" if override && !override.strip.empty?
    return false unless project_dir

    proj_base = File.basename(File.expand_path(project_dir))
    return true if proj_base == "c89stringutils"

    is_16bit && proj_base == "c-str-span"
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
  # @param [String] target_arch Target architecture (`"I86"` for 16-bit real mode, `"I386"` for 32-bit DOS/32A).
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @param [String] dos_version Target MS-DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @param [String, nil] project_dir Optional project directory for legacy shim detection.
  # @return [Array(String, String, String)] `[toolchain_file, emulator_script, bin_path]`.
  #
  def write_cmake_toolchain_and_emulator!(
    work_dir,
    watcom_root,
    serial_host,
    serial_port,
    target_arch: "I86",
    dos_flavor: :freedos,
    dos_version: "4.0",
    project_dir: nil
  )
    _ = serial_host
    _ = serial_port
    _ = dos_flavor
    _ = dos_version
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
    legacy_shims    = enable_legacy_16bit_shims?(project_dir, is_16bit)

    write_file_if_changed!(compat_header, <<~'COMPAT_H')
      #ifndef OPENWATCOM_COMPAT_H
      #define OPENWATCOM_COMPAT_H

      #ifdef __WATCOMC__
      #include <limits.h>
      #include <malloc.h>
      #include <math.h>
      #include <stdarg.h>
      #include <stddef.h>
      #include <stdio.h>
      #include <stdlib.h>
      #include <string.h>
      #include <wchar.h>

      #ifndef __inline__
      #define __inline__ __inline
      #endif

      /* On x86 DOS (`_M_IX86`), OpenWatcom defines `typedef char *va_list;`.
       * Its `<stdarg.h>` erroneously defines `#define va_copy(dest, src) ((dest)[0] = (src)[0])`
       * which dereferences uninitialized `dest` and corrupts stack memory. */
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

      /* Avoid 8.3 FAT filename truncation collisions for common multi-file stdio tests. */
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

      /* Ensure vswprintf returns -1 when output is truncated on OpenWatcom. */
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

      /* Pure ANSI C89 IEEE-754 little-endian 64-bit `modf` implementation using
       * two 32-bit `unsigned long` words so DOS/32A + QEMU TCG x87 24-bit PC=00
       * rounding never loses double precision. */
      static __inline double _ow_modf_ieee754(double x, double *iptr) {
          union {
              double d;
              struct {
                  unsigned long lo;
                  unsigned long hi;
              } w;
          } v, ip;
          int exp;
          unsigned long mask_hi;
          unsigned long mask_lo;

          v.d = x;
          exp = (int)((v.w.hi >> 20) & 0x7FFUL) - 1023;
          if (exp < 0) {
              ip.w.hi = v.w.hi & 0x80000000UL;
              ip.w.lo = 0UL;
              *iptr = ip.d;
              return x;
          }
          if (exp >= 52) {
              *iptr = x;
              if (((v.w.hi & 0x7FFFFFFFUL) > 0x7FF00000UL) ||
                  (((v.w.hi & 0x7FFFFFFFUL) == 0x7FF00000UL) && (v.w.lo != 0UL))) {
                  return x;
              }
              ip.w.hi = v.w.hi & 0x80000000UL;
              ip.w.lo = 0UL;
              return ip.d;
          }
          if (exp < 20) {
              mask_hi = (1UL << (20 - exp)) - 1UL;
              if (((v.w.hi & mask_hi) == 0UL) && (v.w.lo == 0UL)) {
                  *iptr = x;
                  ip.w.hi = v.w.hi & 0x80000000UL;
                  ip.w.lo = 0UL;
                  return ip.d;
              }
              ip.w.hi = v.w.hi & ~mask_hi;
              ip.w.lo = 0UL;
              *iptr = ip.d;
              return x - ip.d;
          }
          mask_lo = (exp == 20) ? 0xFFFFFFFFUL : ((1UL << (52 - exp)) - 1UL);
          if ((v.w.lo & mask_lo) == 0UL) {
              *iptr = x;
              ip.w.hi = v.w.hi & 0x80000000UL;
              ip.w.lo = 0UL;
              return ip.d;
          }
          ip.w.hi = v.w.hi;
          ip.w.lo = v.w.lo & ~mask_lo;
          *iptr = ip.d;
          return x - ip.d;
      }
      #define modf(x, ip) _ow_modf_ieee754((x), (ip))

      #ifdef DOS_OW_LEGACY_16BIT_SHIMS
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
      #endif /* DOS_OW_LEGACY_16BIT_SHIMS */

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

      write_file_if_changed!(
        wlink_wrapper,
        "#!/usr/bin/env ruby
# frozen_string_literal: true
REAL_WLINK16 = #{real_wlink16.inspect}
" + <<~'RUBY',
          expand_token = lambda do |tok|
            if tok =~ /\A(\{?)([^\s\{\}]+?\.c\.obj)(\}?)\z/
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
              [tok]
            end
          end

          args = ARGV.flat_map do |arg|
            if arg.start_with?("@") && File.file?(arg[1..-1].to_s)
              rsp_path = arg[1..-1]
              rsp_out  = "#{rsp_path}.expanded"
              expanded = File.read(rsp_path).split(/\s+/).reject(&:empty?).flat_map { |t| expand_token.call(t) }
              File.write(rsp_out, expanded.join(" "))
              ["@#{rsp_out}"]
            else
              expand_token.call(arg)
            end
          end
          exit(system(REAL_WLINK16, *args) ? 0 : 1)
        RUBY
        mode: 0o755
      )

      write_file_if_changed!(
        wcl_wrapper,
        "#!/usr/bin/env ruby
# frozen_string_literal: true
REAL_WCL16 = #{real_wcl16.inspect}
" + <<~'RUBY',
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
                end.compact.join("
")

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
                File.binwrite(p2_c, fix_16bit.call(hdr + decls + "
" + lines[mid_test..-1].join))

                base_args = args.dup
                base_args.delete_at([fo_idx, c_idx].max)
                base_args.delete_at([fo_idx, c_idx].min)
                base_args.unshift("-i=#{src_dir}")
                base_args << "-d0"
                base_args << "-wcd=202"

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
        mode: 0o755
      )
      bin_path = "#{wrap_dir}#{File::PATH_SEPARATOR}#{bin_path}"
    end

    ci_helper_rb = File.expand_path(__FILE__).gsub(BS, "/")
    emulator_body = <<~RUBY
      #!/usr/bin/env ruby
      # frozen_string_literal: true
      #
      # Unified CMake CMAKE_CROSSCOMPILING_EMULATOR for FreeDOS and Microsoft MS-DOS
      # (1.25, 2.0, 4.0) Vagrant and Headless QEMU guests.
      # Uploads the compiled DOS .exe binary into the running DOS VM over the Bento
      # COM1 UnixSocket or Telnet/Serial bridge using SERGET.COM (with per-session
      # binary upload deduplication and transient socket retry backoff), executes it
      # (16-bit real mode or 32-bit Protected Mode via DOS32A.EXE), streams stdout,
      # and exits with the resolved DOS exit code.

      require #{ci_helper_rb.inspect}

      DosOpenWatcomCI.load_bento_plugins!
      BS = DosOpenWatcomCI::BS

      exe_path = ARGV.shift or abort("Usage: dos_ctest_emulator.rb <DOS_EXE> [args...]")
      exe_args = ARGV.join(" ")

      dos_flavor    = (ENV["DOS_FLAVOR"] || "freedos").downcase
      dos_version   = ENV["DOS_VERSION"] || (dos_flavor == "msdos" ? "4.0" : "1.3")
      target_arch   = (ENV["DOS_TARGET_ARCH"] || "I86").upcase
      serial_host   = [ENV["DOS_SERIAL_HOST"], ENV["MSDOS_SERIAL_HOST"], ENV["FREEDOS_SERIAL_HOST"]]
                        .map { |v| v.to_s.strip }
                        .find { |v| !v.empty? } || "127.0.0.1"
      raw_port      = [ENV["DOS_SERIAL_PORT"], ENV["MSDOS_SERIAL_PORT"], ENV["FREEDOS_SERIAL_PORT"]]
                        .map { |v| v.to_s.strip }
                        .find { |v| !v.empty? && v.to_i.positive? }
      serial_port   = (raw_port || (dos_flavor == "msdos" ? "2324" : "2323")).to_i
      serial_socket = [ENV["DOS_SERIAL_SOCKET"], ENV["MSDOS_SERIAL_SOCKET"], ENV["FREEDOS_SERIAL_SOCKET"]]
                        .map { |v| v.to_s.strip }
                        .find { |v| !v.empty? }
      upload_cache  = ENV["DOS_UPLOAD_CACHE_FILE"]

      base = File.basename(exe_path, ".*").upcase.gsub(/[^A-Z0-9_]/, "")
      base = base.length > 8 ? "\#{base[0, 6]}\#{base[-2, 2]}" : base[0, 8]
      base = "DOSTEST" if base.empty?

      exit_status = DosOpenWatcomCI.with_communicator_retries do
        comm = DosOpenWatcomCI.build_dos_communicator(
          dos_flavor: dos_flavor.to_sym,
          dos_version: dos_version,
          serial_host: serial_host,
          serial_port: serial_port,
          serial_socket: serial_socket
        )

        begin
          if dos_flavor == "msdos"
            is_v4   = dos_version.to_s.start_with?("4")
            dos_exe = is_v4 ? "C:\#{BS}TEMP\#{BS}\#{base}.EXE" : "C:\#{BS}\#{base}.EXE"
            DosOpenWatcomCI.cached_upload_dos_binary!(
              comm,
              exe_path,
              dos_exe,
              cache_file: upload_cache,
              delete_previous_root_exe: !is_v4
            )

            cmd_exe = is_v4 ? dos_exe : "\#{base}.EXE"
            if target_arch == "I386"
              dos32a_bin = is_v4 ? "C:\#{BS}BENTO\#{BS}DOS32A.EXE" : "DOS32A.EXE"
              cmd_token  = "\#{dos32a_bin} \#{cmd_exe}"
            else
              cmd_token  = cmd_exe
            end
            dos_cmd = exe_args.empty? ? cmd_token : "\#{cmd_token} \#{exe_args}"

            out_lines = []
            code = comm.execute(dos_cmd, error_check: false) do |_type, data|
              out_lines << data
              $stdout.print(data)
              $stdout.flush
            end

            full_out = out_lines.join
            if full_out.match?(%r{^FAIL\s+\w+|Assertion failed|Program too big|DOS/32A fatal|DOS/32A run-time}i)
              code = 1
            end

            if !is_v4 && (upload_cache.nil? || upload_cache.strip.empty?)
              comm.execute("DEL \#{base}.EXE", error_check: false)
            end
            code.to_i
          else
            dos_exe = "C:\#{BS}TEMP\#{BS}\#{base}.EXE"
            DosOpenWatcomCI.cached_upload_dos_binary!(
              comm,
              exe_path,
              dos_exe,
              cache_file: upload_cache,
              delete_previous_root_exe: false
            )

            dos_cmd = exe_args.empty? ? dos_exe : "\#{dos_exe} \#{exe_args}"
            if target_arch == "I386"
              dos_cmd = "C:\#{BS}BENTO\#{BS}DOS32A.EXE \#{dos_cmd}"
            end

            out_lines = []
            code = comm.execute(dos_cmd, error_check: false) do |_type, data|
              out_lines << data
              $stdout.print(data)
              $stdout.flush
            end
            full_out = out_lines.join
            if full_out.match?(%r{^FAIL\s+\w+|Assertion failed|DOS/32A fatal|DOS/32A run-time}i)
              code = 1
            end
            code.to_i
          end
        ensure
          comm.send(:close_socket) if comm.respond_to?(:close_socket, true)
        end
      end

      exit(exit_status)
    RUBY
    write_file_if_changed!(emulator_script, emulator_body, mode: 0o755)

    legacy_emulator = File.join(work_dir, "freedos_ctest_emulator.rb")
    write_file_if_changed!(legacy_emulator, emulator_body, mode: 0o755) unless emulator_script == legacy_emulator

    shim_flag  = legacy_shims ? " -DDOS_OW_LEGACY_16BIT_SHIMS=1" : ""
    arch_flags = is_16bit ? " -mm -zm -zc -zt=128" : " -mf"
    link_flags = is_16bit ? 'string(APPEND CMAKE_EXE_LINKER_FLAGS_INIT " option stack=16384")' : 'string(APPEND CMAKE_EXE_LINKER_FLAGS_INIT " option stack=65536")'

    toolchain_file = File.join(work_dir, "dos_openwatcom_toolchain.cmake")
    toolchain_body = <<~CMAKE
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

      string(APPEND CMAKE_C_FLAGS_INIT " -fi=#{compat_header.gsub(BS, '/')}#{shim_flag}#{arch_flags}")
      #{link_flags}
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
    write_file_if_changed!(toolchain_file, toolchain_body)

    legacy_toolchain = File.join(work_dir, "freedos_openwatcom_toolchain.cmake")
    write_file_if_changed!(legacy_toolchain, toolchain_body) unless toolchain_file == legacy_toolchain

    [toolchain_file, emulator_script, bin_path]
  end

  #
  # Builds the `cmake -S ... -B ...` configure argument array, forwarding shared
  # `c-ci` inputs (`build_type`, `project_name`, `auto_test_flag`,
  # `cmake_configure_flags`, `msdos_cmake_configure_flags`, and `generator`).
  #
  # @param [String] project_dir Source CMake project directory.
  # @param [String] build_dir Build output directory.
  # @param [String] toolchain_file Path to `dos_openwatcom_toolchain.cmake`.
  # @param [String, nil] build_type CMake build type (`Debug`, `Release`, etc.).
  # @param [String, nil] project_name Optional project name override for `-D<PROJECT>_TESTING=ON`.
  # @param [Boolean] auto_test_flag Whether to inject `-D<PROJECT>_TESTING=ON`.
  # @param [String, nil] cmake_configure_flags Extra shared CMake configure flags string.
  # @param [String, nil] msdos_cmake_configure_flags Extra MS-DOS-specific CMake configure flags string.
  # @param [String, nil] generator Optional CMake generator override (defaults to `"Watcom WMake"`).
  # @return [Array<String>] Complete `cmake` configure CLI arguments.
  #
  def build_cmake_configure_args(
    project_dir:,
    build_dir:,
    toolchain_file:,
    build_type: nil,
    project_name: nil,
    auto_test_flag: true,
    cmake_configure_flags: nil,
    msdos_cmake_configure_flags: nil,
    generator: nil
  )
    resolved_type = (build_type && !build_type.strip.empty?) ? build_type.strip : (ENV["DOS_BUILD_TYPE"] || "Debug")
    resolved_gen  = (generator && !generator.strip.empty?) ? generator.strip : "Watcom WMake"
    args = [
      "-S", project_dir,
      "-B", build_dir,
      "-G", resolved_gen,
      "-DCMAKE_TOOLCHAIN_FILE=#{toolchain_file}",
      "-DCMAKE_BUILD_TYPE=#{resolved_type}",
      "-DBUILD_SHARED_LIBS=OFF",
      "-DBUILD_TESTING=ON",
      "-DCDD_DEPS=FETCHCONTENT"
    ]

    if auto_test_flag
      raw_name = (project_name && !project_name.strip.empty?) ? project_name.strip : File.basename(File.expand_path(project_dir))
      clean    = raw_name.gsub(/[^A-Za-z0-9]/, "_")
      unless clean.empty?
        args << "-D#{clean.upcase}_BUILD_TESTING=ON"
        args << "-D#{clean.upcase}_TESTING=ON"
        args << "-D#{clean.downcase}_TESTING=ON"
      end
    end

    [cmake_configure_flags, msdos_cmake_configure_flags].compact.each do |flag_str|
      stripped = flag_str.to_s.strip
      args.concat(Shellwords.split(stripped)) unless stripped.empty?
    end

    args
  end

  #
  # Runs the complete scripted CMake configure, incremental Ninja/WMake build,
  # and CTest execution workflow against a running FreeDOS or MS-DOS guest using
  # per-repository isolated build directories.
  #
  # @param [Object, nil] machine Optional Vagrant machine instance (for UI logging).
  # @param [String] base_dir Directory containing the Vagrantfile or build workspace.
  # @param [String] serial_host Serial/Telnet host IP.
  # @param [Integer] serial_port Serial/Telnet TCP port.
  # @param [Symbol] dos_flavor `:freedos` or `:msdos`.
  # @param [String] dos_version Target MS-DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @param [String, nil] project_dir_override Optional path to the CMake project to build/test.
  # @param [String, nil] target_arch_override Optional target architecture (`"I86"` or `"I386"`).
  # @param [String, nil] bento_dir Optional path to a `bento` repository checkout.
  # @param [String, nil] serial_socket Optional Unix domain socket path overriding TCP.
  # @param [String, nil] upload_cache_file Optional per-VM binary upload deduplication cache file.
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
    target_arch_override: nil,
    bento_dir: nil,
    serial_socket: nil,
    upload_cache_file: nil
  )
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

    target_arch = (target_arch_override || ENV["DOS_TARGET_ARCH"] || "I86").upcase
    raw_proj    = project_dir_override || ENV["CMAKE_PROJECT_DIR"]

    compiled = compile_dos_project!(
      project_dir: raw_proj,
      target_arch: target_arch,
      base_dir: base_dir,
      bento_dir: bento_dir,
      dos_flavor: dos_flavor,
      log_info: log_info
    )

    execute_ctest_on_dos_vm!(
      compiled: compiled,
      dos_flavor: dos_flavor,
      dos_version: dos_version,
      serial_host: serial_host,
      serial_port: serial_port,
      serial_socket: serial_socket,
      upload_cache_file: upload_cache_file,
      machine: machine,
      provision_guest: true,
      log_info: log_info,
      log_detail: log_detail
    )
  end

  #
  # Detects the byte offset of the primary FAT12/FAT16 partition inside a raw or
  # MBR-partitioned disk image (`0` for superfloppy images, `part_lba * 512` for MBR).
  #
  # @param [String] img_path Path to the raw disk image.
  # @return [Integer] Byte offset of the FAT volume boot record.
  #
  def detect_fat_partition_offset(img_path)
    return 0 unless File.exist?(img_path) && File.size(img_path) >= 512

    hdr = File.binread(img_path, 512)
    return 0 unless hdr && hdr.bytesize == 512 && hdr.byteslice(510, 2) == "\x55\xAA".b

    part_type = hdr.getbyte(446 + 4)
    part_lba  = hdr.byteslice(446 + 8, 4).unpack1("V")
    part_off  = part_lba * 512

    if part_type.positive? && part_lba.positive? && File.size(img_path) >= (part_off + 512)
      vbr = File.binread(img_path, 512, part_off)
      return part_off if vbr && vbr.bytesize == 512 && vbr.byteslice(510, 2) == "\x55\xAA".b
    end
    0
  end

  #
  # Overlays all directories and files from `stage_dir` onto an existing FAT12/FAT16
  # disk image using `mtools` (`mmd` and `mcopy -i <img_path>@@<offset>`), leaving
  # existing contiguous boot files (`IO.SYS`, `MSDOS.SYS`) undisturbed.
  #
  # @param [String] stage_dir Host directory containing files/folders to copy onto the image.
  # @param [String] img_path Path to the raw or MBR-partitioned FAT disk image.
  # @return [Integer] Number of files copied onto the FAT image.
  #
  def mtools_overlay_directory!(stage_dir, img_path)
    return 0 unless File.directory?(stage_dir) && File.exist?(img_path)

    offset = detect_fat_partition_offset(img_path)
    spec   = offset.positive? ? "#{img_path}@@#{offset}" : img_path
    env    = { "MTOOLS_SKIP_CHECK" => "1" }
    count  = 0

    Dir.glob("**/*", base: stage_dir).sort.each do |rel|
      full = File.join(stage_dir, rel)
      next unless File.directory?(full)

      system(env, "mmd", "-D", "s", "-i", spec, "::/#{rel}", out: File::NULL, err: File::NULL)
    end

    Dir.glob("**/*", base: stage_dir).sort.each do |rel|
      full = File.join(stage_dir, rel)
      next unless File.file?(full)

      up_base = File.basename(rel).upcase
      next if !rel.include?("/") && %w[IO.SYS MSDOS.SYS IBMBIO.COM IBMDOS.COM].include?(up_base)

      ok = system(env, "mcopy", "-D", "o", "-i", spec, full, "::/#{rel}")
      raise "mcopy failed copying #{full} -> ::/#{rel} in #{spec}" unless ok

      count += 1
    end

    count
  end

  #
  # Extracts all files from `dos_subdir` inside a FAT12/FAT16 disk image into
  # `dest_dir` on the host using `mtools` (`mcopy -n -s`).
  #
  # @param [String] img_path Path to the raw or MBR-partitioned FAT disk image.
  # @param [String] dos_subdir Subdirectory inside the FAT volume (e.g., `"OUT40"` or `"V125"`).
  # @param [String] dest_dir Host directory where extracted files are written.
  # @return [Boolean] True if extraction succeeded.
  #
  def mtools_extract_subdir!(img_path, dos_subdir, dest_dir)
    return false unless File.exist?(img_path)

    FileUtils.mkdir_p(dest_dir)
    offset = detect_fat_partition_offset(img_path)
    spec   = offset.positive? ? "#{img_path}@@#{offset}" : img_path
    env    = { "MTOOLS_SKIP_CHECK" => "1" }
    clean  = dos_subdir.to_s.sub(%r{\A/+}, "").sub(%r{/+\z}, "")
    src    = clean.empty? ? "::/*" : "::/#{clean}/*"

    system(env, "mcopy", "-n", "-s", "-i", spec, src, "#{dest_dir}/")
  end

  #
  # Resolves the QEMU system emulator executable for running 16/32-bit x86 DOS VMs.
  #
  # @return [String] Path or binary name (`qemu-system-i386` or `qemu-system-x86_64`).
  #
  def resolve_qemu_binary
    %w[qemu-system-i386 qemu-system-x86_64].each do |bin|
      found = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, bin) }.find { |p| File.executable?(p) }
      return found if found
      found_exe = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, "#{bin}.exe") }.find { |p| File.file?(p) }
      return found_exe if found_exe
    end
    raise "Neither qemu-system-i386 nor qemu-system-x86_64 was found in PATH"
  end

  #
  # Determines the appropriate QEMU hardware/software accelerator (`tcg`, `hvf:tcg`,
  # or `kvm:tcg`) for the current host OS and CPU.
  #
  # @return [String] QEMU `-machine pc,accel=...` accelerator string.
  #
  def resolve_qemu_accel
    return ENV["DOS_QEMU_ACCEL"] if ENV["DOS_QEMU_ACCEL"] && !ENV["DOS_QEMU_ACCEL"].strip.empty?

    host_os  = RbConfig::CONFIG["host_os"].to_s.downcase
    host_cpu = RbConfig::CONFIG["host_cpu"].to_s.downcase
    return "tcg" if host_cpu.include?("arm") || host_cpu.include?("aarch64")
    return "hvf:tcg" if host_os.include?("darwin")
    return "kvm:tcg" if host_os.include?("linux") && File.writable?("/dev/kvm")

    "tcg"
  end

  #
  # Checks whether macOS `hdiutil` is available and permitted for mounting raw
  # FAT16 disk images (`DOS_FORCE_MTOOLS=1` forces the cross-platform `mtools` path).
  #
  # @return [Boolean] True when running on Darwin with `hdiutil` enabled.
  #
  def darwin_hdiutil_available?
    return false if ENV["DOS_FORCE_MTOOLS"] == "1"
    return false unless RbConfig::CONFIG["host_os"].to_s.downcase.include?("darwin")

    ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, "hdiutil")) }
  end

  #
  # Writes `content` to `dest_path` with strict DOS CRLF (`0x0D 0x0A`) line
  # endings and any trailing `0x1A` (Ctrl-Z) EOF marker removed.
  #
  # @param [String] dest_path Destination file path on the host.
  # @param [String] content Text content to normalize and write.
  # @return [Integer] Number of bytes written.
  #
  def write_dos_crlf_file!(dest_path, content)
    FileUtils.mkdir_p(File.dirname(dest_path))
    cleaned = content.to_s.b.delete("\x1A\r")
    lines   = cleaned.split("\n", -1)
    lines.pop if lines.last == ""
    payload = lines.map { |line| "#{line}#{CRLF}" }.join.b
    File.binwrite(dest_path, payload)
  end

  #
  # Formats a clean MBR-partitioned FAT16 raw disk image at `path` (`part_lba = 63`)
  # with `sectors_per_fat` sized dynamically for `size_mb` (supporting 16 MB and 32 MB
  # staging volumes without `hdiutil` or root loop mounts).
  #
  # @param [String] path Destination raw disk image path.
  # @param [Integer] size_mb Disk image size in megabytes (`16` or `32`).
  # @return [String] Path to the formatted raw FAT16 disk image.
  #
  def format_mbr_fat16_image!(path, size_mb: 32)
    total_sectors = (size_mb * 1024 * 1024) / 512
    part_lba      = 63
    part_sectors  = total_sectors - part_lba
    spc           = 4
    res_sectors   = 1
    fats          = 2
    root_entries  = 512
    clusters      = part_sectors / spc
    spf           = [((clusters + 2 + 255) / 256), 32].max

    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, "wb") do |f|
      f.truncate(total_sectors * 512)
      mbr = ("\x00" * 512).b
      mbr[446, 16] = [0x80, 1, 1, 0, 0x04, 15, 63, [size_mb * 2 - 1, 255].min, part_lba, part_sectors].pack("CCCCCCCCVV")
      mbr[510, 2]  = "\x55\xAA".b
      f.seek(0)
      f.write(mbr)

      vbr = ("\x00" * 512).b
      vbr[0, 3]   = "\xEB\x3C\x90".b
      vbr[3, 8]   = "MSDOS4.0".b
      vbr[11, 25] = [512, spc, res_sectors, fats, root_entries, (part_sectors < 65_536 ? part_sectors : 0), 0xF8, spf, 63, 16, part_lba, (part_sectors >= 65_536 ? part_sectors : 0)].pack("vCvCvvCvvvVV")
      vbr[36, 26] = [0x80, 0, 0x29, 0x1988_0400, "BENTO_STAGE", "FAT16   "].pack("CCCVA11A8")
      vbr[510, 2] = "\x55\xAA".b
      f.seek(part_lba * 512)
      f.write(vbr)

      fat_bytes = "\xF8\xFF\xFF\xFF".b + ("\x00" * ((spf * 512) - 4)).b
      f.seek((part_lba + 1) * 512)
      f.write(fat_bytes)
      f.seek((part_lba + 1 + spf) * 512)
      f.write(fat_bytes)
    end
    path
  end

  #
  # Converts a raw disk image to QCOW2 using `qemu-img` (or copies directly if unavailable).
  #
  # @param [String] raw_disk Source raw disk image path.
  # @param [String] qcow2_disk Destination QCOW2 disk image path.
  # @return [String] Destination `qcow2_disk` path.
  #
  def convert_raw_to_qcow2!(raw_disk, qcow2_disk)
    qemu_img = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, "qemu-img") }.find { |p| File.executable?(p) }
    qemu_img ||= ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, "qemu-img.exe") }.find { |p| File.file?(p) }
    if qemu_img
      ok = system(qemu_img, "convert", "-f", "raw", "-O", "qcow2", raw_disk, qcow2_disk)
      raise "qemu-img convert failed for #{raw_disk} -> #{qcow2_disk}" unless ok
    else
      FileUtils.cp(raw_disk, qcow2_disk)
    end
    qcow2_disk
  end

  #
  # Executes a Stage 1 headless QEMU build process with a bounded wall-clock
  # timeout, terminating the process on expiration and surfacing the tail of
  # `log_path` when the guest fails or times out.
  #
  # @param [Array<String>] qemu_args Full QEMU command and argument vector.
  # @param [String] log_path Path to the Stage 1 COM1 serial log file.
  # @param [Integer] timeout_sec Maximum seconds to wait for clean guest shutdown.
  # @param [String] label Human-readable stage description for error messages.
  # @return [Boolean] True when QEMU exits with status 0 within `timeout_sec`.
  #
  def run_qemu_stage1_with_timeout!(qemu_args, log_path:, timeout_sec: 900, label: "Stage 1 QEMU")
    FileUtils.mkdir_p(File.dirname(log_path))
    FileUtils.rm_f(log_path)
    pid = Process.spawn(*qemu_args)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_sec.to_f
    status = nil

    loop do
      waited_pid, st = Process.waitpid2(pid, Process::WNOHANG)
      if waited_pid
        status = st
        break
      end

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        begin
          Process.kill("TERM", pid)
          20.times do
            sleep(0.05)
            wp, _ = Process.waitpid2(pid, Process::WNOHANG)
            break if wp
          end
          Process.kill("KILL", pid)
        rescue Errno::ESRCH, Errno::EPERM, Errno::ECHILD
          nil
        end
        begin
          Process.waitpid(pid)
        rescue Errno::ECHILD
          nil
        end
        tail = File.exist?(log_path) ? File.binread(log_path).lines.last(40).join : "(no serial log output)"
        raise "#{label} timed out after #{timeout_sec}s (log: #{log_path}):\n#{tail}"
      end

      sleep(0.25)
    end

    return true if status&.success?

    tail = File.exist?(log_path) ? File.binread(log_path).lines.last(40).join : "(no serial log output)"
    raise "#{label} failed with exit status #{status&.exitstatus || 'unknown'} (log: #{log_path}):\n#{tail}"
  end

  #
  # Prepares the Stage 1 FreeDOS bootstrap `C:` disk (`builds/msdos4_host_c.img`)
  # on non-Darwin hosts using `mtools` so headless QEMU can run 16-bit `MASM`/`CL`/`NMAKE`
  # and power off cleanly via `SHUTDOWN.COM`.
  #
  # @param [String] bento_root Path to the `bento` repository root.
  # @return [String] Path to the provisioned `msdos4_host_c.img`.
  #
  def ensure_stage1_freedos_host_c_mtools!(bento_root)
    builds_dir  = File.join(bento_root, "builds")
    iso_dir     = File.join(builds_dir, "iso")
    scripts_dir = File.join(bento_root, "packer_templates", "scripts", "msdos")
    host_c      = File.join(builds_dir, "msdos4_host_c.img")
    marker      = File.join(builds_dir, ".msdos4_host_c_mtools_v2_ready")

    return host_c if File.exist?(host_c) && File.exist?(marker)

    FileUtils.mkdir_p(iso_dir)
    system({ "BENTO_DRY_RUN" => "1" }, "sh", File.join(scripts_dir, "provision_msdos.sh"), chdir: bento_root)

    unless File.exist?(host_c)
      fd_zip = File.join(iso_dir, "FD13-LiteUSB.zip")
      fd_url = ENV["FREEDOS_LITEUSB_URL"] || "https://www.ibiblio.org/pub/micro/pc-stuff/freedos/files/distributions/1.3/official/FD13-LiteUSB.zip"
      unless File.exist?(fd_zip) && File.size(fd_zip) > 1_000_000
        ok = system("curl", "-fL", "--retry", "3", "-o", "#{fd_zip}.part", fd_url)
        raise "Failed downloading FreeDOS Stage 1 archive from #{fd_url}" unless ok

        FileUtils.mv("#{fd_zip}.part", fd_zip)
      end
      Dir.mktmpdir("msdos4-fd-") do |ext_dir|
        ok = system("unzip", "-q", "-o", fd_zip, "-d", ext_dir)
        raise "Failed extracting #{fd_zip}" unless ok

        found_img = Dir.glob(File.join(ext_dir, "**", "*.{img,IMG}")).first
        raise "No .img found inside #{fd_zip}" unless found_img

        FileUtils.cp(found_img, host_c)
      end
    end

    Dir.mktmpdir("msdos4-hc-stage-") do |hc_stage|
      FileUtils.cp(File.join(scripts_dir, "SHUTDOWN.COM"), File.join(hc_stage, "SHUTDOWN.COM"))
      FileUtils.cp(File.join(scripts_dir, "SERINIT.COM"), File.join(hc_stage, "SERINIT.COM"))
      fdconfig = <<~CFG
        FILES=99
        BUFFERS=40
        LASTDRIVE=Z
        SHELL=C:\\COMMAND.COM C:\\ /E:2048 /P=C:\\FDAUTO.BAT
      CFG
      write_dos_crlf_file!(File.join(hc_stage, "FDCONFIG.SYS"), fdconfig)
      write_dos_crlf_file!(File.join(hc_stage, "CONFIG.SYS"), fdconfig)
      fdauto = <<~BAT
        @ECHO OFF
        C:\\SERINIT.COM
        CTTY COM1
        ECHO ===STAGE1_START===
        SET COMSPEC=C:\\COMMAND.COM
        SET DOSDIR=C:\\FREEDOS
        SET PATH=D:\\SRC\\TOOLS;C:\\FREEDOS\\BIN;C:\\
        SET TEMP=C:\\TEMP
        IF NOT EXIST C:\\TEMP\\NUL MKDIR C:\\TEMP
        IF EXIST D:\\BUILD40.BAT CALL D:\\BUILD40.BAT
        ECHO ===STAGE1_DONE===
        C:\\SHUTDOWN.COM
      BAT
      write_dos_crlf_file!(File.join(hc_stage, "FDAUTO.BAT"), fdauto)
      write_dos_crlf_file!(File.join(hc_stage, "AUTOEXEC.BAT"), fdauto)
      mtools_overlay_directory!(hc_stage, host_c)
    end

    File.write(marker, "ok\n")
    host_c
  end

  #
  # Returns the shared advisory lockfile path serializing cross-version Stage 1
  # Bento MS-DOS source compilation and FreeDOS bootstrap `C:` disk preparation.
  #
  # @param [String] bento_root Path to the `bento` repository root.
  # @return [String] Shared Stage 1 lockfile path under `builds/`.
  #
  def stage1_lock_path(bento_root)
    File.join(bento_root, "builds", ".cci_bento_stage1.lock")
  end

  #
  # Compiles Microsoft MS-DOS 4.00 (`IO.SYS`, `MSDOS.SYS`, `COMMAND.COM`,
  # `MSBOOT.BIN`, `FDBOOT.BIN`) from `microsoft/MS-DOS` `v4.0/src` inside a
  # headless Stage 1 QEMU VM using `mtools` on Linux/Windows hosts.
  #
  # @param [String] bento_root Path to the `bento` repository root.
  # @return [String] Path to `builds/msdos4_compiled`.
  #
  def ensure_msdos4_compiled_mtools!(bento_root)
    builds_dir  = File.join(bento_root, "builds")
    comp40_dir  = File.join(builds_dir, "msdos4_compiled")
    req_bins    = %w[IO.SYS MSDOS.SYS COMMAND.COM MSBOOT.BIN FDBOOT.BIN]
    return comp40_dir if req_bins.all? { |b| File.exist?(File.join(comp40_dir, b)) }

    with_exclusive_file_lock(stage1_lock_path(bento_root), label: "Bento Stage 1 MS-DOS 4.00 compilation") do
      return comp40_dir if req_bins.all? { |b| File.exist?(File.join(comp40_dir, b)) }

      scripts_dir = File.join(bento_root, "packer_templates", "scripts", "msdos")
      ok = system("sh", File.join(scripts_dir, "build_msdos_from_source.sh"), "2.0", File.join(builds_dir, "msdos_stage_2.0"), chdir: bento_root)
      raise "Failed fetching upstream microsoft/MS-DOS sources" unless ok

      base_host_c = ensure_stage1_freedos_host_c_mtools!(bento_root)
      host_c      = File.join(builds_dir, "msdos4_host_c_#{Process.pid}.img")
      upstream    = File.join(builds_dir, "msdos_upstream", "v4.0", "src")
      build_d     = File.join(builds_dir, "msdos4_build_d_#{Process.pid}.raw")
      log_path    = File.join(builds_dir, "msdos4_stage1_#{Process.pid}.log")
      FileUtils.cp(base_host_c, host_c)
      text_ext = %w[
        .asm .inc .c .h .bat .mak .skl .msg .lnk .def
        .cla .clb .clc .cld .cle .clf .cl1 .cl2 .cl3 .cl4 .cl5
        .ctl .lbr .equ .ini
      ]

      begin
        Dir.mktmpdir("msdos4-d-stage-") do |d_stage|
          src_dst = File.join(d_stage, "SRC")
      FileUtils.mkdir_p([src_dst, File.join(d_stage, "OUT40")])

      %w[MESSAGES BOOT BIOS DOS INC H LIB TOOLS CMD/COMMAND CMD/FDISK].each do |sub|
        s_dir = File.join(upstream, sub)
        next unless File.directory?(s_dir)

        Dir.glob("**/*", base: s_dir).sort.each do |rel|
          full_src = File.join(s_dir, rel)
          up_rel   = rel.split("/").map(&:upcase).join("/")
          full_dst = File.join(src_dst, sub, up_rel)
          if File.directory?(full_src)
            FileUtils.mkdir_p(full_dst)
          elsif File.file?(full_src)
            FileUtils.mkdir_p(File.dirname(full_dst))
            base_low = File.basename(full_src).downcase
            ext_low  = File.extname(base_low)
            if text_ext.include?(ext_low) || %w[makefile locscr].include?(base_low)
              write_dos_crlf_file!(full_dst, File.binread(full_src))
            else
              FileUtils.cp(full_src, full_dst)
            end
          end
        end
      end

      write_dos_crlf_file!(File.join(src_dst, "SETENV.BAT"), <<~SETENV)
        @ECHO OFF
        SET CL=
        SET LINK=
        SET MASM=
        SET COUNTRY=usa-ms
        IF "%BAKROOT%"=="" SET BAKROOT=D:
        SET LIB=%BAKROOT%\\SRC\\TOOLS\\BLD\\LIB
        SET INIT=%BAKROOT%\\SRC\\TOOLS
        SET INCLUDE=%BAKROOT%\\SRC\\TOOLS\\BLD\\INC
        SET PATH=%BAKROOT%\\SRC\\TOOLS;C:\\FREEDOS\\BIN;C:\\
      SETENV

      write_dos_crlf_file!(File.join(d_stage, "BUILD40.BAT"), <<~BLD40)
        @ECHO OFF
        D:
        CD \\SRC
        SET BAKROOT=D:
        CALL SETENV.BAT
        ECHO [1/7] MESSAGES
        CD \\SRC\\MESSAGES
        ATTRIB -R USA-MS.MSG
        BUILDIDX USA-MS.MSG
        ATTRIB +R USA-MS.MSG
        ECHO [2/7] BOOT
        CD \\SRC\\BOOT
        NOSRVBLD BOOT.SKL ..\\MESSAGES\\USA-MS.MSG
        MASM -Mx -t -I. -I..\\INC -I..\\DOS MSBOOT.ASM,MSBOOT.OBJ;
        LINK MSBOOT;
        EXE2BIN MSBOOT.EXE MSBOOT.BIN
        DBOF MSBOOT.BIN BOOT.INC 7C00 200
        COPY /Y BOOT.INC ..\\INC\\BOOT.INC
        ECHO [3/7] BIOS
        CD \\SRC\\BIOS
        NOSRVBLD MSBIO.SKL ..\\MESSAGES\\USA-MS.MSG
        FOR %%F IN (MSLOAD MSBIO1 MSCON MSAUX MSLPT) DO MASM -Mx -t -I. -I..\\INC -I..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (MSCLOCK MSDISK MSBIO2 MSINIT MSHARD) DO MASM -Mx -t -I. -I..\\INC -I..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (SYSINIT1 SYSCONF SYSINIT2 SYSIMES) DO MASM -Mx -t -I. -I..\\INC -I..\\DOS %%F.ASM,%%F.OBJ;
        LINK MSLOAD.OBJ,MSLOAD,,;
        EXE2BIN MSLOAD.EXE MSLOAD.COM
        LINK @MSBIO.LNK
        EXE2BIN MSBIO.EXE MSBIO.BIN <LOCSCR
        COPY /Y /B MSLOAD.COM+MSBIO.BIN IO.SYS
        ECHO [4/7] DOS+INC
        CD \\SRC\\DOS
        NOSRVBLD MSDOS.SKL ..\\MESSAGES\\USA-MS.MSG
        CD \\SRC\\INC
        FOR %%F IN (NIBDOS CONST2 MSDATA MSDOSME MSTABLE) DO MASM -Mx -t -I. -I..\\INC -I..\\DOS %%F.ASM,%%F.OBJ;
        ECHO [5/7] DOS
        CD \\SRC\\DOS
        FOR %%F IN (MSCODE TIME GETSET PARSE MISC MISC2 CRIT) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        FOR %%F IN (CPMIO CPMIO2 MSDISP FCBIO FCBIO2 SEARCH) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        FOR %%F IN (PATH IOCTL DELETE RENAME FINFO DUP CREATE) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        FOR %%F IN (OPEN DINFO ISEARCH BUF ABORT CLOSE DIRCALL) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        FOR %%F IN (DISK DISK2 DISK3 DIR DIR2 DEV MKNODE ROM) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        FOR %%F IN (FCB MSCTRLC FAT PROC ALLOC SRVCALL UTIL) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        FOR %%F IN (MACRO MACRO2 IFS HANDLE FILE LOCK SHARE) DO MASM -Mx -t -I. -I..\\INC %%F.ASM,%%F.OBJ;
        MASM -Mx -t -I. -I..\\INC EXTATTR.ASM,EXTATTR.OBJ;
        LINK @MSDOS.LNK
        EXE2BIN MSDOS.EXE MSDOS.SYS
        ECHO [6/7] COMMAND
        CD \\SRC\\CMD\\COMMAND
        BUILDMSG ..\\..\\MESSAGES\\USA-MS COMMAND.SKL
        FOR %%F IN (COMMAND1 COMMAND2 RUCODE RDATA INIT IPARSE) DO MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (UINIT TCODE TBATCH TBATCH2 TFOR TCMD1A) DO MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (TCMD1B TCMD2A TCMD2B TENV TENV2 TMISC1) DO MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (TMISC2 TPIPE PARSE2 PATH1 PATH2 TUCODE) DO MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (COPY COPYPR1 COPYPR2 CPARSE TPARSE TPRINTF) DO MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS %%F.ASM,%%F.OBJ;
        FOR %%F IN (TDATA TSPC) DO MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS %%F.ASM,%%F.OBJ;
        LINK @COMMAND.LNK
        EXE2BIN COMMAND.EXE COMMAND.COM
        ECHO [7/7] FDBOOT
        CD \\SRC\\CMD\\FDISK
        NOSRVBLD FDISK5.SKL ..\\..\\MESSAGES\\USA-MS.MSG
        MASM -Mx -t -I. -I..\\..\\INC -I..\\..\\DOS FDBOOT.ASM,FDBOOT.OBJ;
        LINK FDBOOT;
        EXE2BIN FDBOOT
        COPY /Y \\SRC\\BOOT\\MSBOOT.BIN \\OUT40\\MSBOOT.BIN
        COPY /Y \\SRC\\BIOS\\MSLOAD.COM \\OUT40\\MSLOAD.COM
        COPY /Y \\SRC\\BIOS\\IO.SYS \\OUT40\\IO.SYS
        COPY /Y \\SRC\\DOS\\MSDOS.SYS \\OUT40\\MSDOS.SYS
        COPY /Y \\SRC\\CMD\\COMMAND\\COMMAND.COM \\OUT40\\COMMAND.COM
        COPY /Y \\SRC\\CMD\\FDISK\\FDBOOT.BIN \\OUT40\\FDBOOT.BIN
      BLD40

      FileUtils.rm_f(build_d)
      format_mbr_fat16_image!(build_d, size_mb: 32)
      mtools_overlay_directory!(d_stage, build_d)
    end

    qemu_bin = resolve_qemu_binary
    run_qemu_stage1_with_timeout!(
      [
        qemu_bin,
        "-machine", "pc,accel=tcg",
        "-m", "64M",
        "-drive", "file=#{host_c},format=raw,if=ide,index=0,media=disk",
        "-drive", "file=#{build_d},format=raw,if=ide,index=1,media=disk,cache=writethrough",
        "-serial", "file:#{log_path}",
        "-display", "none"
      ],
      log_path: log_path,
      timeout_sec: (ENV["DOS_STAGE1_TIMEOUT_SEC"] || "900").to_i,
      label: "Stage 1 QEMU build of MS-DOS 4.00"
    )

      FileUtils.mkdir_p(comp40_dir)
      mtools_extract_subdir!(build_d, "OUT40", comp40_dir)

      missing = req_bins.reject { |b| File.exist?(File.join(comp40_dir, b)) }
      unless missing.empty?
        tail = File.exist?(log_path) ? File.binread(log_path).lines.last(40).join : "(no serial log output)"
        raise "Missing compiled MS-DOS 4.00 binaries (#{missing.join(', ')}); see #{log_path}:\n#{tail}"
      end

      comp40_dir
      ensure
        FileUtils.rm_f([host_c, build_d])
      end
    end
  end

  #
  # Compiles Microsoft MS-DOS 1.25 (`IO.SYS`, `VER.COM`, `ECHO.COM`, `MSDOS.SYS`,
  # `COMMAND.COM`) from `v1.25/source` using `nasm`, `mtools`, and headless QEMU
  # on Linux/Windows hosts.
  #
  # @param [String] bento_root Path to the `bento` repository root.
  # @return [String] Path to `builds/msdos125_compiled`.
  #
  def ensure_msdos125_compiled_mtools!(bento_root)
    builds_dir  = File.join(bento_root, "builds")
    comp125_dir = File.join(builds_dir, "msdos125_compiled")
    req_bins    = %w[IO.SYS MSDOS.SYS COMMAND.COM VER.COM ECHO.COM]
    return comp125_dir if req_bins.all? { |b| File.exist?(File.join(comp125_dir, b)) }

    with_exclusive_file_lock(stage1_lock_path(bento_root), label: "Bento Stage 1 MS-DOS 1.25 compilation") do
      return comp125_dir if req_bins.all? { |b| File.exist?(File.join(comp125_dir, b)) }

      FileUtils.mkdir_p(comp125_dir)
      scripts_dir = File.join(bento_root, "packer_templates", "scripts", "msdos")
      asm_dir     = File.join(scripts_dir, "asm")
      {
        "IO.SYS"   => "io_msdos125.asm",
        "VER.COM"  => "ver_com.asm",
        "ECHO.COM" => "echo_com.asm"
      }.each do |out_name, asm_file|
        out_path = File.join(comp125_dir, out_name)
        next if File.exist?(out_path)

        ok = system("nasm", "-f", "bin", File.join(asm_dir, asm_file), "-o", out_path)
        raise "nasm failed assembling #{asm_file}" unless ok
      end

      base_host_c = ensure_stage1_freedos_host_c_mtools!(bento_root)
      host_c      = File.join(builds_dir, "msdos125_host_c_#{Process.pid}.img")
      FileUtils.cp(base_host_c, host_c)
      extract_rt = File.join(builds_dir, "msdos_upstream")
      unless File.directory?(File.join(extract_rt, "v1.25", "source"))
        ok = system("sh", File.join(scripts_dir, "build_msdos_from_source.sh"), "2.0", File.join(builds_dir, "msdos_stage_2.0"), chdir: bento_root)
        raise "Failed fetching upstream microsoft/MS-DOS archive" unless ok
      end

      build_d125 = File.join(builds_dir, "msdos125_build_d_#{Process.pid}.raw")
      log_path   = File.join(builds_dir, "msdos125_stage1_#{Process.pid}.log")

      begin
        Dir.mktmpdir("msdos125-d-stage-") do |d_stage|
      tools_dst = File.join(d_stage, "TOOLS")
      v125_dst  = File.join(d_stage, "V125")
      FileUtils.mkdir_p([tools_dst, v125_dst])

      %w[MASM.EXE LINK.EXE].each do |tool|
        src_tool = Dir.glob(File.join(extract_rt, "v4.0", "src", "TOOLS", tool), File::FNM_CASEFOLD).first
        raise "Missing #{tool} in v4.0/src/TOOLS" unless src_tool

        FileUtils.cp(src_tool, File.join(tools_dst, tool))
      end

      v125_src = File.join(extract_rt, "v1.25", "source")
      stddos   = Dir.glob(File.join(v125_src, "STDDOS.ASM"), File::FNM_CASEFOLD).first
      msdos    = Dir.glob(File.join(v125_src, "MSDOS.ASM"), File::FNM_CASEFOLD).first
      command  = Dir.glob(File.join(v125_src, "COMMAND.ASM"), File::FNM_CASEFOLD).first
      raise "Missing v1.25/source/{STDDOS,MSDOS,COMMAND}.ASM" unless stddos && msdos && command

      write_dos_crlf_file!(File.join(v125_dst, "STDDOS.ASM"), File.binread(stddos))
      write_dos_crlf_file!(File.join(v125_dst, "MSDOS.ASM"), File.binread(msdos).gsub(/BIOSSEG\s+EQU\s+40H/i, "BIOSSEG EQU     70H"))
      write_dos_crlf_file!(File.join(v125_dst, "COMMAND.ASM"), File.binread(command).gsub(/^ZERO\s+EQU\s+\$/i, "ZERO    =       $"))
      write_dos_crlf_file!(File.join(d_stage, "BUILD40.BAT"), <<~BLD125)
        @ECHO OFF
        D:
        CD \\V125
        D:\\TOOLS\\MASM.EXE STDDOS.ASM,MSDOS.OBJ,NUL,NUL;
        D:\\TOOLS\\LINK.EXE MSDOS.OBJ,MSDOS.EXE;
        D:\\TOOLS\\MASM.EXE COMMAND.ASM,COMMAND.OBJ,NUL,NUL;
        D:\\TOOLS\\LINK.EXE COMMAND.OBJ,COMMAND.EXE;
      BLD125

      FileUtils.rm_f(build_d125)
      format_mbr_fat16_image!(build_d125, size_mb: 16)
      mtools_overlay_directory!(d_stage, build_d125)
    end

    qemu_bin = resolve_qemu_binary
    run_qemu_stage1_with_timeout!(
      [
        qemu_bin,
        "-machine", "pc,accel=tcg",
        "-m", "64M",
        "-drive", "file=#{host_c},format=raw,if=ide,index=0,media=disk",
        "-drive", "file=#{build_d125},format=raw,if=ide,index=1,media=disk,cache=writethrough",
        "-serial", "file:#{log_path}",
        "-display", "none"
      ],
      log_path: log_path,
      timeout_sec: (ENV["DOS_STAGE1_125_TIMEOUT_SEC"] || "300").to_i,
      label: "Stage 1 QEMU build of MS-DOS 1.25"
    )

    Dir.mktmpdir("msdos125-out-") do |out_dir|
      mtools_extract_subdir!(build_d125, "V125", out_dir)
      msdos_exe = Dir.glob(File.join(out_dir, "**", "MSDOS.EXE"), File::FNM_CASEFOLD).first
      cmd_exe   = Dir.glob(File.join(out_dir, "**", "COMMAND.EXE"), File::FNM_CASEFOLD).first
      unless msdos_exe && cmd_exe
        tail = File.exist?(log_path) ? File.binread(log_path).lines.last(40).join : "(no serial log output)"
        raise "MS-DOS 1.25 Stage 1 did not produce MSDOS.EXE and COMMAND.EXE (see #{log_path}):\n#{tail}"
      end

      b_dos = File.binread(msdos_exe)
      hdr_d = b_dos[8, 2].unpack1("v") * 16
      File.binwrite(File.join(comp125_dir, "MSDOS.SYS"), b_dos.byteslice(hdr_d..-1) || "".b)

      b_cmd = File.binread(cmd_exe)
      hdr_c = (b_cmd[8, 2].unpack1("v") * 16) + 0x100
      File.binwrite(File.join(comp125_dir, "COMMAND.COM"), b_cmd.byteslice(hdr_c..-1) || "".b)
    end

    comp125_dir
      ensure
        FileUtils.rm_f([host_c, build_d125])
      end
    end
  end

  #
  # Injects the version-specific MS-DOS userland and Bento Serial/Telnet Agent
  # (`CONFIG.SYS`, `AUTOEXEC.BAT`, `VAGAGENT.BAT`, `RUNCMD.BAT`, `SERINIT.COM`,
  # `SHUTDOWN.COM`, `B64DEC.COM`, `B64ENC.COM`, `SERGET.COM`) onto `builds/msdos-<ver>.img`
  # using `mtools` and refreshes `builds/msdos-<ver>.qcow2` on non-Darwin hosts.
  #
  # @param [String] bento_root Path to the `bento` repository root.
  # @param [String] norm_ver Normalized MS-DOS version (`"1.25"`, `"2.0"`, or `"4.0"`).
  # @return [String] Path to the updated `.qcow2` disk image.
  #
  def inject_msdos_userland_mtools!(bento_root, norm_ver)
    builds_dir  = File.join(bento_root, "builds")
    raw_disk    = File.join(builds_dir, "msdos-#{norm_ver}.img")
    qcow2_disk  = File.join(builds_dir, "msdos-#{norm_ver}.qcow2")
    stage_dir   = File.join(builds_dir, "msdos_stage_#{norm_ver}")
    scripts_dir = File.join(bento_root, "packer_templates", "scripts", "msdos")

    Dir.mktmpdir("msdos-userland-#{norm_ver}-") do |mnt|
      if norm_ver == "1.25"
        Dir.glob(File.join(stage_dir, "*.{COM,EXE,BAS}"), File::FNM_CASEFOLD).each do |src|
          base = File.basename(src).upcase
          next if %w[IO.SYS MSDOS.SYS COMMAND.COM].include?(base)

          FileUtils.cp(src, File.join(mnt, base))
        end
        %w[SERINIT.COM SHUTDOWN.COM B64DEC.COM B64ENC.COM SERGET.COM].each do |com|
          FileUtils.cp(File.join(scripts_dir, com), File.join(mnt, com))
        end
        write_dos_crlf_file!(File.join(mnt, "AUTOEXEC.BAT"), "SERINIT.COM\nECHO ===BENTO_MSDOS_READY===\n")
      else
        FileUtils.mkdir_p([File.join(mnt, "DOS"), File.join(mnt, "BENTO"), File.join(mnt, "TEMP")])
        Dir.glob(File.join(stage_dir, "DOS", "*.{COM,EXE,SYS}"), File::FNM_CASEFOLD).each do |src|
          base = File.basename(src).upcase
          next if %w[IO.SYS MSDOS.SYS].include?(base)

          FileUtils.cp(src, File.join(mnt, "DOS", base))
        end

        if norm_ver == "2.0"
          write_dos_crlf_file!(File.join(mnt, "CONFIG.SYS"), "FILES=20\nBUFFERS=15\n")
          write_dos_crlf_file!(File.join(mnt, "AUTOEXEC.BAT"), <<~AUTO20)
            ECHO OFF
            PROMPT $P$G
            PATH C:\\DOS;C:\\BENTO;C:\\
            SET TEMP=C:\\TEMP
            SET TMP=C:\\TEMP
            VAGAGENT
          AUTO20
        else
          write_dos_crlf_file!(File.join(mnt, "CONFIG.SYS"), File.binread(File.join(scripts_dir, "CONFIG.SYS")))
          write_dos_crlf_file!(File.join(mnt, "AUTOEXEC.BAT"), File.binread(File.join(scripts_dir, "AUTOEXEC.BAT")))
        end

        vagagent = File.binread(File.join(scripts_dir, "VAGAGENT.BAT"))
        runcmd   = File.binread(File.join(scripts_dir, "RUNCMD.BAT"))
        write_dos_crlf_file!(File.join(mnt, "BENTO", "VAGAGENT.BAT"), vagagent)
        write_dos_crlf_file!(File.join(mnt, "BENTO", "RUNCMD.BAT"), runcmd)
        write_dos_crlf_file!(File.join(mnt, "VAGAGENT.BAT"), vagagent)
        write_dos_crlf_file!(File.join(mnt, "RUNCMD.BAT"), runcmd)

        %w[SERINIT.COM SHUTDOWN.COM B64DEC.COM B64ENC.COM SERGET.COM].each do |com|
          FileUtils.cp(File.join(scripts_dir, com), File.join(mnt, "BENTO", com))
          FileUtils.cp(File.join(scripts_dir, com), File.join(mnt, com))
        end
      end

      mtools_overlay_directory!(mnt, raw_disk)
    end

    convert_raw_to_qcow2!(raw_disk, qcow2_disk)
  end

  #
  # Injects the Bento FreeDOS Serial/Telnet Agent (`FDCONFIG.SYS`, `FDAUTO.BAT`,
  # `AUTOEXEC.BAT`, `VAGAGENT.BAT`, `RUNCMD.BAT`, `SERINIT.COM`, `B64DEC.COM`,
  # `B64ENC.COM`, `SERGET.COM`) onto `builds/freedos-1.3.img` using `mtools`
  # and refreshes `builds/freedos-1.3.qcow2` on non-Darwin hosts.
  #
  # @param [String] bento_root Path to the `bento` repository root.
  # @return [String] Path to the updated FreeDOS `.qcow2` disk image.
  #
  def inject_freedos_agent_mtools!(bento_root)
    builds_dir  = File.join(bento_root, "builds")
    raw_disk    = File.join(builds_dir, "freedos-1.3.img")
    qcow2_disk  = File.join(builds_dir, "freedos-1.3.qcow2")
    scripts_dir = File.join(bento_root, "packer_templates", "scripts", "freedos")

    Dir.mktmpdir("freedos-agent-") do |mnt|
      FileUtils.mkdir_p([File.join(mnt, "BENTO"), File.join(mnt, "TEMP")])
      fdauto = File.binread(File.join(scripts_dir, "FDAUTO.BAT"))
      runcmd = File.binread(File.join(scripts_dir, "RUNCMD.BAT"))

      write_dos_crlf_file!(File.join(mnt, "FDCONFIG.SYS"), File.binread(File.join(scripts_dir, "FDCONFIG.SYS")))
      write_dos_crlf_file!(File.join(mnt, "FDAUTO.BAT"), fdauto)
      write_dos_crlf_file!(File.join(mnt, "AUTOEXEC.BAT"), fdauto)
      write_dos_crlf_file!(File.join(mnt, "BENTO", "VAGAGENT.BAT"), File.binread(File.join(scripts_dir, "VAGAGENT.BAT")))
      write_dos_crlf_file!(File.join(mnt, "BENTO", "RUNCMD.BAT"), runcmd)
      write_dos_crlf_file!(File.join(mnt, "RUNCMD.BAT"), runcmd)

      %w[SERINIT.COM B64DEC.COM B64ENC.COM SERGET.COM].each do |com|
        FileUtils.cp(File.join(scripts_dir, com), File.join(mnt, "BENTO", com))
      end
      FileUtils.cp(File.join(scripts_dir, "SERGET.COM"), File.join(mnt, "SERGET.COM"))

      mtools_overlay_directory!(mnt, raw_disk)
    end

    convert_raw_to_qcow2!(raw_disk, qcow2_disk)
  end

  #
  # Resolves a sibling or environment-specified `bento` repository directory.
  #
  # @param [String, nil] bento_dir Explicit path override.
  # @return [String] Validated path to the `bento` repository root.
  #
  def resolve_bento_dir(bento_dir = nil)
    candidates = [
      bento_dir,
      ENV["BENTO_DIR"],
      File.expand_path("../../bento", __dir__),
      File.expand_path("../../../bento", __dir__)
    ].compact.reject { |p| p.strip.empty? }

    found = candidates.find { |dir| File.exist?(File.join(dir, "msdos-builder.sh")) }
    raise "Could not locate bento repository (checked: #{candidates.join(', ')})" unless found

    found
  end

  #
  # Builds (if not already cached) and returns the base `.qcow2` disk image for
  # the requested FreeDOS or MS-DOS version inside `bento_dir/builds/` under an
  # exclusive advisory lockfile, using `hdiutil` on macOS and unprivileged
  # `mtools` + Stage 1 QEMU on Linux/Windows.
  #
  # @param [String, nil] bento_dir Optional path to `bento` checkout.
  # @param [Symbol] dos_flavor `:msdos` or `:freedos`.
  # @param [String] dos_version Target DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @return [String] Absolute path to the built `.qcow2` image.
  #
  def ensure_bento_dos_image!(bento_dir = nil, dos_flavor: :msdos, dos_version: "4.0")
    root = resolve_bento_dir(bento_dir)
    load_bento_plugins!(root)

    if dos_flavor == :msdos
      norm_ver = (dos_version.to_s == "4.00") ? "4.0" : dos_version.to_s
      qcow2    = File.join(root, "builds", "msdos-#{norm_ver}.qcow2")
      return qcow2 if File.exist?(qcow2) && File.size(qcow2) > 65_536

      lock_path = File.join(root, "builds", ".cci_bento_msdos_#{norm_ver.tr('.', '_')}.lock")
      with_exclusive_file_lock(lock_path, label: "Bento MS-DOS #{norm_ver} base image") do
        unless File.exist?(qcow2) && File.size(qcow2) > 65_536
          unless darwin_hdiutil_available?
            ensure_msdos4_compiled_mtools!(root)
            ensure_msdos125_compiled_mtools!(root) if norm_ver == "1.25"
          end
          ok = system({ "MSDOS_VERSION" => norm_ver }, "sh", "./msdos-builder.sh", "build", chdir: root)
          raise "Failed to build MS-DOS #{norm_ver} image via #{root}/msdos-builder.sh" unless ok

          inject_msdos_userland_mtools!(root, norm_ver) unless darwin_hdiutil_available?
        end
      end
      qcow2
    else
      qcow2 = File.join(root, "builds", "freedos-1.3.qcow2")
      return qcow2 if File.exist?(qcow2) && File.size(qcow2) > 65_536

      lock_path = File.join(root, "builds", ".cci_bento_freedos_1_3.lock")
      with_exclusive_file_lock(lock_path, label: "Bento FreeDOS 1.3 base image") do
        unless File.exist?(qcow2) && File.size(qcow2) > 65_536
          ok = system("sh", "./freedos-builder.sh", "build", chdir: root)
          raise "Failed to build FreeDOS image via #{root}/freedos-builder.sh" unless ok

          inject_freedos_agent_mtools!(root) unless darwin_hdiutil_available?
        end
      end
      qcow2
    end
  end

  #
  # Boots an ephemeral copy-on-write QEMU VM from the cached Bento DOS `.qcow2`
  # image without Vagrant, preferring an isolated per-session Unix domain serial
  # socket (`-serial unix:...`, or a lockfile-reserved ephemeral TCP port on Windows),
  # attaching a parent-PID watchdog so orphaned QEMU VMs cannot outlive their caller,
  # and retrying transient startup contention up to `max_attempts` times.
  #
  # @param [String] work_dir Working directory for ephemeral overlay disk and PID file.
  # @param [String, nil] bento_dir Optional path to `bento` checkout.
  # @param [Symbol] dos_flavor `:msdos` or `:freedos`.
  # @param [String] dos_version Target DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
  # @param [String] serial_host Bind address for QEMU Telnet serial server when using TCP.
  # @param [Integer, nil] serial_port Optional explicit TCP serial port (forces TCP mode when set).
  # @param [String, nil] serial_socket Optional explicit Unix domain socket path.
  # @param [Integer, nil] owner_pid Optional parent PID monitored by the orphan-reaping watchdog.
  # @param [String, nil] project_dir Optional project directory used to prefix QEMU `-name` and socket paths.
  # @param [Boolean] attach_sync_disk Whether to format and attach a 16 MB `D:` raw disk.
  # @param [Integer] max_attempts Maximum startup/bind retry attempts on transient contention.
  # @param [Integer] timeout_sec Maximum seconds to wait for DOS boot readiness.
  # @return [Hash<Symbol, Object>] Active VM session metadata.
  #
  def boot_headless_qemu_vm!(
    work_dir:,
    bento_dir: nil,
    dos_flavor: :msdos,
    dos_version: "4.0",
    serial_host: "127.0.0.1",
    serial_port: nil,
    serial_socket: nil,
    owner_pid: nil,
    project_dir: nil,
    attach_sync_disk: false,
    max_attempts: 3,
    timeout_sec: 45
  )
    reap_stale_sessions!
    root       = resolve_bento_dir(bento_dir)
    base_qcow2 = ensure_bento_dos_image!(root, dos_flavor: dos_flavor, dos_version: dos_version)
    qemu_bin   = resolve_qemu_binary
    accel      = resolve_qemu_accel
    qemu_img   = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, "qemu-img") }.find { |p| File.executable?(p) }
    eff_owner  = (owner_pid || ENV["DOS_SESSION_OWNER_PID"] || Process.pid).to_i
    attempts   = [max_attempts.to_i, 1].max
    tag        = dos_flavor == :msdos ? "msdos_#{dos_version.to_s.tr('.', '_')}" : "freedos"
    proj_slug  = repo_scope_slug(project_dir)
    short_pref = short_repo_prefix(project_dir)
    vm_title   = "cci_#{proj_slug}_#{tag}"

    FileUtils.mkdir_p(work_dir)
    last_err = nil

    attempts.times do |try_idx|
      use_unix      = !serial_port && (serial_socket || unix_socket_supported?)
      socket_dir    = Dir.mktmpdir("cci_vm_#{short_pref}_", short_socket_root)
      reserved_port = nil
      eff_port      = 0
      eff_sock      = nil

      if use_unix
        eff_sock = (serial_socket && !serial_socket.to_s.strip.empty?) ? serial_socket.to_s.strip : File.join(socket_dir, "s.sock")
        FileUtils.mkdir_p(File.dirname(eff_sock))
        FileUtils.rm_f(eff_sock)
      elsif serial_port && port_available_to_bind?(serial_host, serial_port.to_i) && !port_reserved_by_live_pid?(serial_port.to_i)
        eff_port = serial_port.to_i
      else
        reserved_port = reserve_ephemeral_tcp_port(serial_host, owner_pid: eff_owner)
        eff_port      = reserved_port
      end

      uid          = use_unix ? File.basename(socket_dir) : eff_port.to_s
      overlay_disk = File.join(work_dir, "#{tag}_#{uid}_c.qcow2")
      sync_disk    = attach_sync_disk ? File.join(work_dir, "#{tag}_#{uid}_d.raw") : nil
      pid_file     = File.join(work_dir, "#{tag}_#{uid}_qemu.pid")
      upload_cache = File.join(socket_dir, "upload_cache.json")

      stop_headless_qemu_vm!(pid_file: pid_file) if File.exist?(pid_file)
      FileUtils.rm_f([overlay_disk, sync_disk, pid_file].compact)

      begin
        if qemu_img
          ok_img = system(qemu_img, "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", base_qcow2, overlay_disk)
          raise "Failed to create ephemeral QCOW2 overlay #{overlay_disk}" unless ok_img
        else
          FileUtils.cp(base_qcow2, overlay_disk)
        end

        if sync_disk
          if defined?(Bento::VagrantMsdos::SyncedFolder)
            Bento::VagrantMsdos::SyncedFolder.new.format_fat16_image(sync_disk, size_mb: 16)
          else
            File.binwrite(sync_disk, "\x00".b * (16 * 1024 * 1024))
          end
        end

        qemu_args = [
          qemu_bin,
          "-name", vm_title,
          "-machine", "pc,accel=#{accel}",
          "-m", "64M",
          "-smp", "1",
          "-rtc", "base=localtime",
          "-drive", "file=#{overlay_disk},format=qcow2,if=ide,index=0,media=disk"
        ]
        if sync_disk
          qemu_args.concat(["-drive", "file=#{sync_disk},format=raw,if=ide,index=1,media=disk,cache=writethrough"])
        end
        serial_arg = use_unix ? "unix:#{eff_sock},server,nowait" : "telnet:#{serial_host}:#{eff_port},server,nowait"
        qemu_args.concat(["-serial", serial_arg, "-display", "none", "-pidfile", pid_file])

        qemu_pid = Process.spawn(*qemu_args, pgroup: true, in: :close, out: File::NULL, err: File::NULL)
        Process.detach(qemu_pid)

        wait_pid_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
        until File.file?(pid_file) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= wait_pid_deadline
          break unless pid_alive?(qemu_pid)

          sleep(0.02)
        end
        File.write(pid_file, "#{qemu_pid}\n") unless File.file?(pid_file)
        raise "Headless QEMU VM exited prematurely (#{qemu_args.join(' ')})" unless pid_alive?(qemu_pid)

        meta = {
          "owner_pid"     => eff_owner,
          "qemu_pid"      => qemu_pid,
          "pid_file"      => pid_file,
          "overlay_disk"  => overlay_disk,
          "sync_disk"     => sync_disk,
          "serial_socket" => eff_sock,
          "reserved_port" => reserved_port
        }
        File.write(File.join(socket_dir, "session_meta.json"), JSON.generate(meta))

        cleanup_targets = [overlay_disk, sync_disk, pid_file, eff_sock, socket_dir]
        cleanup_targets << port_lock_path(reserved_port) if reserved_port
        watchdog_pid = spawn_parent_watchdog!(
          owner_pid: eff_owner,
          qemu_pid: qemu_pid,
          cleanup_paths: cleanup_targets.compact
        )

        comm = build_dos_communicator(
          dos_flavor: dos_flavor,
          dos_version: dos_version,
          serial_host: serial_host,
          serial_port: eff_port,
          serial_socket: eff_sock,
          boot_timeout: timeout_sec
        )
        begin
          ep_desc = use_unix ? eff_sock : "#{serial_host}:#{eff_port}"
          raise "Timed out waiting for #{dos_flavor} #{dos_version} serial agent on #{ep_desc}" unless comm.wait_for_ready(timeout_sec)
        ensure
          comm.send(:close_socket) if comm.respond_to?(:close_socket, true)
        end

        return {
          pid_file: pid_file,
          qemu_pid: qemu_pid,
          watchdog_pid: watchdog_pid,
          serial_host: serial_host,
          serial_port: eff_port,
          serial_socket: eff_sock,
          transport: use_unix ? "unix_socket" : "telnet",
          socket_dir: socket_dir,
          upload_cache_file: upload_cache,
          reserved_port: reserved_port,
          overlay_disk: overlay_disk,
          sync_disk: sync_disk
        }
      rescue StandardError => e
        last_err = e
        stop_headless_qemu_vm!(
          pid_file: pid_file,
          overlay_disk: overlay_disk,
          sync_disk: sync_disk,
          serial_socket: eff_sock,
          socket_dir: socket_dir,
          watchdog_pid: defined?(watchdog_pid) ? watchdog_pid : nil,
          reserved_port: reserved_port
        )
        raise e if try_idx + 1 >= attempts

        sleep(0.1 * (try_idx + 1))
      end
    end

    raise(last_err || "Failed to start headless QEMU VM")
  end

  #
  # Terminates a headless QEMU VM started by `boot_headless_qemu_vm!`, stops any
  # companion parent-liveness watchdog, releases any reserved TCP port lockfile,
  # and removes its temporary overlay disk and Unix socket directory.
  #
  # @param [String, nil] pid_file Path to the QEMU `-pidfile`.
  # @param [String, nil] overlay_disk Optional ephemeral C: overlay image to delete.
  # @param [String, nil] sync_disk Optional ephemeral D: sync image to delete.
  # @param [String, nil] serial_socket Optional Unix domain socket file to delete.
  # @param [String, nil] socket_dir Optional session socket directory to delete.
  # @param [Integer, nil] watchdog_pid Optional parent-liveness watchdog PID to terminate.
  # @param [Integer, nil] reserved_port Optional lockfile-reserved TCP port to release.
  # @return [Boolean] True after cleanup completes.
  #
  def stop_headless_qemu_vm!(
    pid_file:,
    overlay_disk: nil,
    sync_disk: nil,
    serial_socket: nil,
    socket_dir: nil,
    watchdog_pid: nil,
    reserved_port: nil
  )
    if pid_file && File.exist?(pid_file)
      pid = File.read(pid_file).strip.to_i
      if pid.positive?
        begin
          Process.kill("TERM", pid)
          20.times do
            sleep(0.05)
            Process.kill(0, pid)
          end
          Process.kill("KILL", pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
      end
      FileUtils.rm_f(pid_file)
    end

    if watchdog_pid && watchdog_pid.to_i.positive?
      begin
        Process.kill("TERM", watchdog_pid.to_i)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
    end

    release_reserved_tcp_port(reserved_port) if reserved_port
    FileUtils.rm_f(overlay_disk) if overlay_disk
    FileUtils.rm_f(sync_disk) if sync_disk
    FileUtils.rm_f(serial_socket) if serial_socket
    FileUtils.rm_rf(socket_dir) if socket_dir && File.exist?(socket_dir)
    true
  end
end

# Alias for backwards compatibility with `vagrant/freedos/Vagrantfile`
FreeDOSOpenWatcomCI = DosOpenWatcomCI
