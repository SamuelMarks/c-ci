"""Multi-project pre-commit isolation, cross-language parity, and 100% coverage test suite.

Verifies:
- Deterministic ``<project_name[:24]>_<8char_sha256>`` slug and 20-port block
  parity across Python (``precommit_matrix.py``), Ruby (``DosOpenWatcomCI``), and
  POSIX shell (``build_msvc_wine.sh`` and ``build_msvc2005_wine.sh``), including
  distinct git worktrees sharing identical folder names and symlinked directories.
- Per-project Copy-on-Write ``WINEPREFIX`` bootstrap, registry initialization,
  and ``wineserver`` isolation across concurrent projects.
- Cross-process advisory ``project_lock`` serialization (both POSIX ``fcntl`` and
  Windows ``msvcrt`` locking branches).
- Full branch and line coverage of ``precommit_matrix.py`` jobs (``cppcheck``,
  ``build``, ``test``, ``valgrind``, ``shields``) and ``replicate_gh_matrix.py``
  Docker ``--name <slug>_<job>_<pid>`` and isolated Wine execution.
"""

from __future__ import annotations

import os
import runpy
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest import mock

import pytest

import precommit_matrix
import replicate_gh_matrix

REPO_ROOT = Path(__file__).resolve().parent


def _parse_kv_output(stdout_text: str) -> dict[str, str]:
    """Parse ``KEY=VALUE`` lines printed by ``--print-isolation`` shell commands.

    Args:
        stdout_text (str): Raw multi-line standard output string.

    Returns:
        dict[str, str]: Parsed dictionary mapping keys to values.
    """
    parsed: dict[str, str] = {}
    for line in stdout_text.splitlines():
        if "=" in line:
            key, val = line.split("=", 1)
            parsed[key.strip()] = val.strip()
    return parsed


