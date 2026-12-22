# frozen_string_literal: true

# @file dos_ci_isolation.rb
# @brief Per-repo workspace isolation, Unix/TCP serial contention guards, watchdog lifecycle, incremental Ninja builds, and parallel DOS VM matrix execution.

require "digest"
require "fileutils"
require "json"
require "rbconfig"
require "securerandom"
require "shellwords"
require "socket"
require "tempfile"

# Shared OpenWatcom v2 and Bento MS-DOS / FreeDOS headless QEMU and Vagrant CI namespace.
module DosOpenWatcomCI
  # Provides concurrency-safe locking, non-intrusive socket/port allocation,
  # parent-bound QEMU watchdog supervision, per-repository incremental CMake/Ninja
  # build directories, binary upload deduplication, and parallel multi-VM CTest orchestration.
  module Isolation
    # @return [Array<Class>] Transient socket and stream exception classes eligible for communicator retry.
    TRANSIENT_COMM_ERRORS = [
      EOFError,
      Errno::EAGAIN,
      Errno::ECONNREFUSED,
      Errno::ECONNRESET,
      Errno::ENOTCONN,
      Errno::EPIPE
    ].freeze

    # @return [Hash<String, Hash<Symbol, String>>] Canonical DOS OS target metadata table.
    CANONICAL_OS_TARGETS = {
      "freedos"     => { tag: "freedos",    flavor: :freedos, version: "1.3",  vm: "freedos",  vdir: "freedos", port: "2323" },
      "freedos-1.3" => { tag: "freedos",    flavor: :freedos, version: "1.3",  vm: "freedos",  vdir: "freedos", port: "2323" },
      "msdos-4.0"   => { tag: "msdos-4.0",  flavor: :msdos,   version: "4.0",  vm: "msdos_40", vdir: "msdos",   port: "2324" },
      "msdos-4.00"  => { tag: "msdos-4.0",  flavor: :msdos,   version: "4.0",  vm: "msdos_40", vdir: "msdos",   port: "2324" },
      "4.0"         => { tag: "msdos-4.0",  flavor: :msdos,   version: "4.0",  vm: "msdos_40", vdir: "msdos",   port: "2324" },
      "4.00"        => { tag: "msdos-4.0",  flavor: :msdos,   version: "4.0",  vm: "msdos_40", vdir: "msdos",   port: "2324" },
      "msdos-2.0"   => { tag: "msdos-2.0",  flavor: :msdos,   version: "2.0",  vm: "msdos_20", vdir: "msdos",   port: "2326" },
      "msdos-2.00"  => { tag: "msdos-2.0",  flavor: :msdos,   version: "2.0",  vm: "msdos_20", vdir: "msdos",   port: "2326" },
      "2.0"         => { tag: "msdos-2.0",  flavor: :msdos,   version: "2.0",  vm: "msdos_20", vdir: "msdos",   port: "2326" },
      "2.00"        => { tag: "msdos-2.0",  flavor: :msdos,   version: "2.0",  vm: "msdos_20", vdir: "msdos",   port: "2326" },
      "msdos-1.25"  => { tag: "msdos-1.25", flavor: :msdos,   version: "1.25", vm: "msdos_125", vdir: "msdos",  port: "2325" },
      "1.25"        => { tag: "msdos-1.25", flavor: :msdos,   version: "1.25", vm: "msdos_125", vdir: "msdos",  port: "2325" }
    }.freeze

    #
    # Checks whether a host process with `pid` is currently alive.
    #
    # @param [Integer, String, nil] pid Process ID to probe.
    # @return [Boolean] True when `pid` is positive and exists in the host process table.
    #
    def pid_alive?(pid)
      pid_i = pid.to_i
      return false unless pid_i.positive?

      Process.kill(0, pid_i)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    #
    # Executes `block` while holding an exclusive advisory `File::LOCK_EX` lock on
    # `lock_path`, logging once via `log_info` if another process currently holds it.
    #
    # @param [String] lock_path Filesystem path to the advisory lockfile.
    # @param [String, nil] label Optional human-readable resource label for contention logs.
    # @param [Proc, nil] log_info Optional logger proc invoked when waiting on contention.
    # @param [Proc] block Critical section to run under the exclusive file lock.
    # @return [Object] Result returned by `block`.
    #
    def with_exclusive_file_lock(lock_path, label: nil, log_info: nil, &block)
      FileUtils.mkdir_p(File.dirname(lock_path))
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |lock_io|
        acquired = lock_io.flock(File::LOCK_EX | File::LOCK_NB)
        unless acquired
          log_info&.call("==> [Lock] Waiting for concurrent lock on #{label || lock_path}...")
          lock_io.flock(File::LOCK_EX)
        end
        begin
          block.call
        ensure
          lock_io.flock(File::LOCK_UN)
        end
      end
    end

    #
    # Atomically writes `content` to `dest_path` only when the file does not yet
    # exist or its byte contents differ, preserving existing `mtime` on no-op writes
    # so incremental CMake/Ninja builds do not recompile unchanged translation units.
    #
    # @param [String] dest_path Destination file path.
    # @param [String] content Desired file contents.
    # @param [Integer, nil] mode Optional POSIX permission bits (e.g., `0o755`).
    # @return [Boolean] True if `dest_path` was created or updated, false if unchanged.
    #
    def write_file_if_changed!(dest_path, content, mode: nil)
      desired = content.to_s.b
      if File.file?(dest_path) && File.binread(dest_path) == desired
        FileUtils.chmod(mode, dest_path) if mode
        return false
      end

      parent = File.dirname(dest_path)
      FileUtils.mkdir_p(parent)
      tmp_path = File.join(parent, ".#{File.basename(dest_path)}.tmp.#{Process.pid}.#{SecureRandom.hex(4)}")
      File.binwrite(tmp_path, desired)
      FileUtils.chmod(mode, tmp_path) if mode
      File.rename(tmp_path, dest_path)
      true
    ensure
      FileUtils.rm_f(tmp_path) if defined?(tmp_path) && tmp_path && File.exist?(tmp_path)
    end

    #
    # Determines whether Unix domain serial sockets (`UNIXSocket`) are supported on
    # the current host and not disabled via `DOS_FORCE_TCP=1`.
    #
    # @param [String, nil] host_os Optional `RbConfig` `host_os` override for testing.
    # @return [Boolean] True when QEMU `-serial unix:...` sockets can be used.
    #
    def unix_socket_supported?(host_os = nil)
      return false if ENV["DOS_FORCE_TCP"] == "1"

      os_str = (host_os || RbConfig::CONFIG["host_os"]).to_s.downcase
      return false if os_str.match?(/mswin|mingw/)

      defined?(UNIXSocket) ? true : false
    end

    #
    # Resolves a short writable base directory for Unix domain sockets and port
    # lockfiles so socket paths remain well below macOS's 104-byte `sun_path` limit.
    #
    # @param [String, nil] override_dir Optional explicit directory override.
    # @param [String] default_unix_tmp Preferred short system temp path (default `"/tmp"`).
    # @return [String] Short writable directory path.
    #
    def short_socket_root(override_dir = nil, default_unix_tmp: "/tmp")
      return override_dir if override_dir && !override_dir.strip.empty?
      return ENV["DOS_SOCKET_ROOT"].strip if ENV["DOS_SOCKET_ROOT"] && !ENV["DOS_SOCKET_ROOT"].strip.empty?
      return default_unix_tmp if File.directory?(default_unix_tmp) && File.writable?(default_unix_tmp)

      Dir.tmpdir
    end

    #
    # Non-intrusively checks whether `host:port` is free to bind by opening and
    # immediately closing a `TCPServer` without connecting to any live listener.
    # Unlike `TCPSocket.new`, this never hijacks or sends packets to an active
    # single-client QEMU Telnet serial server.
    #
    # @param [String] host Bind address to test.
    # @param [Integer] port TCP port number to test.
    # @return [Boolean] True if `host:port` can be bound cleanly.
    #
    def port_available_to_bind?(host, port)
      srv = TCPServer.new(host, port)
      srv.close
      true
    rescue StandardError
      false
    end

    #
    # Returns the lockfile path guarding an allocated TCP serial port.
    #
    # @param [Integer] port TCP port number.
    # @param [String, nil] lock_dir Optional directory override for port lockfiles.
    # @return [String] Lockfile path for `port`.
    #
    def port_lock_path(port, lock_dir: nil)
      File.join(short_socket_root(lock_dir), "cci_dos_port_#{port.to_i}.lock")
    end

    #
    # Checks whether `port` is currently reserved by a live process lockfile.
    # Reaps the lockfile automatically if its recorded owner PID is no longer alive.
    #
    # @param [Integer] port TCP port number to inspect.
    # @param [String, nil] lock_dir Optional directory override for port lockfiles.
    # @return [Boolean] True when a live process holds the port reservation lockfile.
    #
    def port_reserved_by_live_pid?(port, lock_dir: nil)
      lpath = port_lock_path(port, lock_dir: lock_dir)
      return false unless File.exist?(lpath)

      recorded = File.read(lpath).strip.to_i
      return true if pid_alive?(recorded)

      FileUtils.rm_f(lpath)
      false
    rescue StandardError
      false
    end

    #
    # Atomically reserves a conflict-free ephemeral TCP port on `host` backed by an
    # exclusive `File::CREAT | File::EXCL` PID lockfile so concurrent processes
    # cannot select the same port during the QEMU startup window.
    #
    # @param [String] host Bind address to probe.
    # @param [String, nil] lock_dir Optional directory override for port lockfiles.
    # @param [Integer, nil] owner_pid Optional PID to record in the lockfile (defaults to `Process.pid`).
    # @param [Integer] max_attempts Maximum allocation attempts before raising an error.
    # @return [Integer] Reserved ephemeral TCP port number.
    #
    def reserve_ephemeral_tcp_port(host = "127.0.0.1", lock_dir: nil, owner_pid: nil, max_attempts: 24)
      dir = short_socket_root(lock_dir)
      FileUtils.mkdir_p(dir)
      eff_pid = (owner_pid && owner_pid.to_i.positive?) ? owner_pid.to_i : Process.pid

      max_attempts.to_i.times do
        srv = TCPServer.new(host, 0)
        cand = srv.addr[1]
        srv.close

        next if port_reserved_by_live_pid?(cand, lock_dir: dir)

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

      raise "Unable to reserve a conflict-free ephemeral TCP port on #{host}"
    end

    #
    # Releases a previously reserved TCP port lockfile.
    #
    # @param [Integer, nil] port TCP port number to release.
    # @param [String, nil] lock_dir Optional directory override for port lockfiles.
    # @return [Boolean] True after lockfile removal.
    #
    def release_reserved_tcp_port(port, lock_dir: nil)
      return false unless port && port.to_i.positive?

      FileUtils.rm_f(port_lock_path(port.to_i, lock_dir: lock_dir))
      true
    end

    #
    # Computes the canonical 8-character lowercase SHA-256 hex digest of the
    # resolved `realpath` of `project_dir` (or `ENV["CMAKE_PROJECT_DIR"]` / `Dir.pwd`).
    #
    # @param [String, nil] project_dir Project path (defaults to `ENV["CMAKE_PROJECT_DIR"]` or `Dir.pwd`).
    # @return [String] 8-character lowercase SHA-256 hex digest.
    #
    def cwd_hash_for_project(project_dir = nil)
      raw = if project_dir && !project_dir.to_s.strip.empty?
              project_dir.to_s.strip
            elsif ENV["CMAKE_PROJECT_DIR"] && !ENV["CMAKE_PROJECT_DIR"].strip.empty?
              ENV["CMAKE_PROJECT_DIR"].strip
            else
              Dir.pwd
            end
      expanded  = File.expand_path(raw)
      canonical = File.exist?(expanded) ? File.realpath(expanded) : expanded
      Digest::SHA256.hexdigest(canonical)[0, 8]
    end

    #
    # Computes a deterministic, filesystem-safe `<name>_<8char_sha256>` slug unique
    # to the canonical `realpath` of `project_dir` so concurrent pre-commit hooks
    # across different repositories or git worktrees never collide.
    #
    # @param [String, nil] project_dir Project path (defaults to `ENV["CMAKE_PROJECT_DIR"]` or `Dir.pwd`).
    # @return [String] Unique repository scope slug.
    #
    def repo_scope_slug(project_dir = nil)
      explicit = ENV["C_CI_PROJECT_SLUG"].to_s.strip
      if (project_dir.nil? || project_dir.to_s.strip.empty?) && !explicit.empty?
        clean_exp = explicit.gsub(/[^A-Za-z0-9_]/, "_").gsub(/_+/, "_").sub(/\A_+/, "").sub(/_+\z/, "").downcase
        return clean_exp unless clean_exp.empty?
      end

      raw = if project_dir && !project_dir.to_s.strip.empty?
              project_dir.to_s.strip
            elsif ENV["CMAKE_PROJECT_DIR"] && !ENV["CMAKE_PROJECT_DIR"].strip.empty?
              ENV["CMAKE_PROJECT_DIR"].strip
            else
              Dir.pwd
            end
      expanded  = File.expand_path(raw)
      canonical = File.exist?(expanded) ? File.realpath(expanded) : expanded
      base      = File.basename(canonical).gsub(/[^A-Za-z0-9_]/, "_").gsub(/_+/, "_").sub(/\A_+/, "").sub(/_+\z/, "").downcase
      base      = "repo" if base.empty?
      digest    = Digest::SHA256.hexdigest(canonical)[0, 8]
      "#{base[0, 24]}_#{digest}"
    end

    #
    # Computes a compact (<= 16 character) `<prefix>_<8char_hash>` identifier for
    # Unix domain socket directories so paths remain well below macOS's 104-byte
    # `UNIXSocket` `sun_path` limit while visibly identifying the owning project.
    #
    # @param [String, nil] project_dir Optional project directory for per-repo scoping.
    # @return [String] Compact project prefix (at most 16 characters).
    #
    def short_repo_prefix(project_dir = nil)
      slug = repo_scope_slug(project_dir)
      slug.length > 16 ? "#{slug[0, 7]}_#{slug[-8, 8]}" : slug
    end

    #
    # Determines whether per-repository Vagrant VM name, `.vagrant` state, and port
    # isolation is active. Enabled by default unless `DOS_VAGRANT_PER_REPO=0` (or `false`).
    #
    # @return [Boolean] True when per-repository Vagrant isolation is active.
    #
    def per_repo_vagrant_isolation?
      raw = ENV["DOS_VAGRANT_PER_REPO"].to_s.strip.downcase
      !%w[0 false no off].include?(raw)
    end

    #
    # Maps a DOS OS identifier (`freedos`, `msdos-4.0`, `msdos-1.25`, `msdos-2.0`)
    # into a deterministic sub-slot offset `0..3` within a project's 8-port DOS block.
    #
    # @param [String, Symbol, nil] os_key DOS OS tag, version, or VM name.
    # @return [Integer] Deterministic port offset in `0..3`.
    #
    def dos_os_port_offset(os_key)
      key = os_key.to_s.strip.downcase
      return 0 if key.include?("freedos") || key == "1.3"
      return 2 if key.include?("1.25") || key.include?("125")
      return 3 if key.include?("2.0") || key.end_with?("_20") || key.include?("_20_")
      return 1 if key.include?("4.0") || key.end_with?("_40") || key.include?("_40_")

      0
    end

    #
    # Computes a deterministic per-project preferred TCP serial port in `40000..47995`
    # derived from the project CWD SHA-256 hash and `os_key` sub-slot (falling back to
    # `default_port` only when `DOS_VAGRANT_PER_REPO=0` disables per-repo isolation).
    #
    # @param [String, Symbol, nil] os_key DOS OS tag, version, or VM name.
    # @param [String, nil] project_dir Optional project directory for per-repo scoping.
    # @param [Integer] default_port Legacy shared fallback port when isolation is disabled.
    # @return [Integer] Preferred TCP serial port for `(project_dir, os_key)`.
    #
    def preferred_project_serial_port(os_key = "4.0", project_dir: nil, default_port: 2324)
      return default_port.to_i unless per_repo_vagrant_isolation?

      slot = cwd_hash_for_project(project_dir).to_i(16) % 1000
      40_000 + (slot * 8) + dos_os_port_offset(os_key)
    end

    #
    # Computes a deterministic per-project preferred QEMU user-mode SSH forwarding
    # port in `48000..55995` derived from the project CWD SHA-256 hash and `os_key`,
    # eliminating `50_000 + (serial_port % 10_000)` modulo collisions across projects.
    #
    # @param [String, Symbol, nil] os_key DOS OS tag, version, or VM name.
    # @param [String, nil] project_dir Optional project directory for per-repo scoping.
    # @param [Integer] default_port Legacy shared fallback SSH port when isolation is disabled.
    # @return [Integer] Preferred QEMU SSH forwarding port for `(project_dir, os_key)`.
    #
    def preferred_project_ssh_port(os_key = "4.0", project_dir: nil, default_port: 52_324)
      return default_port.to_i unless per_repo_vagrant_isolation?

      slot = cwd_hash_for_project(project_dir).to_i(16) % 1000
      48_000 + (slot * 8) + dos_os_port_offset(os_key)
    end

    #
    # Resolves the Vagrant machine name for `base_vm_name`, prefixing a unique
    # per-repository `<project_slug>_` identifier by default (unless disabled via
    # `DOS_VAGRANT_PER_REPO=0`).
    #
    # @param [String] base_vm_name Base VM name (`"msdos_40"`, `"msdos_20"`, `"msdos_125"`, `"freedos"`).
    # @param [String, nil] project_dir Optional project directory for per-repo scoping.
    # @return [String] Effective project-prefixed Vagrant VM name.
    #
    def resolve_vagrant_vm_name(base_vm_name, project_dir: nil)
      explicit_slug = ENV["DOS_VAGRANT_REPO_SLUG"].to_s.strip
      unless explicit_slug.empty?
        clean = explicit_slug.gsub(/[^A-Za-z0-9_]/, "_").gsub(/_+/, "_").sub(/\A_+/, "").sub(/_+\z/, "").downcase
        return "#{clean}_#{base_vm_name}" unless clean.empty?
      end
      return "#{repo_scope_slug(project_dir)}_#{base_vm_name}" if per_repo_vagrant_isolation?

      base_vm_name
    end

    #
    # Resolves the `.vagrant` state directory path (`VAGRANT_DOTFILE_PATH`) for a
    # Vagrant environment, isolating machine state, cloned boxes, locks, and ports
    # per repository by default (unless `DOS_VAGRANT_PER_REPO=0` is set).
    #
    # @param [String] vagrant_dir Directory containing the `Vagrantfile`.
    # @param [String, nil] project_dir Optional project directory for per-repo scoping.
    # @return [String] Absolute path to the effective Vagrant state directory.
    #
    def resolve_vagrant_dotfile_path(vagrant_dir, project_dir: nil)
      env_dot = ENV["VAGRANT_DOTFILE_PATH"].to_s.strip
      return File.expand_path(env_dot, vagrant_dir) unless env_dot.empty?

      if per_repo_vagrant_isolation?
        return File.join(Dir.tmpdir, "cci_vagrant_state", repo_scope_slug(project_dir), File.basename(vagrant_dir))
      end

      File.join(vagrant_dir, ".vagrant")
    end

    #
    # Retries transient socket or serial connection failures (`ECONNREFUSED`,
    # `ECONNRESET`, `EPIPE`, `EAGAIN`, `EOFError`) with exponential backoff so
    # rapid back-to-back CTest connections to QEMU's single-client serial chardev
    # never flake during socket re-arming.
    #
    # @param [Integer] max_attempts Maximum total attempts (>= 1).
    # @param [Float] base_delay Initial retry sleep duration in seconds.
    # @param [Proc] block Operation to execute with transient retry protection.
    # @return [Object] Result returned by `block`.
    #
    def with_communicator_retries(max_attempts: 5, base_delay: 0.05, &block)
      attempts = [max_attempts.to_i, 1].max
      try_idx  = 0
      begin
        try_idx += 1
        block.call
      rescue StandardError => e
        transient = TRANSIENT_COMM_ERRORS.any? { |cls| e.is_a?(cls) } ||
                    e.message.to_s.match?(/Connection closed by .* serial\/telnet bridge|Connection reset|Broken pipe/i)
        raise e unless transient && try_idx < attempts

        sleep(base_delay.to_f * (2**(try_idx - 1)))
        retry
      end
    end

    #
    # Constructs a configured `Bento::VagrantMsdos::Communicator` or
    # `Bento::VagrantFreedos::Communicator` bound to either a `:unix_socket`
    # (`serial_socket`) or `:telnet` (`serial_host:serial_port`).
    #
    # @param [Symbol, String] dos_flavor `:msdos` or `:freedos`.
    # @param [String] dos_version DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
    # @param [String] serial_host TCP Telnet host IP when using `:telnet`.
    # @param [Integer] serial_port TCP Telnet port when using `:telnet`.
    # @param [String, nil] serial_socket Optional Unix domain socket path for `:unix_socket`.
    # @param [Integer, nil] boot_timeout Optional boot readiness timeout in seconds.
    # @return [Object] Configured Bento DOS communicator instance.
    #
    def build_dos_communicator(
      dos_flavor:,
      dos_version: "4.0",
      serial_host: "127.0.0.1",
      serial_port: 2324,
      serial_socket: nil,
      boot_timeout: nil
    )
      DosOpenWatcomCI.load_bento_plugins!
      use_unix = serial_socket && !serial_socket.to_s.strip.empty?

      if dos_flavor.to_sym == :msdos
        cfg = Bento::VagrantMsdos::Config.new
        if use_unix
          cfg.transport     = :unix_socket
          cfg.serial_socket = serial_socket.to_s.strip
        else
          cfg.transport = :telnet
          cfg.host      = serial_host
          cfg.port      = serial_port.to_i
        end
        cfg.dos_version  = (dos_version.to_s == "4.00") ? "4.0" : dos_version.to_s
        cfg.boot_timeout = boot_timeout if boot_timeout
        cfg.finalize!
        vm   = Struct.new(:communicator, :guest).new(:msdos, :msdos)
        conf = Struct.new(:vm, :msdos).new(vm, cfg)
        Bento::VagrantMsdos::Communicator.new(Struct.new(:config, :data_dir).new(conf, nil))
      else
        cfg = Bento::VagrantFreedos::Config.new
        if use_unix
          cfg.transport     = :unix_socket
          cfg.serial_socket = serial_socket.to_s.strip
        else
          cfg.transport = :telnet
          cfg.host      = serial_host
          cfg.port      = serial_port.to_i
        end
        cfg.boot_timeout = boot_timeout if boot_timeout
        cfg.finalize!
        vm   = Struct.new(:communicator, :guest).new(:freedos, :freedos)
        conf = Struct.new(:vm, :freedos).new(vm, cfg)
        Bento::VagrantFreedos::Communicator.new(Struct.new(:config, :data_dir).new(conf, nil))
      end
    end

    #
    # Checks whether a guest serial endpoint (Unix domain socket or TCP port) exists
    # and is bound on the host without disrupting active Telnet sessions.
    #
    # @param [String] serial_host TCP host address.
    # @param [Integer] serial_port TCP port number.
    # @param [String, nil] serial_socket Optional Unix domain socket path.
    # @return [Boolean] True if the Unix socket exists or the TCP port is bound.
    #
    def endpoint_reachable?(serial_host, serial_port, serial_socket: nil)
      if serial_socket && !serial_socket.to_s.strip.empty?
        return File.exist?(serial_socket.to_s.strip)
      end

      !port_available_to_bind?(serial_host, serial_port.to_i)
    end

    #
    # Reaps any orphaned `cci_*vm_*` QEMU sessions and stale `cci_dos_port_*.lock`
    # files under `root_dir` whose recorded `owner_pid` is no longer alive.
    #
    # @param [String, nil] root_dir Optional socket/session root override.
    # @return [Integer] Number of orphaned VM sessions reaped.
    #
    def reap_stale_sessions!(root_dir = nil)
      base = short_socket_root(root_dir)
      reaped = 0

      Dir.glob(File.join(base, "cci_*vm_*", "session_meta.json")).each do |meta_path|
        sdir = File.dirname(meta_path)
        meta = JSON.parse(File.read(meta_path))
        owner = meta["owner_pid"].to_i
        next if owner.positive? && pid_alive?(owner)

        DosOpenWatcomCI.stop_headless_qemu_vm!(
          pid_file: meta["pid_file"],
          overlay_disk: meta["overlay_disk"],
          sync_disk: meta["sync_disk"],
          serial_socket: meta["serial_socket"],
          socket_dir: sdir,
          reserved_port: meta["reserved_port"]
        )
        FileUtils.rm_rf(sdir)
        reaped += 1
      rescue StandardError
        FileUtils.rm_rf(sdir) if defined?(sdir) && sdir
      end

      Dir.glob(File.join(base, "cci_dos_port_*.lock")).each do |lpath|
        pid = File.read(lpath).strip.to_i
        FileUtils.rm_f(lpath) unless pid_alive?(pid)
      rescue StandardError
        nil
      end

      reaped
    end

    #
    # Spawns a detached parent-liveness watchdog process that monitors `owner_pid`
    # and `qemu_pid`, automatically terminating `qemu_pid` and removing
    # `cleanup_paths` if `owner_pid` dies unexpectedly (even via `SIGKILL`).
    #
    # @param [Integer] owner_pid Parent orchestrator PID whose lifetime bounds QEMU.
    # @param [Integer] qemu_pid Child QEMU hypervisor PID to terminate if `owner_pid` exits.
    # @param [Array<String>, nil] cleanup_paths Optional files/directories to remove on orphan cleanup.
    # @param [Float] poll_interval Polling interval in seconds (default `0.5`).
    # @return [Integer, nil] Spawned watchdog PID, or `nil` if `owner_pid`/`qemu_pid` is invalid.
    #
    def spawn_parent_watchdog!(owner_pid:, qemu_pid:, cleanup_paths: nil, poll_interval: 0.5)
      opid = owner_pid.to_i
      qpid = qemu_pid.to_i
      return nil unless opid.positive? && qpid.positive?

      script = <<~'RUBY'
        require "fileutils"
        opid  = ARGV[0].to_i
        qpid  = ARGV[1].to_i
        delay = ARGV[2].to_f
        paths = ARGV[3..-1] || []

        alive = lambda do |pid|
          begin
            Process.kill(0, pid)
            true
          rescue Errno::ESRCH
            false
          rescue Errno::EPERM
            true
          end
        end

        loop do
          exit(0) unless alive.call(qpid)
          unless alive.call(opid)
            begin
              Process.kill("TERM", qpid)
              20.times do
                sleep(0.05)
                break unless alive.call(qpid)
              end
              Process.kill("KILL", qpid) if alive.call(qpid)
            rescue Errno::ESRCH, Errno::EPERM
              nil
            end
            paths.each { |p| FileUtils.rm_rf(p) if p && !p.empty? }
            exit(0)
          end
          sleep(delay)
        end
      RUBY

      clean_list = Array(cleanup_paths).compact.map(&:to_s)
      wpid = Process.spawn(
        RbConfig.ruby,
        "-e",
        script,
        opid.to_s,
        qpid.to_s,
        poll_interval.to_s,
        *clean_list,
        in: :close,
        out: File::NULL,
        err: File::NULL
      )
      Process.detach(wpid)
      wpid
    end

    #
    # Selects the fastest supported CMake generator on the host (`"Ninja"` when
    # `ninja` or `ninja-build` is installed in `PATH`, falling back to `"Watcom WMake"`),
    # honoring `ENV["DOS_CMAKE_GENERATOR"]` when explicitly specified.
    #
    # @param [String, nil] path_env Optional `PATH` environment string override.
    # @return [String] CMake generator name (`"Ninja"` or `"Watcom WMake"`).
    #
    def resolve_cmake_generator(path_env = nil)
      explicit = ENV["DOS_CMAKE_GENERATOR"].to_s.strip
      return explicit unless explicit.empty?

      dirs = (path_env || ENV["PATH"]).to_s.split(File::PATH_SEPARATOR).reject { |d| d.include?("/opt/vagrant") }
      has_ninja = %w[ninja ninja.exe ninja-build ninja-build.exe].any? do |bin|
        dirs.any? { |dir| File.file?(File.join(dir, bin)) && File.executable?(File.join(dir, bin)) }
      end
      has_ninja ? "Ninja" : "Watcom WMake"
    end

    #
    # Resolves isolated, per-repository and per-architecture `[build_dir, toolchain_dir]`
    # directories so concurrent pre-commit hooks across repos (and parallel `I86` + `I386`
    # builds within the same repo) never share mutable CMake caches, toolchains, or wrappers.
    #
    # @param [String] project_dir Resolved source CMake project directory.
    # @param [String] target_arch Target DOS architecture (`"I86"` or `"I386"`).
    # @param [String, nil] base_dir Optional base directory fallback.
    # @return [Array(String, String)] `[build_dir, toolchain_dir]`.
    #
    def resolve_project_build_layout(project_dir, target_arch, base_dir: nil)
      _ = base_dir
      arch_low = target_arch.to_s.strip.downcase
      work_env = ENV["DOS_WORK_DIR"].to_s.strip

      unless work_env.empty?
        scoped = File.join(work_env, "#{repo_scope_slug(project_dir)}_#{arch_low}")
        return [File.join(scoped, "build"), File.join(scoped, "toolchain")]
      end

      candidate = File.join(project_dir, "build_msdos_#{arch_low}")
      if File.symlink?(candidate) || (File.directory?(project_dir) && File.writable?(project_dir))
        return [candidate, File.join(candidate, ".dos_toolchain")]
      end

      scoped = File.join(Dir.tmpdir, "cci_dos_builds", "#{repo_scope_slug(project_dir)}_#{arch_low}")
      [File.join(scoped, "build"), File.join(scoped, "toolchain")]
    end

    #
    # Prepares `build_dir` for incremental CMake builds (supporting symlinks and
    # dangling symlinks to external build volumes) and scrubs stale CMake cache
    # metadata only when the source path, build path, generator, or toolchain changed.
    #
    # @param [String] build_dir Logical build directory path (regular dir or symlink).
    # @param [String] project_dir Source CMake project directory.
    # @param [String] generator Expected CMake generator (`"Ninja"` or `"Watcom WMake"`).
    # @param [String] toolchain_file Expected `dos_openwatcom_toolchain.cmake` path.
    # @return [String] Resolved physical `realpath` backing `build_dir`.
    #
    def ensure_incremental_build_dir!(build_dir, project_dir:, generator:, toolchain_file:)
      if File.symlink?(build_dir)
        raw_target = File.expand_path(File.readlink(build_dir), File.dirname(build_dir))
        FileUtils.mkdir_p(raw_target)
      else
        FileUtils.mkdir_p(build_dir)
      end
      real_bld = File.realpath(build_dir)

      if ENV["DOS_CLEAN_BUILD"] == "1"
        Dir.children(real_bld).each do |entry|
          next if %w[.cci_build.lock .dos_toolchain].include?(entry)

          FileUtils.rm_rf(File.join(real_bld, entry))
        end
        return real_bld
      end

      cache_file = File.join(build_dir, "CMakeCache.txt")
      if File.file?(cache_file)
        abs_src  = File.expand_path(project_dir)
        real_src = File.exist?(abs_src) ? File.realpath(abs_src) : abs_src
        abs_bld  = File.expand_path(build_dir)
        abs_tc   = File.expand_path(toolchain_file)
        real_tc  = File.exist?(abs_tc) ? File.realpath(abs_tc) : abs_tc

        head = File.binread(cache_file, 32_768).to_s.force_encoding("UTF-8").scrub
        stale = false

        if (m_home = head.match(/^CMAKE_HOME_DIRECTORY:INTERNAL=(.+)$/))
          ch = m_home[1].strip
          ch_real = File.exist?(ch) ? File.realpath(ch) : ch
          stale = true if ch != abs_src && ch_real != real_src
        end

        if (m_bdir = head.match(/^CMAKE_CACHEFILE_DIR:INTERNAL=(.+)$/))
          cb = m_bdir[1].strip
          cb_real = File.exist?(cb) ? File.realpath(cb) : cb
          stale = true unless [abs_bld, real_bld].include?(cb) || [abs_bld, real_bld].include?(cb_real)
        end

        if (m_gen = head.match(/^CMAKE_GENERATOR:INTERNAL=(.+)$/))
          stale = true if m_gen[1].strip != generator
        end

        if (m_tc = head.match(/^CMAKE_TOOLCHAIN_FILE:(?:FILEPATH|PATH|STRING|UNINITIALIZED)=(.+)$/))
          ct = m_tc[1].strip
          ct_real = File.exist?(ct) ? File.realpath(ct) : ct
          stale = true unless [abs_tc, real_tc].include?(ct) || [abs_tc, real_tc].include?(ct_real)
        end

        if stale
          %w[CMakeCache.txt CMakeFiles build.ninja rules.ninja Makefile .dos_cmake_sig].each do |item|
            FileUtils.rm_rf(File.join(real_bld, item))
          end
        end
      end

      real_bld
    end

    #
    # Uploads `exe_path` to `dos_exe` inside the running DOS guest via `SERGET.COM`,
    # skipping redundant uploads when `cache_file` records that the exact same binary
    # (`realpath`, `size`, `mtime`) is already present on that VM session. On flat-root
    # MS-DOS 1.25 (`delete_previous_root_exe: true`), deletes any prior root `.EXE`
    # when switching to a different binary so FAT root space stays clean.
    #
    # @param [Object] comm Active DOS communicator instance.
    # @param [String] exe_path Host path to the compiled DOS `.exe`.
    # @param [String] dos_exe Destination DOS path inside the guest.
    # @param [String, nil] cache_file Optional JSON cache file path scoped to this VM session.
    # @param [Boolean] delete_previous_root_exe True on MS-DOS 1.25 to evict the prior root `.EXE`.
    # @return [Boolean] True if the binary was uploaded over serial, false on cache hit.
    #
    def cached_upload_dos_binary!(comm, exe_path, dos_exe, cache_file: nil, delete_previous_root_exe: false)
      if cache_file.nil? || cache_file.to_s.strip.empty?
        comm.fast_upload_file!(exe_path, dos_exe)
        return true
      end

      cpath    = cache_file.to_s.strip
      stat     = File.stat(exe_path)
      real_src = File.realpath(exe_path)
      sig      = { "src" => real_src, "size" => stat.size, "mtime" => stat.mtime.to_f }

      with_exclusive_file_lock("#{cpath}.lock", label: "DOS upload cache") do
        state = if File.file?(cpath)
                  begin
                    JSON.parse(File.read(cpath))
                  rescue JSON::ParserError
                    {}
                  end
                else
                  {}
                end
        entries = state["entries"].is_a?(Hash) ? state["entries"] : {}
        return false if entries[dos_exe] == sig

        if delete_previous_root_exe && state["last_root_exe"] && state["last_root_exe"] != dos_exe
          prev_leaf = state["last_root_exe"].to_s.split(DosOpenWatcomCI::BS).last
          comm.execute("DEL #{prev_leaf}", error_check: false) if prev_leaf && !prev_leaf.empty?
          entries.delete(state["last_root_exe"])
        end

        comm.fast_upload_file!(exe_path, dos_exe)
        entries[dos_exe] = sig
        state["entries"] = entries
        state["last_root_exe"] = dos_exe if delete_previous_root_exe
        FileUtils.mkdir_p(File.dirname(cpath))
        File.write(cpath, JSON.generate(state))
        true
      end
    end

    #
    # Builds the sanitized host environment hash and `system` options used for
    # OpenWatcom CMake configuration, compilation, and CTest execution.
    #
    # @param [String] watcom_root Host OpenWatcom root directory.
    # @param [String] bin_path Host OpenWatcom (and 16-bit wrapper) `PATH` prefix.
    # @param [String] target_arch Target CPU mode (`"I86"` or `"I386"`).
    # @param [String, nil] bento_lib Resolved Bento `lib/` directory.
    # @return [Array(Hash<String, String>, Hash<Symbol, Boolean>)] `[env_vars, sys_opts]`.
    #
    def build_watcom_host_env(watcom_root:, bin_path:, target_arch:, bento_lib: nil)
      clean_path = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).reject { |p| p.include?("/opt/vagrant") }.join(File::PATH_SEPARATOR)
      env_vars = {
        "WATCOM"          => watcom_root,
        "INCLUDE"         => File.join(watcom_root, "h"),
        "EDPATH"          => File.join(watcom_root, "eddat"),
        "WIPFC"           => File.join(watcom_root, "wipfc"),
        "PATH"            => "#{bin_path}#{File::PATH_SEPARATOR}#{clean_path}",
        "DOS_TARGET_ARCH" => target_arch,
        "BENTO_LIB_DIR"   => bento_lib || File.expand_path("../../bento/lib", __dir__),
        "CFLAGS"          => nil,
        "CXXFLAGS"        => nil,
        "LDFLAGS"         => nil,
        "RUBYLIB"         => nil,
        "GEM_HOME"        => nil,
        "GEM_PATH"        => nil,
        "BUNDLE_GEMFILE"  => nil
      }

      disable_inherit = (ENV["DOS_DISABLE_ENV_INHERITANCE"] || "false").downcase == "true"
      if disable_inherit
        %w[HOME TEMP TMP TMPDIR USER SYSTEMROOT COMSPEC].each do |keep_key|
          env_vars[keep_key] = ENV[keep_key] if ENV[keep_key]
        end
      end

      extra_env_json = ENV["DOS_EXTRA_ENV_JSON"]
      if extra_env_json && !extra_env_json.strip.empty? && extra_env_json.strip != "{}"
        parsed_env = JSON.parse(extra_env_json)
        if parsed_env.is_a?(Hash)
          parsed_env.each do |k, v|
            key_s = k.to_s
            next if %w[PATH WATCOM INCLUDE EDPATH WIPFC CFLAGS CXXFLAGS LDFLAGS].include?(key_s)

            env_vars[key_s] = v.nil? ? nil : v.to_s
          end
        end
      end

      sys_opts = disable_inherit ? { unsetenv_others: true } : {}
      [env_vars, sys_opts]
    end

    #
    # Incrementally configures and compiles `project_dir` for `target_arch` (`I86` or
    # `I386`) inside an isolated per-repository build directory protected by an
    # exclusive advisory lockfile, preferring `Ninja` parallel builds when available.
    #
    # @param [String, nil] project_dir Source CMake project path (generates sample project if nil/empty).
    # @param [String] target_arch Target DOS architecture (`"I86"` or `"I386"`).
    # @param [String, nil] base_dir Base workspace fallback directory.
    # @param [String, nil] bento_dir Optional path to `bento` repository checkout.
    # @param [Symbol] dos_flavor Target DOS flavor (`:msdos` or `:freedos`) for MS-DOS-specific flags.
    # @param [Proc, nil] log_info Optional logger callback.
    # @return [Hash<Symbol, Object>] Compiled build metadata (`:build_dir`, `:env_vars`, `:sys_opts`, `:watcom_root`).
    #
    def compile_dos_project!(
      project_dir:,
      target_arch: "I86",
      base_dir: nil,
      bento_dir: nil,
      dos_flavor: :msdos,
      log_info: nil
    )
      logger = log_info || ->(msg) { $stdout.puts(msg) }
      arch   = target_arch.to_s.strip.upcase
      raise "Unsupported DOS_TARGET_ARCH '#{arch}' (expected I86 or I386)" unless %w[I86 I386].include?(arch)

      eff_base    = base_dir || __dir__
      bento_lib   = DosOpenWatcomCI.load_bento_plugins!(bento_dir)
      watcom_root = DosOpenWatcomCI.ensure_host_openwatcom!(eff_base, log_info: logger)

      resolved_proj = if project_dir && !project_dir.to_s.strip.empty?
                        File.expand_path(project_dir.to_s.strip, eff_base)
                      else
                        sample_root = File.join(Dir.tmpdir, "cci_dos_sample_#{Process.pid}")
                        DosOpenWatcomCI.generate_sample_cmake_project!(sample_root)
                        sample_root
                      end

      build_dir, tc_dir = resolve_project_build_layout(resolved_proj, arch, base_dir: eff_base)
      generator         = resolve_cmake_generator
      expected_tc_file  = File.join(tc_dir, "dos_openwatcom_toolchain.cmake")
      real_bld          = ensure_incremental_build_dir!(
        build_dir,
        project_dir: resolved_proj,
        generator: generator,
        toolchain_file: expected_tc_file
      )

      lock_file = File.join(real_bld, ".cci_build.lock")
      with_exclusive_file_lock(lock_file, label: "DOS #{arch} build (#{File.basename(resolved_proj)})", log_info: logger) do
        real_bld = ensure_incremental_build_dir!(
          build_dir,
          project_dir: resolved_proj,
          generator: generator,
          toolchain_file: expected_tc_file
        )

        toolchain_file, emulator_script, bin_path = DosOpenWatcomCI.write_cmake_toolchain_and_emulator!(
          tc_dir,
          watcom_root,
          "127.0.0.1",
          2324,
          target_arch: arch,
          dos_flavor: dos_flavor,
          dos_version: "4.0",
          project_dir: resolved_proj
        )

        env_vars, sys_opts = build_watcom_host_env(
          watcom_root: watcom_root,
          bin_path: bin_path,
          target_arch: arch,
          bento_lib: bento_lib
        )

        auto_flag_enabled = (ENV["DOS_AUTO_TEST_FLAG"] || "true").downcase != "false"
        cfg_args = DosOpenWatcomCI.build_cmake_configure_args(
          project_dir: resolved_proj,
          build_dir: build_dir,
          toolchain_file: toolchain_file,
          build_type: ENV["DOS_BUILD_TYPE"],
          project_name: ENV["DOS_PROJECT_NAME"],
          auto_test_flag: auto_flag_enabled,
          cmake_configure_flags: ENV["DOS_CMAKE_CONFIGURE_FLAGS"],
          msdos_cmake_configure_flags: (dos_flavor == :msdos ? ENV["DOS_MSDOS_CMAKE_CONFIGURE_FLAGS"] : nil),
          generator: generator
        )

        sig_path     = File.join(real_bld, ".dos_cmake_sig")
        desired_sig  = JSON.generate({ "generator" => generator, "cfg_args" => cfg_args })
        has_manifest = File.file?(File.join(build_dir, "CMakeCache.txt")) &&
                       (File.file?(File.join(build_dir, "build.ninja")) || File.file?(File.join(build_dir, "Makefile")))
        needs_cfg    = !has_manifest || !File.file?(sig_path) || File.read(sig_path) != desired_sig

        if needs_cfg
          logger.call("==> [CMake+OpenWatcom] Configuring DOS (#{arch}, #{generator}) '#{resolved_proj}' in #{build_dir}...")
          cfg_ok = system(env_vars, "cmake", *cfg_args, **sys_opts)
          raise "CMake configuration with OpenWatcom (#{arch}) failed!" unless cfg_ok

          write_file_if_changed!(sig_path, desired_sig)
        end

        build_extra = Shellwords.split(ENV["DOS_CMAKE_BUILD_FLAGS"].to_s)
        logger.call("==> [CMake+OpenWatcom] Building DOS (#{arch}, #{generator}) binaries in #{build_dir}...")
        bld_ok = system(env_vars, "cmake", "--build", build_dir, *build_extra, **sys_opts)
        raise "CMake build with OpenWatcom (#{arch}) failed!" unless bld_ok

        {
          project_dir: resolved_proj,
          target_arch: arch,
          build_dir: build_dir,
          toolchain_file: toolchain_file,
          emulator_script: emulator_script,
          bin_path: bin_path,
          env_vars: env_vars,
          sys_opts: sys_opts,
          watcom_root: watcom_root,
          bento_lib: bento_lib
        }
      end
    end

    #
    # Compiles `project_dir` across one or more DOS architectures (`I86`, `I386`),
    # running architecture builds concurrently on separate threads when `parallel` is true.
    #
    # @param [String] project_dir Source CMake project directory.
    # @param [Array<String>, nil] arch_list List of architectures (defaults to `["I86", "I386"]`).
    # @param [String, nil] base_dir Base workspace fallback directory.
    # @param [String, nil] bento_dir Optional path to `bento` repository checkout.
    # @param [Boolean] parallel Whether to compile multiple architectures concurrently.
    # @param [Proc, nil] log_info Optional logger callback.
    # @return [Hash<String, Hash<Symbol, Object>>] Map of uppercase arch name to compiled metadata hash.
    #
    def compile_dos_archs!(
      project_dir:,
      arch_list: nil,
      base_dir: nil,
      bento_dir: nil,
      parallel: true,
      log_info: nil
    )
      archs = Array(arch_list || %w[I86 I386]).map { |a| a.to_s.strip.upcase }.reject(&:empty?).uniq
      archs = %w[I86 I386] if archs.empty?

      if !parallel || archs.size <= 1 || ENV["DOS_PARALLEL_BUILDS"] == "0"
        results = {}
        archs.each do |arch|
          results[arch] = compile_dos_project!(
            project_dir: project_dir,
            target_arch: arch,
            base_dir: base_dir,
            bento_dir: bento_dir,
            log_info: log_info
          )
        end
        return results
      end

      DosOpenWatcomCI.ensure_host_openwatcom!(base_dir || __dir__, log_info: log_info)
      mutex   = Mutex.new
      results = {}
      threads = archs.map do |arch|
        Thread.new do
          res = compile_dos_project!(
            project_dir: project_dir,
            target_arch: arch,
            base_dir: base_dir,
            bento_dir: bento_dir,
            log_info: log_info
          )
          mutex.synchronize { results[arch] = res }
        end
      end
      threads.each(&:join)
      results
    end

    #
    # Executes CTest for an already-compiled `compiled` DOS build against a running
    # FreeDOS or MS-DOS guest over either a Unix domain serial socket or TCP Telnet port.
    #
    # @param [Hash<Symbol, Object>] compiled Build metadata returned by `compile_dos_project!`.
    # @param [Symbol] dos_flavor `:msdos` or `:freedos`.
    # @param [String] dos_version Target DOS version (`"1.25"`, `"2.0"`, `"4.0"`, or `"1.3"`).
    # @param [String] serial_host TCP host IP when using `:telnet`.
    # @param [Integer] serial_port TCP port number when using `:telnet`.
    # @param [String, nil] serial_socket Optional Unix domain socket path when using `:unix_socket`.
    # @param [String, nil] upload_cache_file Optional per-VM binary upload deduplication cache file.
    # @param [Object, nil] machine Optional Vagrant machine object.
    # @param [Boolean] provision_guest Whether to run `provision_dos_guest!` prior to `ctest`.
    # @param [String, nil] capture_log_path Optional file path to redirect `ctest` stdout/stderr into.
    # @param [Proc, nil] log_info Optional info logger callback.
    # @param [Proc, nil] log_detail Optional detail logger callback.
    # @return [Boolean] True when all CTest suites pass.
    #
    def execute_ctest_on_dos_vm!(
      compiled:,
      dos_flavor:,
      dos_version:,
      serial_host: "127.0.0.1",
      serial_port: 2324,
      serial_socket: nil,
      upload_cache_file: nil,
      machine: nil,
      provision_guest: true,
      capture_log_path: nil,
      log_info: nil,
      log_detail: nil
    )
      logger      = log_info || ->(msg) { $stdout.puts(msg) }
      target_arch = compiled[:target_arch]

      if provision_guest
        DosOpenWatcomCI.provision_dos_guest!(
          compiled[:watcom_root],
          serial_host,
          serial_port,
          dos_flavor: dos_flavor,
          dos_version: dos_version,
          upload_dos32a: (target_arch == "I386"),
          machine: machine,
          serial_socket: serial_socket,
          log_info: logger,
          log_detail: log_detail
        )
      end

      if machine && machine.respond_to?(:communicate) && machine.communicate.respond_to?(:close_socket, true)
        machine.communicate.send(:close_socket)
      end

      eff_sock = (serial_socket && !serial_socket.to_s.strip.empty?) ? serial_socket.to_s.strip : nil
      port_str = serial_port.to_i.positive? ? serial_port.to_s : nil
      ctest_env = compiled[:env_vars].merge(
        "DOS_FLAVOR"            => dos_flavor.to_s,
        "DOS_VERSION"           => dos_version.to_s,
        "DOS_SERIAL_HOST"       => serial_host,
        "DOS_SERIAL_PORT"       => port_str,
        "FREEDOS_SERIAL_HOST"   => serial_host,
        "FREEDOS_SERIAL_PORT"   => port_str,
        "MSDOS_SERIAL_HOST"     => serial_host,
        "MSDOS_SERIAL_PORT"     => port_str,
        "DOS_SERIAL_SOCKET"     => eff_sock,
        "FREEDOS_SERIAL_SOCKET" => eff_sock,
        "MSDOS_SERIAL_SOCKET"   => eff_sock,
        "DOS_UPLOAD_CACHE_FILE" => (upload_cache_file && !upload_cache_file.to_s.strip.empty?) ? upload_cache_file.to_s.strip : nil
      )

      spawn_opts = compiled[:sys_opts].dup
      if capture_log_path
        spawn_opts[:out] = [capture_log_path, "a"]
        spawn_opts[:err] = %i[child out]
      end

      os_label = dos_flavor == :msdos ? "MS-DOS #{dos_version}" : "FreeDOS"
      logger.call("==> [CTest+#{os_label}] Executing DOS (#{target_arch}) test suite inside #{os_label} VM...")
      tst_ok = system(ctest_env, "ctest", "--test-dir", compiled[:build_dir], "--output-on-failure", "-V", **spawn_opts)
      raise "CTest execution inside #{os_label} (#{target_arch}) failed!" unless tst_ok

      logger.call("==> [CTest+#{os_label}] All OpenWatcom DOS (#{target_arch}) CTest suites passed on #{os_label}!")
      true
    end

    #
    # Parses and normalizes a comma-separated or array list of DOS OS targets into
    # canonical target descriptor hashes (`:tag`, `:flavor`, `:version`, `:vm`, `:vdir`, `:port`).
    #
    # @param [Array<String>, String] raw_os_targets Raw OS list (e.g., `"msdos"`, `"all"`, `"msdos-4.0,1.25"`).
    # @return [Array<Hash<Symbol, Object>>] Ordered list of normalized OS target metadata hashes.
    #
    def normalize_matrix_os_targets(raw_os_targets)
      tokens = Array(raw_os_targets).flat_map { |item| item.to_s.split(",") }.map(&:strip).reject(&:empty?)
      tokens = %w[freedos msdos-4.0 msdos-2.0 msdos-1.25] if tokens.empty? || tokens == ["all"]
      tokens = %w[msdos-4.0 msdos-2.0 msdos-1.25] if tokens == ["msdos"]

      tokens.map do |tok|
        entry = CANONICAL_OS_TARGETS[tok.downcase]
        raise "Unknown OS target '#{tok}'" unless entry

        entry.dup
      end
    end

    #
    # Orchestrates the complete build-once, test-many DOS matrix across one or more
    # projects, architectures (`I86`, `I386`), and DOS operating systems (`msdos-4.0`,
    # `msdos-2.0`, `msdos-1.25`, `freedos`). In `standalone` mode, compiles each
    # `(project, arch)` once on the host and runs all target DOS VMs concurrently
    # over isolated Unix domain sockets (or lockfile-reserved TCP ports on Windows).
    #
    # @param [Array<String>, String] os_targets Requested DOS OS targets.
    # @param [Array<String>] project_dirs Resolved project directory paths to build and test.
    # @param [Array<String>, String] arch_list Requested CPU modes (`I86`, `I386`).
    # @param [String] run_mode Execution mode (`"standalone"` or `"vagrant"`).
    # @param [String, nil] bento_dir Path to `bento` repository checkout.
    # @param [String, nil] script_dir Path to `c-ci` root directory.
    # @param [Boolean] parallel_vms Whether to run standalone OS VMs concurrently.
    # @param [String, nil] summary_file Optional file path where formatted summary lines are written.
    # @return [Boolean] True when all `(OS, Project, Arch)` combinations pass.
    #
    def run_dos_matrix!(
      os_targets:,
      project_dirs:,
      arch_list:,
      run_mode: "standalone",
      bento_dir: nil,
      script_dir: nil,
      parallel_vms: true,
      summary_file: nil
    )
      os_entries = normalize_matrix_os_targets(os_targets)
      archs      = Array(arch_list).flat_map { |a| a.to_s.split(",") }.map { |a| a.strip.upcase }.reject(&:empty?).uniq
      archs      = %w[I86 I386] if archs.empty? || archs == ["ALL"]
      projs      = Array(project_dirs).map { |p| File.expand_path(p) }
      cci_root   = script_dir || File.expand_path("..", __dir__)

      # Phase 1: Compile every (project, arch) ONCE on the host!
      compiled_map = {}
      projs.each do |proj_dir|
        compiled_map[proj_dir] = compile_dos_archs!(
          project_dir: proj_dir,
          arch_list: archs,
          base_dir: File.join(cci_root, "vagrant", "msdos"),
          bento_dir: bento_dir,
          parallel: true
        )
      end

      if run_mode == "standalone"
        os_entries.each do |os_meta|
          DosOpenWatcomCI.ensure_bento_dos_image!(
            bento_dir,
            dos_flavor: os_meta[:flavor],
            dos_version: os_meta[:version]
          )
        end
      end

      use_parallel_vms = (run_mode == "standalone") &&
                         parallel_vms &&
                         os_entries.size > 1 &&
                         ENV["DOS_PARALLEL_VMS"] != "0"

      print_mutex  = Mutex.new
      summary_rows = Array.new(os_entries.size) { [] }
      overall_ok   = true

      run_single_os = lambda do |os_meta, idx|
        tag        = os_meta[:tag]
        flavor     = os_meta[:flavor]
        ver        = os_meta[:version]
        vdir       = File.join(cci_root, "vagrant", os_meta[:vdir])
        short_pref = short_repo_prefix(projs.first)
        buffered   = use_parallel_vms
        Tempfile.create(["cci_ctest_#{short_pref}_#{tag.tr('.', '_')}_", ".log"]) do |cap_tf|
          cap_path = buffered ? cap_tf.path : nil
          cap_tf.close
          log_cb = if buffered
                     ->(m) { File.open(cap_path, "a") { |f| f.puts(m) } }
                   else
                     ->(m) { $stdout.puts(m) }
                   end

          session       = nil
          serial_host   = "127.0.0.1"
          serial_port   = preferred_project_serial_port(tag, project_dir: projs.first, default_port: os_meta[:port].to_i)
          serial_socket = nil
          upload_cache  = nil
          ver_str       = "#{flavor.to_s.upcase} #{ver}"

          begin
            if run_mode == "standalone"
              vm_work = Dir.mktmpdir("cci_vm_#{short_pref}_#{tag.tr('.', '_')}_")
              session = DosOpenWatcomCI.boot_headless_qemu_vm!(
                work_dir: vm_work,
                bento_dir: bento_dir,
                dos_flavor: flavor,
                dos_version: ver,
                owner_pid: Process.pid,
                project_dir: projs.first
              )
              serial_host   = session[:serial_host]
              serial_port   = session[:serial_port]
              serial_socket = session[:serial_socket]
              upload_cache  = session[:upload_cache_file]
            else
              dot_dir  = resolve_vagrant_dotfile_path(vdir, project_dir: projs.first)
              vm_name  = resolve_vagrant_vm_name(os_meta[:vm], project_dir: projs.first)
              pfile    = File.join(dot_dir, "#{vm_name}_serial_port")
              serial_port = File.read(pfile).strip.to_i if File.file?(pfile) && File.read(pfile).strip.to_i.positive?
              unless endpoint_reachable?(serial_host, serial_port)
                vag_env = {
                  "VAGRANT_DOTFILE_PATH" => dot_dir,
                  "MSDOS_VERSION"        => ver,
                  "CMAKE_PROJECT_DIR"    => projs.first
                }
                ok_up   = system(vag_env, "vagrant", "up", vm_name, chdir: vdir)
                raise "vagrant up #{vm_name} failed in #{vdir}" unless ok_up

                serial_port = File.read(pfile).strip.to_i if File.file?(pfile) && File.read(pfile).strip.to_i.positive?
              end
            end

            first_watcom = compiled_map[projs.first][archs.first][:watcom_root]
            prov_res = DosOpenWatcomCI.provision_dos_guest!(
              first_watcom,
              serial_host,
              serial_port,
              dos_flavor: flavor,
              dos_version: ver,
              upload_dos32a: archs.include?("I386"),
              serial_socket: serial_socket,
              return_ver_output: true,
              log_info: log_cb,
              log_detail: log_cb
            )
            ver_str = prov_res if prov_res.is_a?(String) && !prov_res.strip.empty?

            projs.each do |proj_dir|
              proj_name = File.basename(proj_dir)
              archs.each do |arch|
                header = [
                  "================================================================================",
                  "==> [DOS Matrix] OS=#{tag} (#{ver_str}) | Project=#{proj_name} | Arch=#{arch} | Mode=#{run_mode}",
                  "================================================================================"
                ]
                header.each { |h| log_cb.call(h) }

                t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
                status_str = "PASSED"
                begin
                  execute_ctest_on_dos_vm!(
                    compiled: compiled_map[proj_dir][arch],
                    dos_flavor: flavor,
                    dos_version: ver,
                    serial_host: serial_host,
                    serial_port: serial_port,
                    serial_socket: serial_socket,
                    upload_cache_file: upload_cache,
                    provision_guest: false,
                    capture_log_path: cap_path,
                    log_info: log_cb,
                    log_detail: log_cb
                  )
                rescue StandardError => e
                  log_cb.call("ERROR: #{e.message}")
                  status_str = "FAILED"
                  print_mutex.synchronize { overall_ok = false }
                end
                elapsed = format("%.2fs", Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0)
                summary_rows[idx] << format("%-12s | %-34s | %-15s | %-5s | %-7s | %-8s", tag, ver_str, proj_name, arch, status_str, elapsed)
              end
            end
          ensure
            if session
              DosOpenWatcomCI.stop_headless_qemu_vm!(
                pid_file: session[:pid_file],
                overlay_disk: session[:overlay_disk],
                sync_disk: session[:sync_disk],
                serial_socket: session[:serial_socket],
                socket_dir: session[:socket_dir],
                reserved_port: session[:reserved_port]
              )
              FileUtils.rm_rf(vm_work) if defined?(vm_work) && vm_work
            end
            if buffered && cap_path && File.file?(cap_path)
              print_mutex.synchronize do
                cap_text = File.read(cap_path)
                $stdout.puts(cap_text) unless cap_text.strip.empty?
                $stdout.flush
              end
            end
          end
        end
      end

      if use_parallel_vms
        threads = os_entries.each_with_index.map do |os_meta, idx|
          Thread.new { run_single_os.call(os_meta, idx) }
        end
        threads.each(&:join)
      else
        os_entries.each_with_index { |os_meta, idx| run_single_os.call(os_meta, idx) }
      end

      flat_rows = summary_rows.flatten
      File.write(summary_file, "#{flat_rows.join("\n")}\n") if summary_file && !summary_file.to_s.strip.empty?

      $stdout.puts("")
      $stdout.puts("============================================================================================================")
      $stdout.puts(format("%-12s | %-34s | %-15s | %-5s | %-7s | %-8s", "OS Target", "DOS VER Output", "Project", "Arch", "CTest", "Time"))
      $stdout.puts("------------------------------------------------------------------------------------------------------------")
      flat_rows.each { |r| $stdout.puts(r) }
      $stdout.puts("============================================================================================================")
      $stdout.flush

      overall_ok
    end
  end
end
