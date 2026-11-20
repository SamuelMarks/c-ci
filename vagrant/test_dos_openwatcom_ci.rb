# frozen_string_literal: true

# @file test_dos_openwatcom_ci.rb
# @brief Minitest unit test suite for `DosOpenWatcomCI` cross-platform DOS CI helpers.

require "minitest/autorun"
require "tmpdir"
require_relative "dos_openwatcom_ci"

# Unit tests covering `DosOpenWatcomCI` CMake argument construction, OpenWatcom
# path resolution, DOS/32A legacy MS-DOS binary patching, CRLF normalization,
# and unprivileged MBR+FAT16 image creation and `mtools` round-tripping.
class TestDosOpenWatcomCI < Minitest::Test
  # Verifies `resolve_watcom_root` honors `WATCOM` and `DOS_WATCOM_ROOT` overrides.
  def test_resolve_watcom_root_precedence
    orig_watcom = ENV["WATCOM"]
    orig_dos_ow = ENV["DOS_WATCOM_ROOT"]
    begin
      ENV["WATCOM"] = "/custom/watcom"
      ENV["DOS_WATCOM_ROOT"] = "/cache/watcom"
      assert_equal "/custom/watcom", DosOpenWatcomCI.resolve_watcom_root("/tmp")

      ENV.delete("WATCOM")
      assert_equal "/cache/watcom", DosOpenWatcomCI.resolve_watcom_root("/tmp")
    ensure
      ENV["WATCOM"] = orig_watcom
      ENV["DOS_WATCOM_ROOT"] = orig_dos_ow
    end
  end

  # Verifies `build_cmake_configure_args` emits `_BUILD_TESTING=ON` and DOS-specific flags.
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

    assert_includes args, "-DCMAKE_BUILD_TYPE=Release"
    assert_includes args, "-DC_STR_SPAN_BUILD_TESTING=ON"
    assert_includes args, "-DC_STR_SPAN_TESTING=ON"
    assert_includes args, "-Dc_str_span_testing=ON".sub("_testing", "_TESTING")
    assert_includes args, "-DFOO=1"
    assert_includes args, "-DBAR=two"
    assert_includes args, "-DMSDOS_EXTRA=ON"

    no_auto = DosOpenWatcomCI.build_cmake_configure_args(
      project_dir: "/workspace/c-str-span",
      build_dir: "/tmp/build_dos",
      toolchain_file: "/tmp/dos_toolchain.cmake",
      auto_test_flag: false
    )
    refute_includes no_auto, "-DC_STR_SPAN_BUILD_TESTING=ON"
  end

  # Verifies `darwin_hdiutil_available?` respects `DOS_FORCE_MTOOLS=1`.
  def test_darwin_hdiutil_force_mtools_override
    orig = ENV["DOS_FORCE_MTOOLS"]
    begin
      ENV["DOS_FORCE_MTOOLS"] = "1"
      refute DosOpenWatcomCI.darwin_hdiutil_available?
    ensure
      ENV["DOS_FORCE_MTOOLS"] = orig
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

  # Verifies `generate_sample_cmake_project!` creates a complete CMake + CTest C89 project.
  def test_generate_sample_cmake_project
    Dir.mktmpdir("dos-sample-") do |dir|
      DosOpenWatcomCI.generate_sample_cmake_project!(dir)
      assert File.file?(File.join(dir, "CMakeLists.txt"))
      assert File.file?(File.join(dir, "src", "dosmath.c"))
      assert File.file?(File.join(dir, "tests", "test_add.c"))
      assert File.file?(File.join(dir, "tests", "test_mul.c"))
    end
  end

  # Verifies `write_cmake_toolchain_and_emulator!` generates valid Ruby scripts and CMake toolchains.
  def test_write_cmake_toolchain_and_emulator_syntax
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
        tc_content = File.read(tc_file)
        refute_includes tc_content, "system dos4g"
      end
    end
  end
end