def test_cross_language_slug_and_port_parity() -> None:
    """Verify Python, Ruby, and POSIX shell compute identical slugs and port blocks."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        wt_a = root / "worktree_a" / "c-rest-framework"
        wt_b = root / "worktree_b" / "c-rest-framework"
        long_dir = root / "My--Super.Long.Project.Name.Exceeding24Chars!"
        link_a = root / "symlink_to_a"
        wt_a.mkdir(parents=True)
        wt_b.mkdir(parents=True)
        long_dir.mkdir(parents=True)
        link_a.symlink_to(wt_a)

        clean_env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith("C_CI_") and k != "WINEPREFIX"
        }

        slugs_seen = set()
        for target in (wt_a, wt_b, long_dir, link_a):
            py_name, py_hash, py_slug = precommit_matrix.compute_project_slug(
                str(target), environ=clean_env
            )
            py_port = precommit_matrix.compute_project_port_base(
                py_hash, environ=clean_env
            )

            rb_res = subprocess.run(
                [
                    "ruby",
                    f"-r{REPO_ROOT / 'vagrant' / 'dos_openwatcom_ci'}",
                    "-e",
                    "puts DosOpenWatcomCI.repo_scope_slug(ARGV[0])",
                    str(target),
                ],
                env=clean_env,
                capture_output=True,
                text=True,
                check=True,
            )
            assert rb_res.stdout.strip() == py_slug

            for sh_script in ("build_msvc_wine.sh", "build_msvc2005_wine.sh"):
                sh_res = subprocess.run(
                    ["sh", str(REPO_ROOT / sh_script), "--print-isolation"],
                    cwd=str(target),
                    env=clean_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                kv = _parse_kv_output(sh_res.stdout)
                assert kv["C_CI_PROJECT_NAME"] == py_name
                assert kv["C_CI_CWD_HASH"] == py_hash
                assert kv["C_CI_PROJECT_SLUG"] == py_slug
                assert int(kv["C_CI_PORT_BASE"]) == py_port
                assert kv["WINEPREFIX"].endswith(f"/{py_slug}")

            if target != link_a:
                slugs_seen.add(py_slug)

        # Two worktrees with identical folder basename 'c-rest-framework' MUST NOT collide
        assert len(slugs_seen) == 3
        _, _, slug_a = precommit_matrix.compute_project_slug(
            str(wt_a), environ=clean_env
        )
        _, _, slug_link = precommit_matrix.compute_project_slug(
            str(link_a), environ=clean_env
        )
        assert slug_a == slug_link


def test_env_slug_port_wineprefix_and_tmpdir_variants() -> None:
    """Verify all configuration overrides in slug, port, Wine prefix, and tmpdir helpers."""
    fake_env = {
        "GIT_DIR": "/fake/.git",
        "GIT_WORK_TREE": "/fake",
        "GIT_INDEX_FILE": "/fake/index",
        "KEEP_ME": "1",
    }
    precommit_matrix.strip_git_hook_env(fake_env)
    assert "GIT_DIR" not in fake_env
    assert "GIT_WORK_TREE" not in fake_env
    assert "GIT_INDEX_FILE" not in fake_env
    assert fake_env["KEEP_ME"] == "1"

    assert precommit_matrix.sanitize_identifier("---!!!---", fallback="repo") == "repo"

    # Explicit C_CI_PROJECT_SLUG (valid and degenerate punctuation-only)
    _, _, over_slug = precommit_matrix.compute_project_slug(
        "/nonexistent/c-orm",
        environ={"C_CI_PROJECT_SLUG": "Custom-Slug!99"},
    )
    assert over_slug == "custom_slug_99"

    _, h_fb, fb_slug = precommit_matrix.compute_project_slug(
        "/nonexistent/c-orm",
        environ={"C_CI_PROJECT_SLUG": "___"},
    )
    assert fb_slug == f"c_orm_{h_fb}"

    # Explicit C_CI_PORT_BASE override
    assert (
        precommit_matrix.compute_project_port_base(
            "deadbeef", environ={"C_CI_PORT_BASE": "31234"}
        )
        == 31234
    )

    # WINEPREFIX resolution modes
    legacy_wp = os.path.abspath(os.path.expanduser("~/.wine_cdd_c"))
    assert (
        precommit_matrix.resolve_project_wineprefix(
            "proj_12345678", environ={"C_CI_SHARED_WINEPREFIX": "1"}
        )
        == legacy_wp
    )
    assert precommit_matrix.resolve_project_wineprefix(
        "proj_12345678",
        environ={"C_CI_SHARED_WINEPREFIX": "1", "WINEPREFIX": "/tmp/shared_custom"},
    ) == os.path.abspath("/tmp/shared_custom")

    # Legacy ~/.wine_cdd_c is automatically upgraded to isolated prefix unless shared=1
    upgraded = precommit_matrix.resolve_project_wineprefix(
        "proj_12345678",
        environ={"WINEPREFIX": "~/.wine_cdd_c", "XDG_CACHE_HOME": "/tmp/xdg_cache"},
    )
    assert upgraded == os.path.join(
        os.path.abspath("/tmp/xdg_cache"), "c-ci", "wine", "proj_12345678"
    )

    # Custom explicit WINEPREFIX is honored
    assert precommit_matrix.resolve_project_wineprefix(
        "proj_12345678", environ={"WINEPREFIX": "/tmp/my_explicit_prefix"}
    ) == os.path.abspath("/tmp/my_explicit_prefix")

    # C_CI_WINEPREFIX_ROOT override
    assert precommit_matrix.resolve_project_wineprefix(
        "proj_12345678", environ={"C_CI_WINEPREFIX_ROOT": "/tmp/wp_root"}
    ) == os.path.join(os.path.abspath("/tmp/wp_root"), "proj_12345678")

    with tempfile.TemporaryDirectory() as tmp:
        # C_CI_TMP_ROOT override
        t1 = precommit_matrix.resolve_project_tmpdir(
            "proj_12345678", environ={"C_CI_TMP_ROOT": tmp}
        )
        assert t1 == os.path.join(os.path.abspath(tmp), "c-ci-tmp", "proj_12345678")
        assert os.path.isdir(t1)

        # Simulated Windows / non-/tmp path + anti-recursive nesting guard
        nested_input = os.path.join(tmp, "c-ci-tmp", "outer_slug")
        with (
            mock.patch("os.name", "nt"),
            mock.patch("tempfile.gettempdir", return_value=nested_input),
        ):
            t2 = precommit_matrix.resolve_project_tmpdir("inner_slug", environ={})
            assert t2 == os.path.join(tmp, "c-ci-tmp", "inner_slug")

        with (
            mock.patch("os.name", "nt"),
            mock.patch("tempfile.gettempdir", return_value=tmp),
        ):
            t3 = precommit_matrix.resolve_project_tmpdir("plain_slug", environ={})
            assert t3 == os.path.join(tmp, "c-ci-tmp", "plain_slug")

        # prepare_isolated_env with C_CI_ISOLATE_TMP=0 vs default 1
        env_no_tmp = precommit_matrix.prepare_isolated_env(
            tmp, base_env={"C_CI_ISOLATE_TMP": "0"}
        )
        assert "C_CI_TMPDIR" not in env_no_tmp
        assert "C_CI_PROJECT_SLUG" in env_no_tmp
        assert "C_CI_PORT_BASE" in env_no_tmp


def test_wine_cow_bootstrap_across_concurrent_projects() -> None:
    """Verify `build_msvc_wine.sh` and `build_msvc2005_wine.sh` isolate CoW Wine prefixes."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        seed = root / "seed_wine"
        (seed / "drive_c").mkdir(parents=True)
        (seed / "drive_c" / "marker.txt").write_text("seed_ok", encoding="utf-8")
        (seed / "system.reg").write_text("WINE REGISTRY Version 2\n", encoding="utf-8")
        (seed / "user.reg").write_text("WINE REGISTRY Version 2\n", encoding="utf-8")
        (seed / "dosdevices").mkdir()
        (seed / "dosdevices" / "z:").symlink_to("/")

        fake_bin = root / "fake_bin"
        fake_bin.mkdir()
        wine_log = root / "wine_calls.log"
        for tool_name in ("wineserver", "wine"):
            tool_path = fake_bin / tool_name
            tool_path.write_text(
                f'#!/bin/sh\nprintf "%s|%s|%s\\n" "{tool_name}" "$WINEPREFIX" "$*" >> "{wine_log}"\nexit 0\n',
                encoding="utf-8",
            )
            tool_path.chmod(0o755)

        wp_root = root / "wine_cache"
        repo_1 = root / "c-orm"
        repo_2 = root / "c-abstract-http"
        repo_1.mkdir()
        repo_2.mkdir()

        env = {
            "HOME": str(root),
            "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}",
            "C_CI_WINEPREFIX_ROOT": str(wp_root),
            "C_CI_WINEPREFIX_TEMPLATE": str(seed),
        }

        res1 = subprocess.run(
            [
                "sh",
                str(REPO_ROOT / "build_msvc_wine.sh"),
                "--print-isolation",
                "--bootstrap-wine",
            ],
            cwd=str(repo_1),
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        res2 = subprocess.run(
            [
                "sh",
                str(REPO_ROOT / "build_msvc2005_wine.sh"),
                "--print-isolation",
                "--bootstrap-wine",
            ],
            cwd=str(repo_2),
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        wp1 = Path(_parse_kv_output(res1.stdout)["WINEPREFIX"])
        wp2 = Path(_parse_kv_output(res2.stdout)["WINEPREFIX"])
        assert wp1 != wp2
        assert (wp1 / "drive_c" / "marker.txt").read_text(encoding="utf-8") == "seed_ok"
        assert (wp2 / "drive_c" / "marker.txt").read_text(encoding="utf-8") == "seed_ok"
        assert (wp1 / ".cci_wine_ready").is_file()
        assert (wp2 / ".cci_wine_ready").is_file()
        assert os.path.islink(str(wp1 / "dosdevices" / "c:"))
        assert os.readlink(str(wp1 / "dosdevices" / "z:")) == "/"

        # Second run on repo_1 hits .cci_wine_ready fast path without calling wine reg add
        before_lines = len(wine_log.read_text(encoding="utf-8").splitlines())
        subprocess.run(
            [
                "sh",
                str(REPO_ROOT / "build_msvc_wine.sh"),
                "--print-isolation",
                "--bootstrap-wine",
            ],
            cwd=str(repo_1),
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        after_lines = wine_log.read_text(encoding="utf-8").splitlines()
        new_entries = after_lines[before_lines:]
        assert not any("reg add" in line for line in new_entries)


def test_project_lock_contention_and_windows_msvcrt_branches(
    capsys: pytest.CaptureFixture[str],
) -> None:
    """Verify cross-process `project_lock` serialization and Windows `msvcrt` fallback.

    Args:
        capsys (pytest.CaptureFixture[str]): Pytest fixture capturing stdout/stderr.
    """
    with tempfile.TemporaryDirectory() as tmp:
        lock_file = os.path.join(tmp, "locks", "toolchain.lock")
        ready_flag = os.path.join(tmp, "child_locked")

        child_code = (
            "import sys, time; "
            f"sys.path.insert(0, {str(REPO_ROOT)!r}); "
            "import precommit_matrix, pathlib; "
            f"pathlib.Path({ready_flag!r}).parent.mkdir(parents=True, exist_ok=True);\n"
            f"with precommit_matrix.project_lock({lock_file!r}, 'child'):\n"
            f"    pathlib.Path({ready_flag!r}).write_text('1')\n"
            "    time.sleep(0.2)\n"
        )
        proc = subprocess.Popen([sys.executable, "-c", child_code])
        try:
            while not os.path.exists(ready_flag):
                pass
            with precommit_matrix.project_lock(lock_file, label="contended_gcc"):
                assert os.path.isfile(lock_file)
        finally:
            proc.wait(timeout=10)

        captured = capsys.readouterr().out
        assert "Waiting for concurrent lock on contended_gcc" in captured

        # Exercise Windows _msvcrt branches and no-lock fallback branches
        class FakeMsvcrt:
            """Mock Windows `msvcrt` module for testing byte-range advisory locks."""

            LK_NBLCK = 2
            LK_LOCK = 1
            LK_UNLCK = 0

            def __init__(self, fail_nb: bool = False) -> None:
                """Initialize fake `msvcrt` state.

                Args:
                    fail_nb (bool): Whether non-blocking lock attempts raise ``OSError``.
                """
                self.fail_nb = fail_nb
                self.calls: list[tuple[int, int]] = []

            def locking(self, _fd: int, mode: int, nbytes: int) -> None:
                """Record a simulated `msvcrt.locking` call.

                Args:
                    _fd (int): File descriptor being locked.
                    mode (int): Lock operation mode constant.
                    nbytes (int): Number of locked bytes.
                """
                self.calls.append((mode, nbytes))
                if mode == self.LK_NBLCK and self.fail_nb:
                    raise OSError("locked")

        fake_ms_ok = FakeMsvcrt(fail_nb=False)
        fake_ms_busy = FakeMsvcrt(fail_nb=True)
        fd = os.open(lock_file, os.O_RDWR | os.O_CREAT, 0o644)
        try:
            with (
                mock.patch.object(precommit_matrix, "_fcntl", None),
                mock.patch.object(precommit_matrix, "_msvcrt", fake_ms_ok),
            ):
                assert precommit_matrix._try_lock_nonblocking(fd) is True
                precommit_matrix._lock_blocking(fd)
                precommit_matrix._unlock_fd(fd)
                assert len(fake_ms_ok.calls) == 3

            with (
                mock.patch.object(precommit_matrix, "_fcntl", None),
                mock.patch.object(precommit_matrix, "_msvcrt", fake_ms_busy),
            ):
                assert precommit_matrix._try_lock_nonblocking(fd) is False

            with (
                mock.patch.object(precommit_matrix, "_fcntl", None),
                mock.patch.object(precommit_matrix, "_msvcrt", None),
            ):
                assert precommit_matrix._try_lock_nonblocking(fd) is True
                precommit_matrix._lock_blocking(fd)
                precommit_matrix._unlock_fd(fd)
        finally:
            os.close(fd)


def test_precommit_matrix_helpers_and_all_jobs() -> None:
    """Exercise every helper and job branch in `precommit_matrix.py` for 100% coverage."""
    # run_cmd branches
    ok_res = precommit_matrix.run_cmd([sys.executable, "-c", "pass"])
    assert ok_res.returncode == 0

    dummy = precommit_matrix.run_cmd(
        ["definitely_nonexistent_binary_cci_xyz"], check=False
    )
    assert dummy.returncode == 127

    with pytest.raises(SystemExit) as exc_nf:
        precommit_matrix.run_cmd(["definitely_nonexistent_binary_cci_xyz"], check=True)
    assert exc_nf.value.code == 1

    with pytest.raises(SystemExit) as exc_rc:
        precommit_matrix.run_cmd([sys.executable, "-c", "import sys; sys.exit(7)"])
    assert exc_rc.value.code == 7

    # Toolchain detectors
    assert isinstance(precommit_matrix.has_gcc(), bool)
    assert isinstance(precommit_matrix.has_clang(), bool)

    with (
        mock.patch("os.name", "nt"),
        mock.patch.object(precommit_matrix, "is_tool", return_value=True),
    ):
        assert precommit_matrix.has_msvc() is True
        assert precommit_matrix.has_msvc_2005_wine() is False
        assert precommit_matrix.has_msvc_2026_wine() is False
        with mock.patch(
            "subprocess.run",
            return_value=mock.Mock(stderr="Target: x86_64-w64-mingw32"),
        ):
            assert precommit_matrix.has_mingw() is True
            assert precommit_matrix.has_cygwin() is False
        with mock.patch(
            "subprocess.run",
            return_value=mock.Mock(stderr="Target: x86_64-pc-cygwin"),
        ):
            assert precommit_matrix.has_cygwin() is True

    with mock.patch("os.name", "posix"):
        assert precommit_matrix.has_msvc() is False
        assert precommit_matrix.has_mingw() is False
        assert precommit_matrix.has_cygwin() is False

    with tempfile.TemporaryDirectory() as tmp:
        fake_vs = Path(tmp) / "vs2026"
        fake_vs.mkdir()
        with (
            mock.patch("os.name", "posix"),
            mock.patch.object(precommit_matrix, "is_tool", return_value=True),
            mock.patch.dict(
                os.environ,
                {"MSVC_2005_PATH": str(fake_vs), "MSVC_2026_PATH": ""},
            ),
        ):
            assert precommit_matrix.has_msvc_2005_wine() is True
            with mock.patch("os.path.exists", side_effect=[False, True, True]):
                assert precommit_matrix.has_msvc_2026_wine() is True
            with mock.patch("os.path.exists", return_value=False):
                assert precommit_matrix.has_msvc_2026_wine() is False

        # Exercise is_msdos_opted_in non-YAML and directory-named-.yml branches
        wf_edge = Path(tmp) / "wf_edge" / ".github" / "workflows"
        wf_edge.mkdir(parents=True)
        (wf_edge / "README.txt").write_text("msdos_testing: true\n", encoding="utf-8")
        (wf_edge / "subdir.yml").mkdir()
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("MSDOS_TESTING", None)
            assert (
                precommit_matrix.is_msdos_opted_in(str(wf_edge.parent.parent)) is False
            )

        # C_CI_DIR lookup in resolve_c_ci_script and has_msdos_watcom branches
        custom_script = Path(tmp) / "custom_cci_helper.sh"
        custom_script.write_text("#!/bin/sh\n", encoding="utf-8")
        with mock.patch.dict(os.environ, {"C_CI_DIR": tmp}):
            assert precommit_matrix.resolve_c_ci_script("custom_cci_helper.sh") == str(
                custom_script
            )

        with mock.patch.object(
            precommit_matrix,
            "is_tool",
            side_effect=lambda name: name in ("sh", "ruby", "cmake"),
        ):
            assert precommit_matrix.has_msdos_watcom() is False

        with (
            mock.patch.object(precommit_matrix, "is_tool", return_value=True),
            mock.patch.object(
                precommit_matrix, "resolve_c_ci_script", return_value=None
            ),
        ):
            assert precommit_matrix.has_msdos_watcom() is False

        fake_bento = Path(tmp) / "bento"
        fake_bento.mkdir()
        (fake_bento / "msdos-builder.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        with (
            mock.patch.object(precommit_matrix, "is_tool", return_value=True),
            mock.patch.dict(os.environ, {"BENTO_DIR": str(fake_bento)}),
        ):
            assert precommit_matrix.has_msdos_watcom() is True

        # ensure_build_dir OSError resilience
        orig_cwd = os.getcwd()
        try:
            os.chdir(tmp)
            bdir = Path(tmp) / "build_err"
            bdir.mkdir()
            cfile = bdir / "CMakeCache.txt"
            cfile.write_text("CMAKE_HOME_DIRECTORY:INTERNAL=/bad\n", encoding="utf-8")
            with (
                mock.patch("builtins.open", side_effect=OSError("io fail")),
                mock.patch("os.remove", side_effect=OSError("rm fail")),
            ):
                assert precommit_matrix.ensure_build_dir("build_err") == "build_err"
        finally:
            os.chdir(orig_cwd)


def test_precommit_matrix_job_dispatch_branches() -> None:
    """Test `cppcheck`, `build`, `test`, `valgrind`, `shields`, and CLI dispatch."""
    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp) / "sample_c_proj"
        repo.mkdir()
        orig_cwd = os.getcwd()
        try:
            os.chdir(repo)
            base_env = precommit_matrix.prepare_isolated_env(".")

            # 1. cppcheck disabled vs enabled (empty & with src+include)
            precommit_matrix._run_cppcheck_job(base_env)
            env_cpp = dict(base_env, C_CI_ENABLE_CPPCHECK="1")
            with (
                mock.patch.object(precommit_matrix, "is_tool", return_value=True),
                mock.patch.object(precommit_matrix, "run_cmd") as cpp_mock,
            ):
                precommit_matrix._run_cppcheck_job(env_cpp)
                cpp_mock.assert_not_called()
                (repo / "src").mkdir()
                (repo / "include").mkdir()
                precommit_matrix._run_cppcheck_job(env_cpp)
                cpp_mock.assert_called_once()

            # 2. build without CMakeLists.txt
            precommit_matrix._run_build_job("gcc", base_env)

            # Create CMakeLists.txt and test every toolchain branch
            (repo / "CMakeLists.txt").write_text(
                "cmake_minimum_required(VERSION 3.15)\n", encoding="utf-8"
            )
            with mock.patch.object(precommit_matrix, "run_cmd") as b_mock:
                with mock.patch.object(precommit_matrix, "has_gcc", return_value=True):
                    precommit_matrix._run_build_job("gcc", base_env)
                with mock.patch.object(
                    precommit_matrix, "has_msvc_2005_wine", return_value=True
                ):
                    precommit_matrix._run_build_job("msvc_2005_wine", base_env)
                    with (
                        mock.patch("os.name", "nt"),
                        mock.patch.object(
                            precommit_matrix,
                            "resolve_c_ci_script",
                            side_effect=[None, "mock_2005.cmd"],
                        ),
                    ):
                        precommit_matrix._run_build_job("msvc_2005_wine", base_env)
                    with (
                        mock.patch("os.name", "nt"),
                        mock.patch.object(
                            precommit_matrix, "resolve_c_ci_script", return_value=None
                        ),
                        pytest.raises(SystemExit),
                    ):
                        precommit_matrix._run_build_job("msvc_2005_wine", base_env)

                with mock.patch.object(
                    precommit_matrix, "has_msvc_2026_wine", return_value=True
                ):
                    precommit_matrix._run_build_job("msvc_2026_wine", base_env)
                    with (
                        mock.patch("os.name", "nt"),
                        mock.patch.object(
                            precommit_matrix,
                            "resolve_c_ci_script",
                            side_effect=["mock_sh", "mock_2026.cmd"],
                        ),
                    ):
                        precommit_matrix._run_build_job("msvc_2026_wine", base_env)
                    with (
                        mock.patch("os.name", "nt"),
                        mock.patch.object(
                            precommit_matrix, "resolve_c_ci_script", return_value=None
                        ),
                        pytest.raises(SystemExit),
                    ):
                        precommit_matrix._run_build_job("msvc_2026_wine", base_env)

                with mock.patch.object(precommit_matrix, "has_msvc", return_value=True):
                    precommit_matrix._run_build_job("msvc", base_env)
                with mock.patch.object(
                    precommit_matrix, "has_mingw", return_value=True
                ):
                    precommit_matrix._run_build_job("mingw", base_env)
                with mock.patch.object(
                    precommit_matrix, "has_cygwin", return_value=True
                ):
                    precommit_matrix._run_build_job("cygwin", base_env)
                with (
                    mock.patch.object(
                        precommit_matrix, "is_msdos_opted_in", return_value=True
                    ),
                    mock.patch.object(
                        precommit_matrix, "resolve_c_ci_script", return_value=None
                    ),
                ):
                    precommit_matrix._run_build_job("msdos", base_env)

                precommit_matrix._run_build_job("unknown_cc", base_env)
                assert b_mock.call_count >= 10

            # 3. test job branches
            with mock.patch.object(precommit_matrix, "run_cmd") as t_mock:
                with (
                    mock.patch.object(
                        precommit_matrix, "is_msdos_opted_in", return_value=True
                    ),
                    mock.patch.object(
                        precommit_matrix, "has_msdos_watcom", return_value=False
                    ),
                ):
                    precommit_matrix._run_test_job("msdos", base_env)

                with (
                    mock.patch.object(
                        precommit_matrix, "is_msdos_opted_in", return_value=True
                    ),
                    mock.patch.object(
                        precommit_matrix, "has_msdos_watcom", return_value=True
                    ),
                    mock.patch.object(
                        precommit_matrix, "resolve_c_ci_script", return_value=None
                    ),
                ):
                    precommit_matrix._run_test_job("msdos", base_env)

                precommit_matrix._run_test_job("msvc_2026_wine", base_env)
                precommit_matrix._run_test_job("nonexistent_tc", base_env)

                (repo / "build_mingw").mkdir(exist_ok=True)
                precommit_matrix._run_test_job("mingw", base_env)
                mingw_env = t_mock.call_args[1]["env"]
                assert "WINEPATH" in mingw_env

            # 4. valgrind job branches
            precommit_matrix._run_valgrind_job("msvc", base_env)
            with (
                mock.patch.object(sys, "platform", "linux"),
                mock.patch.object(precommit_matrix, "is_tool", return_value=True),
                mock.patch.object(precommit_matrix, "has_gcc", return_value=True),
                mock.patch.object(precommit_matrix, "run_cmd") as vg_mock,
            ):
                precommit_matrix._run_valgrind_job("clang", dict(base_env))
                # Missing build_clang dir branch
                with mock.patch.object(
                    precommit_matrix, "has_clang", return_value=True
                ):
                    shutil.rmtree(repo / "build_clang", ignore_errors=True)
                    precommit_matrix._run_valgrind_job("clang", base_env)

                b_gcc = repo / "build_gcc"
                b_gcc.mkdir(exist_ok=True)
                (b_gcc / "_deps").mkdir(exist_ok=True)
                dep_test = b_gcc / "_deps" / "sub_test"
                dep_test.write_text("#!/bin/sh\n", encoding="utf-8")
                dep_test.chmod(0o755)

                real_test = b_gcc / "unit_test_bin"
                real_test.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                real_test.chmod(stat.S_IRWXU)
                (repo / ".valgrind.supp").write_text("# supp\n", encoding="utf-8")

                precommit_matrix._run_valgrind_job("gcc", base_env)
                vg_mock.assert_called_once()
                assert any("--suppressions=" in arg for arg in vg_mock.call_args[0][0])

            # 5. shields job + header doc coverage + badge colors + custom scripts
            assert precommit_matrix.get_badge_color(95.0) == "brightgreen"
            assert precommit_matrix.get_badge_color(85.0) == "green"
            assert precommit_matrix.get_badge_color(75.0) == "yellowgreen"
            assert precommit_matrix.get_badge_color(65.0) == "yellow"
            assert precommit_matrix.get_badge_color(40.0) == "red"
            assert precommit_matrix._compute_header_doc_coverage("no_such_inc") == 0.0

            inc = repo / "include"
            inc.mkdir(exist_ok=True)
            (inc / "notes.txt").write_text("ignore", encoding="utf-8")
            header_lines = [
                "#ifndef API_H",
                "#define API_H",
                "/* Documented API export followed by blank line */",
                "",
                "MY_API int exported_fn(void);",
                "",
                "// Documented extern",
                "extern void ext_fn(int x);",
                "int undoc_fn(void);",
                "/* Documented struct */",
                "typedef struct foo_s {",
                "    int a;",
                "} foo_t;",
                "typedef enum bar_e {",
                "    BAR_OK = 0",
                "} bar_t;",
                "#endif",
            ]
            (inc / "api.h").write_text("\n".join(header_lines) + "\n", encoding="utf-8")
            cov_pct = precommit_matrix._compute_header_doc_coverage("include")
            assert 59.0 <= cov_pct <= 61.0

            (repo / "README.md").write_text(
                "# Demo\n\n[![License](https://img.shields.io/badge/lic-CC0-blue.svg)](#)\n",
                encoding="utf-8",
            )
            precommit_matrix._run_shields_job(base_env)
            assert "Doc Coverage" in (repo / "README.md").read_text(encoding="utf-8")

            # Custom shield scripts precedence
            scripts_dir = repo / "scripts"
            scripts_dir.mkdir()
            for sname in (
                "update_badges.sh",
                "update_badges.py",
                "update_shields.py",
                "pre_commit.py",
            ):
                for existing in scripts_dir.iterdir():
                    existing.unlink()
                (scripts_dir / sname).write_text("# stub\n", encoding="utf-8")
                with mock.patch.object(precommit_matrix, "run_cmd") as sh_mock:
                    precommit_matrix._run_shields_job(base_env)
                    sh_mock.assert_called_once()

            # 6. CLI main() dispatch: missing args, cppcheck, valgrind, unknown job, __main__
            with mock.patch.object(sys, "argv", ["precommit_matrix.py"]):
                with pytest.raises(SystemExit) as e_usage:
                    precommit_matrix.main()
                assert e_usage.value.code == 1

            with mock.patch.object(sys, "argv", ["precommit_matrix.py", "cppcheck"]):
                with pytest.raises(SystemExit) as e_cpp:
                    precommit_matrix.main()
                assert e_cpp.value.code == 0

            with (
                mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "valgrind", "gcc"]
                ),
                mock.patch.object(
                    precommit_matrix, "_run_valgrind_job"
                ) as main_vg_mock,
            ):
                with pytest.raises(SystemExit) as e_vg:
                    precommit_matrix.main()
                assert e_vg.value.code == 0
                main_vg_mock.assert_called_once()

            with mock.patch.object(sys, "argv", ["precommit_matrix.py", "bogus_job"]):
                with pytest.raises(SystemExit) as e_unk:
                    precommit_matrix.main()
                assert e_unk.value.code == 1

            with mock.patch.object(sys, "argv", ["precommit_matrix.py", "cppcheck"]):
                with pytest.raises(SystemExit) as e_runpy:
                    runpy.run_path(
                        str(REPO_ROOT / "precommit_matrix.py"), run_name="__main__"
                    )
                assert e_runpy.value.code == 0
        finally:
            os.chdir(orig_cwd)


