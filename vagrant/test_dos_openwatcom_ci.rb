# frozen_string_literal: true

# @file test_dos_openwatcom_ci.rb
# @brief Minitest unit and 100% line-coverage test suite for `DosOpenWatcomCI` and `DosOpenWatcomCI::Isolation`.

require "coverage"
Coverage.start

require "minitest/autorun"
require "socket"
require "tmpdir"
require_relative "dos_openwatcom_ci"

if ARGV.empty?
  Minitest.after_run do
    cov_map = Coverage.result
    target  = File.realpath(File.join(__dir__, "dos_ci_isolation.rb"))
    counts  = cov_map[target] || cov_map[File.join(__dir__, "dos_ci_isolation.rb")]
    if counts
      missed = []
      counts.each_with_index do |hits, idx|
        missed << (idx + 1) if !hits.nil? && hits.zero?
      end
      unless missed.empty?
        warn "Coverage failure in dos_ci_isolation.rb: uncovered lines #{missed.join(', ')}"
        exit!(1)
      end
    end
  end
end

# Fake communicator double used to test binary upload deduplication and FreeDOS/MS-DOS guest helpers.
class FakeDosCommunicator
  # @return [Array<Array<String>>] Recorded `[from, to]` uploads.
  attr_reader :uploads
  # @return [Array<String>] Recorded executed DOS commands.
  attr_reader :commands

  # Initializes an empty fake DOS communicator.
  #
  # @return [FakeDosCommunicator] New test double instance.
  def initialize
    @uploads  = []
    @commands = []
  end

  # Records a simulated `SERGET.COM` binary upload.
  #
  # @param [String] from Host file path.
  # @param [String] to Guest DOS destination path.
  # @return [Boolean] Always true.
  def fast_upload_file!(from, to)
    @uploads << [from, to]
    true
  end

  # Records a simulated DOS guest command execution.
  #
  # @param [String] cmd DOS command string.
  # @param [Hash] _opts Execution options hash.
  # @return [Integer] Exit code `0`.
  def execute(cmd, _opts = {})
    @commands << cmd
    yield(:stdout, "MS-DOS Version 4.00\n") if block_given? && cmd == "VER"
    0
  end
end