def test_replicate_gh_matrix_docker_names_and_wine_isolation() -> None:
    """Verify `replicate_gh_matrix.py` prefixes Docker container names and isolates Wine."""
    with tempfile.TemporaryDirectory() as tmp:
        wt_1 = Path(tmp) / "a" / "c-orm"
        wt_2 = Path(tmp) / "b" / "c-orm"
        wt_1.mkdir(parents=True)
        wt_2.mkdir(parents=True)

        flags_1 = replicate_gh_matrix._docker_isolation_flags(str(wt_1), "linux_gcc")
        flags_2 = replicate_gh_matrix._docker_isolation_flags(str(wt_2), "linux_gcc")
        assert flags_1[0] == "--name"
        assert flags_2[0] == "--name"
        assert flags_1[1] != flags_2[1]
        assert flags_1[1].startswith("c_orm_")
        assert any(f.startswith("C_CI_PORT_BASE=") for f in flags_1)

        # Verify _run_emscripten_in_docker passes --name <slug>_wasm_<pid>
        with (
            mock.patch("shutil.which", return_value="/usr/bin/docker"),
            mock.patch("subprocess.run") as d_mock,
        ):
            d_mock.side_effect = [mock.Mock(returncode=0), mock.Mock(returncode=0)]
            replicate_gh_matrix._run_emscripten_in_docker(
                {"name": "WASM", "deps": "VCPKG"}, str(wt_1)
            )
            docker_args = d_mock.call_args_list[1][0][0]
            assert docker_args[:4] == ["docker", "run", "--rm", "--name"]
            assert "_wasm_" in docker_args[4]

        # Verify MSVC Wine job in run_job uses isolated WINEPREFIX and never calls `wineserver -k`
        fake_msvc = Path(tmp) / "fake_msvc"
        (fake_msvc / "bin" / "x64").mkdir(parents=True)
        (fake_msvc / "bin" / "x64" / "cl.exe").write_text("", encoding="utf-8")
        with (
            mock.patch.object(sys, "platform", "darwin"),
            mock.patch.dict(
                os.environ,
                {
                    "MSVC_WINE_PATH": str(fake_msvc),
                    "C_CI_WINEPREFIX_ROOT": str(Path(tmp) / "wp_cache"),
                },
            ),
            mock.patch("subprocess.run") as run_mock,
        ):
            run_mock.return_value = mock.Mock(returncode=0)
            replicate_gh_matrix.run_job(
                {
                    "name": "MSVC Wine",
                    "os": "windows-latest",
                    "compiler": "msvc",
                    "deps": "FETCHCONTENT",
                },
                str(wt_1),
            )
            for call_item in run_mock.call_args_list:
                cmd_vec = call_item[0][0]
                assert cmd_vec != ["wineserver", "-k"]
                passed_env = call_item[1].get("env")
                if passed_env and "WINEPREFIX" in passed_env:
                    assert passed_env["WINEPREFIX"].startswith(
                        str(Path(tmp) / "wp_cache" / "c_orm_")
                    )