# Unit tests covering `DosOpenWatcomCI` CMake argument construction, OpenWatcom
# path resolution, DOS/32A legacy MS-DOS binary patching, CRLF normalization,
# MBR+FAT16 image creation, per-repo workspace isolation, Unix/TCP socket and
# lockfile contention guards, parent-bound QEMU watchdogs, incremental Ninja
# builds, upload deduplication, and parallel multi-VM matrix execution.
class TestDosOpenWatcomCI < Minitest::Test
  # Temporarily overrides environment variables for the duration of `block`.
  #
  # @param [Hash<String, String, nil>] overrides Map of env keys to temporary values.
  # @param [Proc] block Block executed under the temporary environment.
  # @return [Object] Result returned by `block`.
  def with_temp_env(overrides, &block)
    saved = {}
    overrides.each do |k, v|
      saved[k] = ENV[k]
      v.nil? ? ENV.delete(k) : (ENV[k] = v)
    end
    block.call
  ensure
    saved.each { |k, v| v.nil? ? ENV.delete(k) : (ENV[k] = v) }
  end

  # Temporarily replaces singleton method `method_name` on `target` for the duration of `block`.
  #
  # @param [Object] target Target module or object.
  # @param [Symbol] method_name Singleton method name to stub.
  # @param [Object] replacement Proc or value used as replacement implementation.
  # @param [Proc] block Block executed while the stub is active.
  # @return [Object] Result returned by `block`.
  def with_stub(target, method_name, replacement, &block)
    sc    = target.singleton_class
    alias_name = :"__orig_test_#{method_name}_#{object_id}"
    sc.send(:alias_method, alias_name, method_name)
    sc.send(:define_method, method_name) do |*args, **kwargs, &b|
      if replacement.respond_to?(:call)
        if kwargs.empty?
          replacement.call(*args, &b)
        else
          replacement.call(*args, **kwargs, &b)
        end
      else
        replacement
      end
    end
    block.call
  ensure
    if sc.method_defined?(alias_name)
      sc.send(:remove_method, method_name)
      sc.send(:alias_method, method_name, alias_name)
      sc.send(:remove_method, alias_name)
    end
  end

  # Verifies `resolve_watcom_root` honors `WATCOM` and `DOS_WATCOM_ROOT` overrides.
  def test_resolve_watcom_root_precedence
    with_temp_env("WATCOM" => "/custom/watcom", "DOS_WATCOM_ROOT" => "/cache/watcom") do
      assert_equal "/custom/watcom", DosOpenWatcomCI.resolve_watcom_root("/tmp")
      ENV.delete("WATCOM")
      assert_equal "/cache/watcom", DosOpenWatcomCI.resolve_watcom_root("/tmp")
    end
  end

  # Verifies `build_cmake_configure_args` emits `_BUILD_TESTING=ON`, generator overrides, and DOS flags.
  def test_build_cmake_configure_args
    args = DosOpenWatcomCI.build_cmake_configure_args(
      project_dir: "/workspace/c-str-span",
      build_dir: "/tmp/build_dos",
      toolchain_file: "/tmp/dos_toolchain.cmake",
      build_type: "Release",
      project_name: "",
      auto_test_flag: true,
      cmake_configure_flags: "-DFOO=1 -DBAR=two",
      msdos_cmake_configure_flags: "-DMSDOS_EXTRA=ON"
    )

    assert_includes args, "Watcom WMake"
    assert_includes args, "-DCMAKE_BUILD_TYPE=Release"
    assert_includes args, "-DC_STR_SPAN_BUILD_TESTING=ON"
    assert_includes args, "-DC_STR_SPAN_TESTING=ON"
    assert_includes args, "-DFOO=1"
    assert_includes args, "-DBAR=two"
    assert_includes args, "-DMSDOS_EXTRA=ON"

    ninja_args = DosOpenWatcomCI.build_cmake_configure_args(
      project_dir: "/workspace/c-str-span",
      build_dir: "/tmp/build_dos",
      toolchain_file: "/tmp/dos_toolchain.cmake",
      auto_test_flag: false,
      generator: "Ninja"
    )
    assert_includes ninja_args, "Ninja"
    refute_includes ninja_args, "-DC_STR_SPAN_BUILD_TESTING=ON"
  end

  # Verifies `darwin_hdiutil_available?` respects `DOS_FORCE_MTOOLS=1`.
  def test_darwin_hdiutil_force_mtools_override
    with_temp_env("DOS_FORCE_MTOOLS" => "1") do
      refute DosOpenWatcomCI.darwin_hdiutil_available?
    end
  end

  # Verifies `write_dos_crlf_file!` strips Ctrl-Z (`0x1A`) and writes strict CRLF endings.
  def test_write_dos_crlf_file
    nl   = DosOpenWatcomCI::NL
    crlf = DosOpenWatcomCI::CRLF
    eof  = [0x1A].pack("C")
    Dir.mktmpdir("dos-crlf-") do |dir|
      target = File.join(dir, "SUB", "TEST.BAT")
      DosOpenWatcomCI.write_dos_crlf_file!(target, "ECHO ONE#{nl}ECHO TWO#{crlf}#{eof}")
      raw = File.binread(target)
      assert_equal "ECHO ONE#{crlf}ECHO TWO#{crlf}".b, raw
      refute_includes raw, eof
    end
  end

  # Verifies `format_mbr_fat16_image!` and `detect_fat_partition_offset` for 16 MB and 32 MB disks.
  def test_format_mbr_fat16_image_and_offset
    crlf = DosOpenWatcomCI::CRLF
    Dir.mktmpdir("dos-fat16-") do |dir|
      img16 = File.join(dir, "disk16.raw")
      DosOpenWatcomCI.format_mbr_fat16_image!(img16, size_mb: 16)
      assert_equal 16 * 1024 * 1024, File.size(img16)
      assert_equal 63 * 512, DosOpenWatcomCI.detect_fat_partition_offset(img16)

      img32 = File.join(dir, "disk32.raw")
      DosOpenWatcomCI.format_mbr_fat16_image!(img32, size_mb: 32)
      assert_equal 32 * 1024 * 1024, File.size(img32)
      assert_equal 63 * 512, DosOpenWatcomCI.detect_fat_partition_offset(img32)
      vbr = File.binread(img32, 512, 63 * 512)
      spf = vbr.byteslice(22, 2).unpack1("v")
      assert_operator spf, :>=, 64

      has_mcopy = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? do |p|
        File.executable?(File.join(p, "mcopy"))
      end
      if has_mcopy
        stage = File.join(dir, "stage")
        out   = File.join(dir, "out")
        FileUtils.mkdir_p(File.join(stage, "OUT40"))
        File.binwrite(File.join(stage, "OUT40", "HELLO.TXT"), "HELLO DOS#{crlf}")
        assert_equal 1, DosOpenWatcomCI.mtools_overlay_directory!(stage, img32)
        assert DosOpenWatcomCI.mtools_extract_subdir!(img32, "OUT40", out)
        extracted = Dir.glob(File.join(out, "**", "HELLO.TXT"), File::FNM_CASEFOLD).first
        refute_nil extracted
        assert_equal "HELLO DOS#{crlf}".b, File.binread(extracted)
      end
    end
  end

  # Verifies `linear_executable?` and `patch_dos32a_for_legacy_dos` behavior.
  def test_linear_executable_and_dos32a_patch
    refute DosOpenWatcomCI.linear_executable?("MZ_NOT_SHORT")
    fake_mz = ([0].pack("C") * 128).b
    fake_mz[0, 2] = "MZ".b
    fake_mz[0x3C, 4] = [64].pack("V")
    fake_mz[64, 2] = "LE".b
    assert DosOpenWatcomCI.linear_executable?(fake_mz)

    stub = ([0].pack("C") * 0x4100).b
    stub[0x015B, 6] = [0xB4, 0x30, 0xCD, 0x21, 0x3C, 0x04].pack("C*")
    patched = DosOpenWatcomCI.patch_dos32a_for_legacy_dos(stub)
    assert_equal [0x3C, 0x00].pack("C*"), patched.byteslice(0x015F, 2)
  end

  # Verifies `generate_sample_cmake_project!` creates valid C89 files with escaped `\n` sequences.
  def test_generate_sample_cmake_project
    Dir.mktmpdir("dos-sample-") do |dir|
      DosOpenWatcomCI.generate_sample_cmake_project!(dir)
      assert File.file?(File.join(dir, "CMakeLists.txt"))
      assert File.file?(File.join(dir, "src", "dosmath.c"))
      add_src = File.read(File.join(dir, "tests", "test_add.c"))
      mul_src = File.read(File.join(dir, "tests", "test_mul.c"))
      assert_includes add_src, '\n"'
      assert_includes mul_src, '\n"'
    end
  end

  # Verifies `write_cmake_toolchain_and_emulator!` generates valid scripts and preserves mtimes on no-op rewrites.
  def test_write_cmake_toolchain_and_emulator_syntax_and_mtime_preservation
    Dir.mktmpdir("dos-tc-") do |dir|
      ow_dir = File.join(dir, "watcom")
      FileUtils.mkdir_p([File.join(ow_dir, "binl64"), File.join(ow_dir, "h")])

      %w[I86 I386].each do |arch|
        work_sub = File.join(dir, "work_#{arch}")
        tc_file, emu_rb, _bin = DosOpenWatcomCI.write_cmake_toolchain_and_emulator!(
          work_sub,
          ow_dir,
          "127.0.0.1",
          2324,
          target_arch: arch,
          dos_flavor: :msdos,
          dos_version: "4.0"
        )
        assert system(RbConfig.ruby, "-c", emu_rb, out: File::NULL, err: File::NULL)
        emu_src = File.read(emu_rb)
        assert_includes emu_src, "!v.empty? && v.to_i.positive?"
        assert_includes emu_src, 'ENV["MSDOS_SERIAL_SOCKET"]'
        assert_includes emu_src, 'ENV["FREEDOS_SERIAL_SOCKET"]'
        tc_content = File.read(tc_file)
        refute_includes tc_content, "system dos4g"

        compat_h = File.join(work_sub, "openwatcom_compat.h")
        old_time = Time.at(Time.now.to_i - 120)
        File.utime(old_time, old_time, compat_h)
        DosOpenWatcomCI.write_cmake_toolchain_and_emulator!(
          work_sub,
          ow_dir,
          "127.0.0.1",
          2324,
          target_arch: arch,
          dos_flavor: :msdos,
          dos_version: "4.0"
        )
        assert_equal old_time.to_i, File.mtime(compat_h).to_i
      end
    end
  end

  # Verifies `run_qemu_stage1_with_timeout!` handles clean exit, failure diagnostics, and hung timeouts.
  def test_run_qemu_stage1_with_timeout_success_failure_and_timeout
    Dir.mktmpdir("dos-stage1-timeout-") do |dir|
      log_ok = File.join(dir, "ok.log")
      assert DosOpenWatcomCI.run_qemu_stage1_with_timeout!(
        ["/bin/sh", "-c", "exit 0"],
        log_path: log_ok,
        timeout_sec: 30,
        label: "Mock Stage 1 OK"
      )

      log_fail = File.join(dir, "fail.log")
      err_fail = assert_raises(RuntimeError) do
        DosOpenWatcomCI.run_qemu_stage1_with_timeout!(
          ["/bin/sh", "-c", 'printf "MOCK_SERIAL_FAIL\n" > "$1"; exit 2', "sh", log_fail],
          log_path: log_fail,
          timeout_sec: 30,
          label: "Mock Stage 1 Fail"
        )
      end
      assert_includes err_fail.message, "Mock Stage 1 Fail failed"
      assert_includes err_fail.message, "MOCK_SERIAL_FAIL"

      log_hang = File.join(dir, "hang.log")
      err_hang = assert_raises(RuntimeError) do
        DosOpenWatcomCI.run_qemu_stage1_with_timeout!(
          ["/bin/sh", "-c", 'printf "MOCK_SERIAL_HANG\n" > "$1"; sleep 30', "sh", log_hang],
          log_path: log_hang,
          timeout_sec: 2,
          label: "Mock Stage 1 Hang"
        )
      end
      assert_includes err_hang.message, "timed out after 2s"
      assert_includes err_hang.message, "MOCK_SERIAL_HANG"
    end
  end

  # Verifies Stage 1 FreeDOS host bootstrap uses `C:\COMMAND.COM`, serial logging, and CRLF-normalizes `TOOLS.INI`.
  def test_stage1_freedos_config_and_tools_ini_normalization
    rb_src = File.read(File.join(__dir__, "dos_openwatcom_ci.rb"))
    assert_includes rb_src, "SHELL=C:\\\\COMMAND.COM C:\\\\ /E:2048 /P=C:\\\\FDAUTO.BAT"
    refute_includes rb_src, "SHELLHIGH=C:\\\\FDOS\\\\BIN\\\\COMMAND.COM"
    assert_includes rb_src, "C:\\\\SERINIT.COM"
    assert_includes rb_src, "CTTY COM1"
    refute_includes rb_src, 'sub != "TOOLS"'
    assert_includes rb_src, "COPY /Y \\\\SRC\\\\BIOS\\\\MSLOAD.COM \\\\OUT40\\\\MSLOAD.COM"
    assert_includes rb_src, "ZERO    =       $"
    assert_includes rb_src, "LINK.EXE MSDOS.OBJ,MSDOS.EXE;"
    refute_includes rb_src, "LINK.EXE MSDOS.OBJ,MSDOS.EXE,NUL,NUL;"
  end

  # Verifies `run_dos_watcom_matrix.sh` traps `EXIT INT TERM HUP` and prints `serial_socket` or `serial_port` on stdout.
  def test_run_dos_watcom_matrix_traps_exit_and_isolates_serial_port_stdout
    sh_src = File.read(File.expand_path("../run_dos_watcom_matrix.sh", __dir__))
    assert_includes sh_src, "trap 'cleanup' EXIT INT TERM HUP"
    assert_includes sh_src, 'export DOS_SESSION_OWNER_PID="$$"'
    assert_includes sh_src, ">&2"
    assert_includes sh_src, 'meta["serial_socket"]'
    assert_includes sh_src, 'puts(sock.empty? ? meta["serial_port"] : sock)'
  end

  # Verifies `pid_alive?`, `with_exclusive_file_lock` contention logging, and `write_file_if_changed!`.
  def test_pid_alive_file_lock_contention_and_atomic_write
    refute DosOpenWatcomCI.pid_alive?(nil)
    refute DosOpenWatcomCI.pid_alive?(0)
    refute DosOpenWatcomCI.pid_alive?(-5)
    assert DosOpenWatcomCI.pid_alive?(Process.pid)

    dead_pid = Process.spawn("/bin/sh", "-c", "exit 0")
    Process.waitpid(dead_pid)
    refute DosOpenWatcomCI.pid_alive?(dead_pid)

    with_stub(Process, :kill, ->(_sig, _pid) { raise Errno::EPERM }) do
      assert DosOpenWatcomCI.pid_alive?(1)
    end

    Dir.mktmpdir("dos-lock-") do |dir|
      lock_path = File.join(dir, "sub", "build.lock")
      logs = []

      # Uncontended lock
      val = DosOpenWatcomCI.with_exclusive_file_lock(lock_path, label: "unit-lock", log_info: ->(m) { logs << m }) { 42 }
      assert_equal 42, val
      assert_empty logs

      # Contended lock held briefly by a child subprocess
      ready_file = File.join(dir, "holder_ready")
      holder_pid = Process.spawn(
        RbConfig.ruby,
        "-e",
        'f = File.open(ARGV[0], File::RDWR | File::CREAT, 0o644); f.flock(File::LOCK_EX); File.write(ARGV[1], "1"); sleep 0.25; f.close',
        lock_path,
        ready_file
      )
      sleep(0.02) until File.exist?(ready_file)
      res = DosOpenWatcomCI.with_exclusive_file_lock(lock_path, label: "contended-lock", log_info: ->(m) { logs << m }) { "acquired" }
      Process.waitpid(holder_pid)
      assert_equal "acquired", res
      assert_equal 1, logs.size
      assert_includes logs.first, "contended-lock"

      # Atomic write_file_if_changed!
      script_path = File.join(dir, "nested", "tool.sh")
      assert DosOpenWatcomCI.write_file_if_changed!(script_path, "#!/bin/sh\necho hi\n", mode: 0o755)
      assert File.executable?(script_path)
      refute DosOpenWatcomCI.write_file_if_changed!(script_path, "#!/bin/sh\necho hi\n", mode: 0o755)
      assert DosOpenWatcomCI.write_file_if_changed!(script_path, "#!/bin/sh\necho updated\n", mode: 0o755)
      assert_includes File.read(script_path), "updated"
    end
  end

  # Verifies `unix_socket_supported?`, `short_socket_root`, `port_available_to_bind?`, and TCP port lockfiles.
  def test_socket_and_port_reservation_guards
    with_temp_env("DOS_FORCE_TCP" => "1") do
      refute DosOpenWatcomCI.unix_socket_supported?
    end
    with_temp_env("DOS_FORCE_TCP" => nil) do
      refute DosOpenWatcomCI.unix_socket_supported?("x86_64-w64-mingw32")
      assert_equal(defined?(UNIXSocket) ? true : false, DosOpenWatcomCI.unix_socket_supported?("darwin24"))
    end

    Dir.mktmpdir("dos-sock-root-") do |dir|
      assert_equal dir, DosOpenWatcomCI.short_socket_root(dir)
      with_temp_env("DOS_SOCKET_ROOT" => dir) do
        assert_equal dir, DosOpenWatcomCI.short_socket_root
      end
      with_temp_env("DOS_SOCKET_ROOT" => nil) do
        assert_equal "/tmp", DosOpenWatcomCI.short_socket_root(nil, default_unix_tmp: "/tmp") if File.writable?("/tmp")
        assert_equal Dir.tmpdir, DosOpenWatcomCI.short_socket_root(nil, default_unix_tmp: "/nonexistent_cci_tmp_dir")
      end

      # Non-intrusive bind probe
      bound = TCPServer.new("127.0.0.1", 0)
      busy_port = bound.addr[1]
      begin
        refute DosOpenWatcomCI.port_available_to_bind?("127.0.0.1", busy_port)
        assert DosOpenWatcomCI.endpoint_reachable?("127.0.0.1", busy_port)
      ensure
        bound.close
      end
      assert DosOpenWatcomCI.port_available_to_bind?("127.0.0.1", busy_port)

      # Port reservation, live/dead PID detection, error handling, EEXIST retry, and release
      refute DosOpenWatcomCI.port_reserved_by_live_pid?(54_321, lock_dir: dir)
      File.write(DosOpenWatcomCI.port_lock_path(54_321, lock_dir: dir), "#{Process.pid}\n")
      assert DosOpenWatcomCI.port_reserved_by_live_pid?(54_321, lock_dir: dir)

      File.write(DosOpenWatcomCI.port_lock_path(54_322, lock_dir: dir), "99999999\n")
      refute DosOpenWatcomCI.port_reserved_by_live_pid?(54_322, lock_dir: dir)
      refute File.exist?(DosOpenWatcomCI.port_lock_path(54_322, lock_dir: dir))

      # Directory in place of lockfile triggers rescue StandardError => false
      FileUtils.mkdir_p(DosOpenWatcomCI.port_lock_path(54_323, lock_dir: dir))
      refute DosOpenWatcomCI.port_reserved_by_live_pid?(54_323, lock_dir: dir)
      FileUtils.rm_rf(DosOpenWatcomCI.port_lock_path(54_323, lock_dir: dir))

      p1 = DosOpenWatcomCI.reserve_ephemeral_tcp_port("127.0.0.1", lock_dir: dir)
      assert_operator p1, :>, 0
      assert DosOpenWatcomCI.port_reserved_by_live_pid?(p1, lock_dir: dir)
      assert DosOpenWatcomCI.release_reserved_tcp_port(p1, lock_dir: dir)
      refute DosOpenWatcomCI.port_reserved_by_live_pid?(p1, lock_dir: dir)
      refute DosOpenWatcomCI.release_reserved_tcp_port(nil, lock_dir: dir)

      # Simulate concurrent EEXIST race on first attempt, succeeding on second attempt
      calls = 0
      with_stub(DosOpenWatcomCI, :port_reserved_by_live_pid?, lambda { |cand, lock_dir: nil|
        calls += 1
        if calls == 1
          File.write(DosOpenWatcomCI.port_lock_path(cand, lock_dir: lock_dir), "#{Process.pid}\n")
        end
        false
      }) do
        p2 = DosOpenWatcomCI.reserve_ephemeral_tcp_port("127.0.0.1", lock_dir: dir, max_attempts: 4)
        assert_operator p2, :>, 0
      end

      # Exhaustion raises clearly
      err = assert_raises(RuntimeError) do
        DosOpenWatcomCI.reserve_ephemeral_tcp_port("127.0.0.1", lock_dir: dir, max_attempts: 0)
      end
      assert_includes err.message, "Unable to reserve"
    end
  end

  # Verifies `repo_scope_slug`, `short_repo_prefix`, `resolve_vagrant_vm_name`, `resolve_vagrant_dotfile_path`, and per-project serial/SSH ports.
  def test_per_repo_slugs_and_vagrant_scoping
    Dir.mktmpdir("dos-repos-") do |dir|
      repo_a = File.join(dir, "c-str-span")
      repo_b = File.join(dir, "c89stringutils")
      link_a = File.join(dir, "link-c-str-span")
      FileUtils.mkdir_p([repo_a, repo_b])
      File.symlink(repo_a, link_a)

      with_temp_env("C_CI_PROJECT_SLUG" => nil) do
        slug_a = DosOpenWatcomCI.repo_scope_slug(repo_a)
        slug_b = DosOpenWatcomCI.repo_scope_slug(repo_b)
        assert_match(/\Ac_str_span_[0-9a-f]{8}\z/, slug_a)
        refute_equal slug_a, slug_b
        assert_equal slug_a, DosOpenWatcomCI.repo_scope_slug(link_a)
        assert_match(/\Arepo_[0-9a-f]{8}\z/, DosOpenWatcomCI.repo_scope_slug("/"))
        assert_operator DosOpenWatcomCI.short_repo_prefix(repo_b).length, :<=, 16
        with_temp_env("C_CI_PROJECT_SLUG" => "tiny_12345678") do
          assert_equal "tiny_12345678", DosOpenWatcomCI.short_repo_prefix(nil)
        end

        with_temp_env("C_CI_PROJECT_SLUG" => "Custom-Override!Slug") do
          assert_equal "custom_override_slug", DosOpenWatcomCI.repo_scope_slug(nil)
        end

        with_temp_env("CMAKE_PROJECT_DIR" => repo_b) do
          assert_equal slug_b, DosOpenWatcomCI.repo_scope_slug(nil)
          assert_equal slug_b[-8, 8], DosOpenWatcomCI.cwd_hash_for_project(nil)
        end
        with_temp_env("CMAKE_PROJECT_DIR" => nil) do
          refute_empty DosOpenWatcomCI.repo_scope_slug(nil)
          assert_equal 8, DosOpenWatcomCI.cwd_hash_for_project(nil).length
        end

        # Default behavior: per-repo isolation is ON (`<slug>_<vm_name>` prefix ordering)
        with_temp_env("DOS_VAGRANT_REPO_SLUG" => nil, "DOS_VAGRANT_PER_REPO" => nil, "VAGRANT_DOTFILE_PATH" => nil) do
          assert DosOpenWatcomCI.per_repo_vagrant_isolation?
          assert_equal "#{slug_a}_msdos_40", DosOpenWatcomCI.resolve_vagrant_vm_name("msdos_40", project_dir: repo_a)
          dot_a = DosOpenWatcomCI.resolve_vagrant_dotfile_path(File.join(dir, "msdos"), project_dir: repo_a)
          dot_b = DosOpenWatcomCI.resolve_vagrant_dotfile_path(File.join(dir, "msdos"), project_dir: repo_b)
          refute_equal dot_a, dot_b
        end

        # Explicit opt-out: DOS_VAGRANT_PER_REPO=0 restores legacy shared VM names, .vagrant path, and legacy ports
        with_temp_env("DOS_VAGRANT_REPO_SLUG" => nil, "DOS_VAGRANT_PER_REPO" => "0", "VAGRANT_DOTFILE_PATH" => nil) do
          refute DosOpenWatcomCI.per_repo_vagrant_isolation?
          assert_equal "msdos_40", DosOpenWatcomCI.resolve_vagrant_vm_name("msdos_40", project_dir: repo_a)
          assert_equal File.join(repo_a, ".vagrant"), DosOpenWatcomCI.resolve_vagrant_dotfile_path(repo_a, project_dir: repo_a)
          assert_equal 2324, DosOpenWatcomCI.preferred_project_serial_port("4.0", project_dir: repo_a, default_port: 2324)
          assert_equal 52_324, DosOpenWatcomCI.preferred_project_ssh_port("4.0", project_dir: repo_a, default_port: 52_324)
        end

        with_temp_env("DOS_VAGRANT_REPO_SLUG" => "my-repo", "DOS_VAGRANT_PER_REPO" => nil) do
          assert_equal "my_repo_msdos_40", DosOpenWatcomCI.resolve_vagrant_vm_name("msdos_40", project_dir: repo_a)
        end

        # Deterministic OS sub-slot offsets and per-project port ranges (40000..47995 serial, 48000..55995 SSH)
        assert_equal 0, DosOpenWatcomCI.dos_os_port_offset("freedos")
        assert_equal 1, DosOpenWatcomCI.dos_os_port_offset("4.0")
        assert_equal 2, DosOpenWatcomCI.dos_os_port_offset("1.25")
        assert_equal 3, DosOpenWatcomCI.dos_os_port_offset("2.0")
        assert_equal 0, DosOpenWatcomCI.dos_os_port_offset("unknown")

        with_temp_env("DOS_VAGRANT_PER_REPO" => "1") do
          ser_a = DosOpenWatcomCI.preferred_project_serial_port("4.0", project_dir: repo_a)
          ssh_a = DosOpenWatcomCI.preferred_project_ssh_port("4.0", project_dir: repo_a)
          ser_b = DosOpenWatcomCI.preferred_project_serial_port("4.0", project_dir: repo_b)
          ssh_b = DosOpenWatcomCI.preferred_project_ssh_port("4.0", project_dir: repo_b)
          assert_includes 40_000..47_999, ser_a
          assert_includes 48_000..55_999, ssh_a
          refute_equal ser_a, ssh_a
          refute_equal ser_a, ser_b
          refute_equal ssh_a, ssh_b
        end

        custom_dot = File.join(dir, "custom_vag")
        lock_tmp   = File.join(dir, "port_locks")
        with_temp_env("VAGRANT_DOTFILE_PATH" => custom_dot, "DOS_SOCKET_ROOT" => lock_tmp) do
          assert_equal custom_dot, DosOpenWatcomCI.resolve_vagrant_dotfile_path(repo_a)
          chosen_ser = DosOpenWatcomCI.resolve_serial_port(
            repo_a,
            "127.0.0.1",
            default_port: 2324,
            env_var: "TEST_DOS_PORT_UNSET",
            state_filename: "p_ser_state",
            os_key: "4.0",
            project_dir: repo_a
          )
          chosen_ssh = DosOpenWatcomCI.resolve_qemu_ssh_port(
            repo_a,
            "127.0.0.1",
            default_port: 52_324,
            env_var: "TEST_DOS_SSH_UNSET",
            state_filename: "p_ssh_state",
            os_key: "4.0",
            project_dir: repo_a
          )
          assert_operator chosen_ser, :>=, 40_000
          assert_operator chosen_ssh, :>=, 48_000
          refute_equal chosen_ser, chosen_ssh
          assert_equal chosen_ser, DosOpenWatcomCI.resolve_serial_port(repo_a, "127.0.0.1", env_var: "TEST_DOS_PORT_UNSET", state_filename: "p_ser_state", project_dir: repo_a)
          assert_equal chosen_ssh, DosOpenWatcomCI.resolve_qemu_ssh_port(repo_a, "127.0.0.1", env_var: "TEST_DOS_SSH_UNSET", state_filename: "p_ssh_state", project_dir: repo_a)
          DosOpenWatcomCI.release_reserved_tcp_port(chosen_ser, lock_dir: lock_tmp)
          DosOpenWatcomCI.release_reserved_tcp_port(chosen_ssh, lock_dir: lock_tmp)
        end

        assert_equal File.join(dir, "builds", ".cci_bento_stage1.lock"), DosOpenWatcomCI.stage1_lock_path(dir)
      end
    end
  end

  # Verifies `with_communicator_retries`, `build_dos_communicator`, and `endpoint_reachable?`.
  def test_communicator_retries_and_builder
    tries = 0
    result = DosOpenWatcomCI.with_communicator_retries(max_attempts: 4, base_delay: 0.005) do
      tries += 1
      raise Errno::ECONNRESET if tries < 3

      "connected"
    end
    assert_equal "connected", result
    assert_equal 3, tries

    assert_raises(RuntimeError) do
      DosOpenWatcomCI.with_communicator_retries(max_attempts: 3, base_delay: 0.005) do
        raise "Non-transient fatal error"
      end
    end

    assert_raises(EOFError) do
      DosOpenWatcomCI.with_communicator_retries(max_attempts: 2, base_delay: 0.005) do
        raise EOFError, "Connection closed by MS-DOS serial/telnet bridge"
      end
    end

    Dir.mktmpdir("dos-ep-") do |dir|
      sock_file = File.join(dir, "s.sock")
      refute DosOpenWatcomCI.endpoint_reachable?("127.0.0.1", 2324, serial_socket: sock_file)
      File.write(sock_file, "")
      assert DosOpenWatcomCI.endpoint_reachable?("127.0.0.1", 2324, serial_socket: sock_file)

      DosOpenWatcomCI.load_bento_plugins!
      if defined?(Bento::VagrantMsdos::Communicator)
        c_ms_unix = DosOpenWatcomCI.build_dos_communicator(dos_flavor: :msdos, dos_version: "4.00", serial_socket: sock_file, boot_timeout: 12)
        assert_equal :unix_socket, c_ms_unix.msdos_config.transport
        assert_equal "4.0", c_ms_unix.msdos_config.dos_version

        c_ms_tcp = DosOpenWatcomCI.build_dos_communicator(dos_flavor: :msdos, dos_version: "2.0", serial_host: "127.0.0.1", serial_port: 2326)
        assert_equal :telnet, c_ms_tcp.msdos_config.transport
        assert_equal 2326, c_ms_tcp.msdos_config.port
      end

      if defined?(Bento::VagrantFreedos::Communicator)
        c_fd_unix = DosOpenWatcomCI.build_dos_communicator(dos_flavor: :freedos, serial_socket: sock_file, boot_timeout: 15)
        assert_equal :unix_socket, c_fd_unix.freedos_config.transport

        c_fd_tcp = DosOpenWatcomCI.build_dos_communicator(dos_flavor: :freedos, serial_host: "127.0.0.1", serial_port: 2323)
        assert_equal :telnet, c_fd_tcp.freedos_config.transport
      end
    end
  end

  # Verifies `spawn_parent_watchdog!` kills orphaned child processes on parent exit and `reap_stale_sessions!` cleans stale dirs.
  def test_watchdog_orphan_reaping_and_stale_session_cleanup
    assert_nil DosOpenWatcomCI.spawn_parent_watchdog!(owner_pid: 0, qemu_pid: 123)

    Dir.mktmpdir("dos-watchdog-") do |dir|
      # Case 1: Owner dies (even via SIGKILL) -> watchdog kills mock QEMU and deletes cleanup_paths
      marker_file = File.join(dir, "ephemeral_overlay.qcow2")
      File.write(marker_file, "overlay")
      mock_owner = Process.spawn("sleep", "30")
      mock_qemu  = Process.spawn("sleep", "30")

      wpid = DosOpenWatcomCI.spawn_parent_watchdog!(
        owner_pid: mock_owner,
        qemu_pid: mock_qemu,
        cleanup_paths: [marker_file],
        poll_interval: 0.05
      )
      refute_nil wpid

      Process.kill("KILL", mock_owner)
      Process.waitpid(mock_owner)

      deadline = Time.now + 15.0
      sleep(0.05) while (DosOpenWatcomCI.pid_alive?(mock_qemu) || File.exist?(marker_file)) && Time.now < deadline
      begin
        Process.waitpid(mock_qemu, Process::WNOHANG)
      rescue Errno::ECHILD
        nil
      end

      refute DosOpenWatcomCI.pid_alive?(mock_qemu)
      refute File.exist?(marker_file)

      # Case 2: QEMU exits normally while owner is still alive -> watchdog exits cleanly
      short_qemu = Process.spawn("/bin/sh", "-c", "exit 0")
      Process.waitpid(short_qemu)
      wpid2 = DosOpenWatcomCI.spawn_parent_watchdog!(
        owner_pid: Process.pid,
        qemu_pid: short_qemu,
        cleanup_paths: [],
        poll_interval: 0.05
      )
      refute_nil wpid2

      # Case 3: reap_stale_sessions! reaps dead owner session, keeps live owner session, handles corrupt JSON & dir lock
      dead_sdir = File.join(dir, "cci_dos_vm_dead")
      live_sdir = File.join(dir, "cci_dos_vm_live")
      bad_sdir  = File.join(dir, "cci_dos_vm_bad")
      FileUtils.mkdir_p([dead_sdir, live_sdir, bad_sdir])

      orphan_proc = Process.spawn("sleep", "30")
      orphan_pidf = File.join(dead_sdir, "q.pid")
      File.write(orphan_pidf, "#{orphan_proc}\n")
      File.write(
        File.join(dead_sdir, "session_meta.json"),
        JSON.generate({ "owner_pid" => 99_999_999, "pid_file" => orphan_pidf })
      )
      File.write(
        File.join(live_sdir, "session_meta.json"),
        JSON.generate({ "owner_pid" => Process.pid, "pid_file" => File.join(live_sdir, "live.pid") })
      )
      File.write(File.join(bad_sdir, "session_meta.json"), "{broken_json")

      File.write(File.join(dir, "cci_dos_port_41111.lock"), "99999999\n")
      FileUtils.mkdir_p(File.join(dir, "cci_dos_port_41112.lock"))

      reaped = DosOpenWatcomCI.reap_stale_sessions!(dir)
      begin
        Process.waitpid(orphan_proc, Process::WNOHANG)
      rescue Errno::ECHILD
        nil
      end

      assert_equal 1, reaped
      refute File.exist?(dead_sdir)
      refute File.exist?(bad_sdir)
      assert File.exist?(live_sdir)
      refute File.exist?(File.join(dir, "cci_dos_port_41111.lock"))
    end
  end

  # Verifies `resolve_cmake_generator`, `resolve_project_build_layout`, and `ensure_incremental_build_dir!`.
  def test_generator_build_layout_and_incremental_cache_scrubbing
    Dir.mktmpdir("dos-layout-") do |dir|
      fake_bin = File.join(dir, "bin")
      FileUtils.mkdir_p(fake_bin)
      ninja_bin = File.join(fake_bin, "ninja")
      File.write(ninja_bin, "#!/bin/sh\nexit 0\n")
      FileUtils.chmod(0o755, ninja_bin)

      with_temp_env("DOS_CMAKE_GENERATOR" => "CustomGen") do
        assert_equal "CustomGen", DosOpenWatcomCI.resolve_cmake_generator(fake_bin)
      end
      with_temp_env("DOS_CMAKE_GENERATOR" => nil) do
        assert_equal "Ninja", DosOpenWatcomCI.resolve_cmake_generator(fake_bin)
        assert_equal "Watcom WMake", DosOpenWatcomCI.resolve_cmake_generator(File.join(dir, "empty_bin"))
      end

      proj = File.join(dir, "my_proj")
      FileUtils.mkdir_p(proj)

      with_temp_env("DOS_WORK_DIR" => File.join(dir, "custom_work")) do
        bdir, tdir = DosOpenWatcomCI.resolve_project_build_layout(proj, "I86")
        assert_includes bdir, "custom_work"
        assert_includes tdir, "toolchain"
      end

      with_temp_env("DOS_WORK_DIR" => nil) do
        bdir, tdir = DosOpenWatcomCI.resolve_project_build_layout(proj, "I386")
        assert_equal File.join(proj, "build_msdos_i386"), bdir
        assert_equal File.join(bdir, ".dos_toolchain"), tdir

        # Read-only / missing dir fallback to Dir.tmpdir
        missing_proj = File.join(dir, "nonexistent_ro_proj")
        ro_bdir, _ro_tdir = DosOpenWatcomCI.resolve_project_build_layout(missing_proj, "I86")
        assert_includes ro_bdir, "cci_dos_builds"
      end

      # Dangling symlink + valid cache preservation + stale cache scrubbing + DOS_CLEAN_BUILD=1
      ext_target = File.join(dir, "ext_vol", "proj__build_msdos_i86")
      sym_build  = File.join(proj, "build_msdos_i86")
      File.symlink(ext_target, sym_build)
      tc_path = File.join(sym_build, ".dos_toolchain", "dos_openwatcom_toolchain.cmake")

      with_temp_env("DOS_CLEAN_BUILD" => nil) do
        real_bld = DosOpenWatcomCI.ensure_incremental_build_dir!(
          sym_build,
          project_dir: proj,
          generator: "Ninja",
          toolchain_file: tc_path
        )
        assert File.directory?(ext_target)
        assert_equal File.realpath(ext_target), real_bld

        # Valid CMakeCache.txt is kept
        FileUtils.mkdir_p([File.join(real_bld, "CMakeFiles"), File.join(real_bld, "_deps"), File.dirname(tc_path)])
        File.write(tc_path, "# toolchain\n")
        cache_txt = File.join(sym_build, "CMakeCache.txt")
        File.write(
          cache_txt,
          "CMAKE_HOME_DIRECTORY:INTERNAL=#{File.realpath(proj)}\n" \
          "CMAKE_CACHEFILE_DIR:INTERNAL=#{real_bld}\n" \
          "CMAKE_GENERATOR:INTERNAL=Ninja\n" \
          "CMAKE_TOOLCHAIN_FILE:FILEPATH=#{File.realpath(tc_path)}\n"
        )
        DosOpenWatcomCI.ensure_incremental_build_dir!(sym_build, project_dir: proj, generator: "Ninja", toolchain_file: tc_path)
        assert File.file?(cache_txt)

        # Stale generator / paths scrub CMakeCache.txt while preserving _deps
        File.write(
          cache_txt,
          "CMAKE_HOME_DIRECTORY:INTERNAL=/old/src\n" \
          "CMAKE_CACHEFILE_DIR:INTERNAL=/old/bld\n" \
          "CMAKE_GENERATOR:INTERNAL=Watcom WMake\n" \
          "CMAKE_TOOLCHAIN_FILE:FILEPATH=/old/tc.cmake\n"
        )
        DosOpenWatcomCI.ensure_incremental_build_dir!(sym_build, project_dir: proj, generator: "Ninja", toolchain_file: tc_path)
        refute File.exist?(cache_txt)
        assert File.directory?(File.join(real_bld, "_deps"))
      end

      with_temp_env("DOS_CLEAN_BUILD" => "1") do
        File.write(File.join(ext_target, "stale.obj"), "x")
        File.write(File.join(ext_target, ".cci_build.lock"), "")
        DosOpenWatcomCI.ensure_incremental_build_dir!(sym_build, project_dir: proj, generator: "Ninja", toolchain_file: tc_path)
        refute File.exist?(File.join(ext_target, "stale.obj"))
        assert File.exist?(File.join(ext_target, ".cci_build.lock"))
      end

      # Regular non-symlink directory branch
      reg_bld = File.join(proj, "regular_bld")
      assert File.directory?(DosOpenWatcomCI.ensure_incremental_build_dir!(reg_bld, project_dir: proj, generator: "Ninja", toolchain_file: tc_path))
    end
  end

  # Verifies `cached_upload_dos_binary!` deduplicates identical binaries and evicts prior root binaries on MS-DOS 1.25.
  def test_cached_upload_dos_binary_deduplication_and_dos125_eviction
    Dir.mktmpdir("dos-upcache-") do |dir|
      exe_a = File.join(dir, "t_alpha.exe")
      exe_b = File.join(dir, "t_beta.exe")
      File.binwrite(exe_a, "MZ_ALPHA")
      File.binwrite(exe_b, "MZ_BETA")

      comm = FakeDosCommunicator.new
      assert DosOpenWatcomCI.cached_upload_dos_binary!(comm, exe_a, "C:\\TEMP\\T_ALPHA.EXE", cache_file: nil)
      assert_equal 1, comm.uploads.size

      fresh_cfile = File.join(dir, "fresh_upload_cache.json")
      assert DosOpenWatcomCI.cached_upload_dos_binary!(comm, exe_a, "C:\\TEMP\\T_ALPHA.EXE", cache_file: fresh_cfile)
      assert_equal 2, comm.uploads.size

      cfile = File.join(dir, "upload_cache.json")
      File.write(cfile, "{corrupt")
      assert DosOpenWatcomCI.cached_upload_dos_binary!(comm, exe_a, "C:\\T_ALPHA.EXE", cache_file: cfile, delete_previous_root_exe: true)
      assert_equal 3, comm.uploads.size

      # Second call with identical binary is a cache hit (no upload)
      refute DosOpenWatcomCI.cached_upload_dos_binary!(comm, exe_a, "C:\\T_ALPHA.EXE", cache_file: cfile, delete_previous_root_exe: true)
      assert_equal 3, comm.uploads.size

      # Switching to exe_b on MS-DOS 1.25 deletes T_ALPHA.EXE before uploading T_BETA.EXE
      assert DosOpenWatcomCI.cached_upload_dos_binary!(comm, exe_b, "C:\\T_BETA.EXE", cache_file: cfile, delete_previous_root_exe: true)
      assert_equal 4, comm.uploads.size
      assert_includes comm.commands, "DEL T_ALPHA.EXE"
    end
  end

  # Verifies `build_watcom_host_env`, `compile_dos_project!`, `compile_dos_archs!`, `execute_ctest_on_dos_vm!`, and `run_dos_matrix!`.
  def test_compile_execute_and_matrix_orchestration_with_stubs
    with_temp_env(
      "DOS_DISABLE_ENV_INHERITANCE" => "true",
      "DOS_EXTRA_ENV_JSON"          => JSON.generate({ "CUSTOM_KEY" => "hello", "PATH" => "/ignored", "NIL_KEY" => nil })
    ) do
      env_vars, sys_opts = DosOpenWatcomCI.build_watcom_host_env(
        watcom_root: "/opt/watcom",
        bin_path: "/opt/watcom/binl64",
        target_arch: "I86",
        bento_lib: "/opt/bento/lib"
      )
      assert_equal "hello", env_vars["CUSTOM_KEY"]
      assert_nil env_vars["NIL_KEY"]
      refute_equal "/ignored", env_vars["PATH"]
      assert_equal({ unsetenv_others: true }, sys_opts)
    end

    assert_raises(RuntimeError) do
      DosOpenWatcomCI.compile_dos_project!(project_dir: ".", target_arch: "ARM64")
    end

    assert_equal 4, DosOpenWatcomCI.normalize_matrix_os_targets("all").size
    assert_equal 3, DosOpenWatcomCI.normalize_matrix_os_targets("msdos").size
    assert_raises(RuntimeError) { DosOpenWatcomCI.normalize_matrix_os_targets("drdos-6.0") }

    Dir.mktmpdir("dos-orch-") do |dir|
      ow_dir = File.join(dir, "watcom")
      FileUtils.mkdir_p([File.join(ow_dir, "binl64"), File.join(ow_dir, "h")])
      File.write(File.join(ow_dir, "binl64", "wcl"), "")
      File.write(File.join(ow_dir, "binl64", "wcl386"), "")

      sys_calls = []
      sys_envs  = []
      sys_stub = lambda do |*args, **kwargs|
        _ = kwargs
        has_env = args.first.is_a?(Hash)
        sys_envs << args.first if has_env
        cmd_idx = has_env ? 1 : 0
        exe     = args[cmd_idx]
        rest    = args[(cmd_idx + 1)..-1]
        sys_calls << [exe, *rest]
        if exe == "cmake" && rest.include?("-B")
          bdir = rest[rest.index("-B") + 1]
          FileUtils.mkdir_p(bdir)
          File.write(File.join(bdir, "CMakeCache.txt"), "CMAKE_GENERATOR:INTERNAL=Ninja\n")
          File.write(File.join(bdir, "build.ninja"), "# ninja\n")
        end
        true
      end

      with_temp_env("DOS_WORK_DIR" => File.join(dir, "work"), "WATCOM" => ow_dir) do
        with_stub(DosOpenWatcomCI, :load_bento_plugins!, "/mock/bento/lib") do
          with_stub(DosOpenWatcomCI, :ensure_host_openwatcom!, ow_dir) do
            with_stub(DosOpenWatcomCI, :resolve_cmake_generator, "Ninja") do
              with_stub(DosOpenWatcomCI, :system, sys_stub) do
                # First compile (nil project_dir generates sample project) configures + builds
                comp1 = DosOpenWatcomCI.compile_dos_project!(project_dir: nil, target_arch: "I86", log_info: ->(_m) {})
                assert File.file?(File.join(comp1[:build_dir], "build.ninja"))
                cfg_count_1 = sys_calls.count { |c| c[0] == "cmake" && c.include?("-S") }
                assert_equal 1, cfg_count_1

                # Second compile with identical signature skips redundant cmake configure
                proj = comp1[:project_dir]
                DosOpenWatcomCI.compile_dos_project!(project_dir: proj, target_arch: "I86", log_info: ->(_m) {})
                cfg_count_2 = sys_calls.count { |c| c[0] == "cmake" && c.include?("-S") }
                assert_equal 1, cfg_count_2

                # Serial and parallel compile_dos_archs!
                serial_map = DosOpenWatcomCI.compile_dos_archs!(project_dir: proj, arch_list: %w[I86], parallel: false, log_info: ->(_m) {})
                assert_includes serial_map.keys, "I86"

                par_map = DosOpenWatcomCI.compile_dos_archs!(project_dir: proj, arch_list: %w[I86 I386], parallel: true, log_info: ->(_m) {})
                assert_equal %w[I386 I86], par_map.keys.sort

                # execute_ctest_on_dos_vm! with machine socket close and capture_log_path
                fake_sock_comm = Object.new
                closed_flag = false
                fake_sock_comm.define_singleton_method(:close_socket) { closed_flag = true }
                fake_machine = Struct.new(:communicate).new(fake_sock_comm)
                cap_log = File.join(dir, "ctest_cap.log")

                with_stub(DosOpenWatcomCI, :provision_dos_guest!, "MS-DOS Version 4.00") do
                  assert DosOpenWatcomCI.execute_ctest_on_dos_vm!(
                    compiled: par_map["I86"],
                    dos_flavor: :msdos,
                    dos_version: "4.0",
                    serial_port: 0,
                    serial_socket: "/tmp/fake.sock",
                    upload_cache_file: File.join(dir, "up.json"),
                    machine: fake_machine,
                    provision_guest: true,
                    capture_log_path: cap_log,
                    log_info: ->(_m) {}
                  )
                end
                assert closed_flag
                unix_ctest_env = sys_envs.last
                assert_nil unix_ctest_env["DOS_SERIAL_PORT"]
                assert_nil unix_ctest_env["MSDOS_SERIAL_PORT"]
                assert_nil unix_ctest_env["FREEDOS_SERIAL_PORT"]
                assert_equal "/tmp/fake.sock", unix_ctest_env["DOS_SERIAL_SOCKET"]
                assert_equal "/tmp/fake.sock", unix_ctest_env["MSDOS_SERIAL_SOCKET"]
                assert_equal "/tmp/fake.sock", unix_ctest_env["FREEDOS_SERIAL_SOCKET"]

                # TCP mode (positive serial_port, nil serial_socket) exports port strings and nil sockets
                assert DosOpenWatcomCI.execute_ctest_on_dos_vm!(
                  compiled: par_map["I86"],
                  dos_flavor: :msdos,
                  dos_version: "4.0",
                  serial_port: 41_234,
                  serial_socket: nil,
                  provision_guest: false,
                  log_info: ->(_m) {}
                )
                tcp_ctest_env = sys_envs.last
                assert_equal "41234", tcp_ctest_env["DOS_SERIAL_PORT"]
                assert_equal "41234", tcp_ctest_env["MSDOS_SERIAL_PORT"]
                assert_equal "41234", tcp_ctest_env["FREEDOS_SERIAL_PORT"]
                assert_nil tcp_ctest_env["DOS_SERIAL_SOCKET"]
                assert_nil tcp_ctest_env["MSDOS_SERIAL_SOCKET"]
                assert_nil tcp_ctest_env["FREEDOS_SERIAL_SOCKET"]

                # resolve_serial_port & resolve_qemu_ssh_port ignore "0" env values
                with_temp_env("MSDOS_SERIAL_PORT" => "0", "MSDOS_QEMU_SSH_PORT" => "0", "VAGRANT_DOTFILE_PATH" => File.join(dir, "vdot")) do
                  rp = DosOpenWatcomCI.resolve_serial_port(dir, "127.0.0.1", env_var: "MSDOS_SERIAL_PORT", state_filename: "ms_p")
                  sp = DosOpenWatcomCI.resolve_qemu_ssh_port(dir, "127.0.0.1", env_var: "MSDOS_QEMU_SSH_PORT", state_filename: "ms_sp")
                  assert_operator rp, :>, 0
                  assert_operator sp, :>, 0
                  DosOpenWatcomCI.release_reserved_tcp_port(rp)
                  DosOpenWatcomCI.release_reserved_tcp_port(sp)
                end
                with_temp_env("MSDOS_SERIAL_PORT" => "42324", "MSDOS_QEMU_SSH_PORT" => "52324") do
                  assert_equal 42_324, DosOpenWatcomCI.resolve_serial_port(dir, "127.0.0.1", env_var: "MSDOS_SERIAL_PORT")
                  assert_equal 52_324, DosOpenWatcomCI.resolve_qemu_ssh_port(dir, "127.0.0.1", env_var: "MSDOS_QEMU_SSH_PORT")
                end

                # Full run_dos_matrix! in standalone parallel mode
                fake_session = {
                  pid_file: File.join(dir, "fake.pid"),
                  serial_host: "127.0.0.1",
                  serial_port: 0,
                  serial_socket: "/tmp/fake.sock",
                  socket_dir: File.join(dir, "fake_sdir"),
                  upload_cache_file: File.join(dir, "up.json"),
                  reserved_port: nil,
                  overlay_disk: nil,
                  sync_disk: nil
                }
                sum_file = File.join(dir, "summary.txt")

                with_stub(DosOpenWatcomCI, :ensure_bento_dos_image!, "/mock/msdos.qcow2") do
                  with_stub(DosOpenWatcomCI, :boot_headless_qemu_vm!, fake_session) do
                    with_stub(DosOpenWatcomCI, :stop_headless_qemu_vm!, true) do
                      with_stub(DosOpenWatcomCI, :provision_dos_guest!, "MS-DOS Version 4.00") do
                        ok = DosOpenWatcomCI.run_dos_matrix!(
                          os_targets: "msdos-4.0,msdos-2.0",
                          project_dirs: [proj],
                          arch_list: "I86,I386",
                          run_mode: "standalone",
                          parallel_vms: true,
                          summary_file: sum_file
                        )
                        assert ok
                        assert_equal 4, File.read(sum_file).lines.size
                      end
                    end
                  end
                end

                # Full run_dos_matrix! in vagrant mode (when endpoint is initially offline -> runs vagrant up)
                with_stub(DosOpenWatcomCI, :endpoint_reachable?, false) do
                  with_stub(DosOpenWatcomCI, :provision_dos_guest!, "FreeDOS 1.3") do
                    ok_vag = DosOpenWatcomCI.run_dos_matrix!(
                      os_targets: "freedos",
                      project_dirs: [proj],
                      arch_list: "I86",
                      run_mode: "vagrant",
                      parallel_vms: false
                    )
                    assert ok_vag
                  end
                end
              end

              # Failure branch in run_dos_matrix! when CTest returns false
              fail_sys = ->(*_a, **_kw) { false }
              with_stub(DosOpenWatcomCI, :ensure_bento_dos_image!, "/mock/msdos.qcow2") do
                with_stub(DosOpenWatcomCI, :boot_headless_qemu_vm!, { pid_file: File.join(dir, "f.pid"), serial_host: "127.0.0.1", serial_port: 2324 }) do
                  with_stub(DosOpenWatcomCI, :stop_headless_qemu_vm!, true) do
                    with_stub(DosOpenWatcomCI, :provision_dos_guest!, "MS-DOS 4.0") do
                      with_stub(DosOpenWatcomCI, :compile_dos_archs!, { "I86" => { target_arch: "I86", build_dir: dir, env_vars: {}, sys_opts: {}, watcom_root: ow_dir } }) do
                        with_stub(DosOpenWatcomCI, :system, fail_sys) do
                          refute DosOpenWatcomCI.run_dos_matrix!(
                            os_targets: "msdos-4.0",
                            project_dirs: [dir],
                            arch_list: "I86",
                            run_mode: "standalone",
                            parallel_vms: false
                          )
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