def test_windows_cmd_and_precommit_template_isolation_invariants() -> None:
    """Verify `.cmd` scripts and `.pre-commit-config.yaml*` contain isolation safeguards."""
    for docker_cmd_name in ("build_docker_ubuntu.cmd", "build_docker_alpine.cmd"):
        content = (REPO_ROOT / docker_cmd_name).read_text(encoding="utf-8")
        assert "SHA256" in content
        assert "PROJECT_SLUG" in content
        assert "C_CI_PORT_BASE=!PORT_BASE!" in content
        assert "/vcpkg_host:ro" in content
        assert ".run_" not in content  # No longer writes dot-scripts into SRC_DIR

    for msvc_cmd_name in ("build_msvc2005_wine.cmd", "build_msvc2026_wine.cmd"):
        content = (REPO_ROOT / msvc_cmd_name).read_text(encoding="utf-8")
        assert "NINJA_TMP=%TEMP%\\cci_ninja_" in content
        assert "%BUILD_DIR%\\cmake_call.cmd" in content

    for cfg_name in (".pre-commit-config.yaml", ".pre-commit-config.yaml.template"):
        cfg_text = (REPO_ROOT / cfg_name).read_text(encoding="utf-8")
        assert "C_CI_DIR" in cfg_text
        assert "~/repos/c-ci/precommit_matrix.py" in cfg_text
