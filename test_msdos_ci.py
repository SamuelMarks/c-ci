"""Unit, workflow-schema, and 100% documentation-coverage test suite for opt-in MS-DOS CI.

Verifies:
- `.github/workflows/c-cmake-ci.yml` strict opt-in gating (`msdos_testing: false` default)
  and `prepare-msdos-matrix` target normalization.
- `replicate_gh_matrix.py` opt-in YAML parsing, `--msdos`/`--no-msdos` CLI flags,
  and native/Docker MS-DOS runner dispatch.
- `precommit_matrix.py` stdlib-only opt-in detection (`is_msdos_opted_in`),
  `resolve_c_ci_script`, `has_msdos_watcom`, and `build`/`test msdos` execution.
- 100% file, module, class, function, and argument documentation coverage across all
  modified Python, Ruby, Shell, PowerShell, Batch, and YAML files.
"""

from __future__ import annotations

import ast
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest import mock

import pytest
import yaml

import precommit_matrix
import replicate_gh_matrix

REPO_ROOT = Path(__file__).resolve().parent


def _write_yaml(directory: Path, rel_path: str, payload: str) -> Path:
    """Write a YAML string to `directory / rel_path`, creating parent directories.

    Args:
        directory (Path): Base temporary directory.
        rel_path (str): Relative file path inside `directory`.
        payload (str): UTF-8 YAML content to write.

    Returns:
        Path: Full path to the created YAML file.
    """
    target = directory / rel_path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(payload, encoding="utf-8")
    return target


def test_workflow_inputs_and_strict_opt_in() -> None:
    """Verify `c-cmake-ci.yml` defines opt-in MS-DOS inputs and conditional `if` guards."""
    wf_path = REPO_ROOT / ".github" / "workflows" / "c-cmake-ci.yml"
    wf = yaml.safe_load(wf_path.read_text(encoding="utf-8"))

    # PyYAML parses bare `on:` as boolean True key in YAML 1.1
    on_block = wf.get("on") or wf.get(True)
    inputs = on_block["workflow_call"]["inputs"]

    assert inputs["msdos_testing"]["default"] is False
    assert inputs["msdos_testing"]["type"] == "boolean"
    assert inputs["msdos_versions"]["default"] == "4.0,2.0,1.25"
    assert inputs["msdos_archs"]["default"] == "I86,I386"
    assert inputs["msdos_cmake_configure_flags"]["default"] == ""
    assert inputs["bento_repo"]["default"] == "SamuelMarks/bento"
    assert inputs["bento_ref"]["default"] == "multi-os-qemu-aarch64"

    jobs = wf["jobs"]
    assert "prepare-msdos-matrix" in jobs
    assert "msdos-build-and-test" in jobs
    assert "inputs.msdos_testing == true" in str(jobs["prepare-msdos-matrix"]["if"])
    assert "inputs.msdos_testing == true" in str(jobs["msdos-build-and-test"]["if"])
    assert jobs["msdos-build-and-test"]["needs"] == "prepare-msdos-matrix"


def test_prepare_msdos_matrix_embedded_script() -> None:
    """Execute the `prepare-msdos-matrix` Python step script across valid and invalid inputs."""
    wf_path = REPO_ROOT / ".github" / "workflows" / "c-cmake-ci.yml"
    wf = yaml.safe_load(wf_path.read_text(encoding="utf-8"))
    run_block = wf["jobs"]["prepare-msdos-matrix"]["steps"][0]["run"]
    nl = chr(10)
    match = re.search(rf"python3 - << 'PY'{nl}(.*?){nl}PY", run_block, re.DOTALL)
    assert match is not None
    py_code = match.group(1)

    with tempfile.TemporaryDirectory() as tmp:
        out_file = Path(tmp) / "gh_out.txt"
        env = os.environ.copy()
        env["GITHUB_OUTPUT"] = str(out_file)
        env["RAW_VERSIONS"] = '["4.0", "2.0", "1.25", "freedos"]'
        env["RAW_ARCHS"] = "I86,I386"
        res = subprocess.run([sys.executable, "-c", py_code], env=env, check=True)
        assert res.returncode == 0
        line = out_file.read_text(encoding="utf-8").strip()
        assert line.startswith("matrix=")
        parsed = json.loads(line.split("=", 1)[1])
        targets = [entry["os_target"] for entry in parsed["include"]]
        assert targets == ["msdos-4.0", "msdos-2.0", "msdos-1.25", "freedos"]
        assert all(entry["archs"] == "I86,I386" for entry in parsed["include"])

        env["RAW_VERSIONS"] = "unknown-dos"
        bad = subprocess.run(
            [sys.executable, "-c", py_code],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert bad.returncode != 0
        assert "Unsupported msdos_versions entry" in bad.stderr


def test_parse_bool_flag_and_normalize_msdos_jobs() -> None:
    """Verify `_parse_bool_flag` and `_normalize_msdos_jobs` across all input variants."""
    assert replicate_gh_matrix._parse_bool_flag(None, default=False) is False
    assert replicate_gh_matrix._parse_bool_flag(None, default=True) is True
    assert replicate_gh_matrix._parse_bool_flag(True) is True
    assert replicate_gh_matrix._parse_bool_flag(False) is False
    assert replicate_gh_matrix._parse_bool_flag("true") is True
    assert replicate_gh_matrix._parse_bool_flag("1") is True
    assert replicate_gh_matrix._parse_bool_flag("false") is False

    default_jobs = replicate_gh_matrix._normalize_msdos_jobs({})
    assert [j["os_target"] for j in default_jobs] == [
        "msdos-4.0",
        "msdos-2.0",
        "msdos-1.25",
    ]
    assert all(j["archs"] == "I86,I386" for j in default_jobs)
    assert all(j["compiler"] == "openwatcom_msdos" for j in default_jobs)

    json_jobs = replicate_gh_matrix._normalize_msdos_jobs(
        {
            "msdos_versions": '["1.25", "freedos"]',
            "msdos_archs": '["i86"]',
            "msdos_cmake_configure_flags": "-DFOO=1",
        }
    )
    assert [j["os_target"] for j in json_jobs] == ["msdos-1.25", "freedos"]
    assert json_jobs[0]["archs"] == "I86"
    assert json_jobs[0]["msdos_cmake_configure_flags"] == "-DFOO=1"

    list_jobs = replicate_gh_matrix._normalize_msdos_jobs(
        {"msdos_versions": ["4.00"], "msdos_archs": ["I386"]}
    )
    assert list_jobs[0]["os_target"] == "msdos-4.0"
    assert list_jobs[0]["archs"] == "I386"

    all_jobs = replicate_gh_matrix._normalize_msdos_jobs(
        {"msdos_versions": "all", "msdos_archs": "all"}
    )
    assert len(all_jobs) == 4

    msdos_alias = replicate_gh_matrix._normalize_msdos_jobs({"msdos_versions": "msdos"})
    assert len(msdos_alias) == 3

    with pytest.raises(ValueError, match="Unsupported msdos_versions entry"):
        replicate_gh_matrix._normalize_msdos_jobs({"msdos_versions": "drdos-6.0"})


def test_replicate_load_matrix_opt_in_and_cli_overrides() -> None:
    """Verify `load_matrix` excludes MS-DOS by default and honors `msdos_testing` and CLI overrides."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        opt_out_wf = _write_yaml(
            tmp_dir,
            "opt_out.yml",
            """
name: CI
on: [push]
jobs:
  ci:
    uses: SamuelMarks/c-ci/.github/workflows/c-cmake-ci.yml@master
    with:
      cmake_configure_flags: '-DBUILD_TESTING=ON'
""",
        )
        jobs_default = replicate_gh_matrix.load_matrix(str(opt_out_wf))
        assert not any(j.get("compiler") == "openwatcom_msdos" for j in jobs_default)

        jobs_forced_on = replicate_gh_matrix.load_matrix(
            str(opt_out_wf), enable_msdos=True
        )
        msdos_forced = [
            j for j in jobs_forced_on if j.get("compiler") == "openwatcom_msdos"
        ]
        assert len(msdos_forced) == 3

        opt_in_wf = _write_yaml(
            tmp_dir,
            "opt_in.yml",
            """
name: CI
on: [push]
jobs:
  ci:
    uses: SamuelMarks/c-ci/.github/workflows/c-cmake-ci.yml@master
    with:
      msdos_testing: true
      msdos_versions: '4.0,1.25'
      msdos_archs: 'I86'
""",
        )
        jobs_opted_in = replicate_gh_matrix.load_matrix(str(opt_in_wf))
        msdos_in = [j for j in jobs_opted_in if j.get("compiler") == "openwatcom_msdos"]
        assert [j["os_target"] for j in msdos_in] == ["msdos-4.0", "msdos-1.25"]
        assert all(j["archs"] == "I86" for j in msdos_in)

        jobs_forced_off = replicate_gh_matrix.load_matrix(
            str(opt_in_wf), enable_msdos=False
        )
        assert not any(j.get("compiler") == "openwatcom_msdos" for j in jobs_forced_off)

        # Direct c-cmake-ci.yml also defaults to opt-out unless enable_msdos=True
        direct_path = str(REPO_ROOT / ".github" / "workflows" / "c-cmake-ci.yml")
        direct_default = replicate_gh_matrix.load_matrix(direct_path)
        assert not any(j.get("compiler") == "openwatcom_msdos" for j in direct_default)
        direct_on = replicate_gh_matrix.load_matrix(direct_path, enable_msdos=True)
        assert (
            len([j for j in direct_on if j.get("compiler") == "openwatcom_msdos"]) == 3
        )


def test_replicate_run_msdos_job_native_and_docker() -> None:
    """Verify `_resolve_bento_checkout`, `_run_msdos_job`, `run_job`, and `main` CLI flags."""
    with tempfile.TemporaryDirectory() as tmp:
        bento_mock = Path(tmp) / "bento"
        bento_mock.mkdir()
        (bento_mock / "msdos-builder.sh").write_text(
            "#!/bin/sh" + chr(10), encoding="utf-8"
        )

        with mock.patch.dict(os.environ, {"BENTO_DIR": str(bento_mock)}):
            resolved = replicate_gh_matrix._resolve_bento_checkout(tmp, str(REPO_ROOT))
            assert resolved is not None
            assert os.path.realpath(resolved) == os.path.realpath(str(bento_mock))

        with (
            mock.patch.dict(os.environ, {"BENTO_DIR": "/nonexistent"}, clear=False),
            mock.patch("os.path.isfile", return_value=False),
        ):
            assert replicate_gh_matrix._resolve_bento_checkout(tmp, "/no/c-ci") is None

        sample_job = {
            "name": "MS-DOS 4.00 | OpenWatcom v2",
            "compiler": "openwatcom_msdos",
            "os": "ubuntu-latest",
            "os_target": "msdos-4.0",
            "archs": "I86,I386",
            "build_type": "Release",
            "project_name": "demo",
            "auto_test_flag": True,
            "cmake_configure_flags": "-DFOO=1",
            "msdos_cmake_configure_flags": "-DBAR=2",
            "cmake_build_flags": "",
            "disable_env_inheritance": True,
        }

        # Native execution path
        with (
            mock.patch.object(
                replicate_gh_matrix,
                "_resolve_bento_checkout",
                return_value=str(bento_mock),
            ),
            mock.patch("shutil.which", return_value="/usr/bin/mock"),
            mock.patch("subprocess.run") as run_mock,
        ):
            run_mock.return_value = mock.Mock(returncode=0)
            replicate_gh_matrix.run_job(sample_job, tmp)
            called_cmd = run_mock.call_args[0][0]
            assert "--mode" in called_cmd and "standalone" in called_cmd
            assert "msdos-4.0" in called_cmd

            run_mock.return_value = mock.Mock(returncode=2)
            with pytest.raises(SystemExit) as exc:
                replicate_gh_matrix._run_msdos_job(sample_job, tmp)
            assert exc.value.code == 2

        # Docker fallback path (when QEMU is missing natively)
        def which_docker_only(cmd: str) -> str | None:
            """Mock `shutil.which` returning a path only for `docker`.

            Args:
                cmd (str): Binary name being queried.

            Returns:
                str | None: Mock path for `docker`, else None.
            """
            return "/usr/bin/docker" if cmd == "docker" else None

        with (
            mock.patch.object(
                replicate_gh_matrix, "_resolve_bento_checkout", return_value=None
            ),
            mock.patch("shutil.which", side_effect=which_docker_only),
            mock.patch("subprocess.run") as docker_run_mock,
        ):
            docker_run_mock.side_effect = [
                mock.Mock(returncode=0),
                mock.Mock(returncode=0),
            ]
            replicate_gh_matrix._run_msdos_job(sample_job, tmp)
            assert docker_run_mock.call_count == 2
            d_cmd = docker_run_mock.call_args_list[1][0][0]
            assert d_cmd[:3] == ["docker", "run", "--rm"]

            docker_run_mock.side_effect = [
                mock.Mock(returncode=0),
                mock.Mock(returncode=3),
            ]
            with pytest.raises(SystemExit) as exc_d:
                replicate_gh_matrix._run_msdos_job(sample_job, tmp)
            assert exc_d.value.code == 3

        # Neither native nor Docker available -> exit 1
        with (
            mock.patch.object(
                replicate_gh_matrix, "_resolve_bento_checkout", return_value=None
            ),
            mock.patch("shutil.which", return_value=None),
        ):
            with pytest.raises(SystemExit) as exc_none:
                replicate_gh_matrix._run_msdos_job(sample_job, tmp)
            assert exc_none.value.code == 1

        # CLI --list with --msdos and --no-msdos
        with mock.patch.object(
            sys, "argv", ["replicate_gh_matrix.py", "--list", "--msdos"]
        ):
            with pytest.raises(SystemExit) as exc_list:
                replicate_gh_matrix.main()
            assert exc_list.value.code == 0

        with mock.patch.object(
            sys, "argv", ["replicate_gh_matrix.py", "--list", "--no-msdos"]
        ):
            with pytest.raises(SystemExit) as exc_nolist:
                replicate_gh_matrix.main()
            assert exc_nolist.value.code == 0


def test_precommit_matrix_msdos_opt_in() -> None:
    """Verify `precommit_matrix.py` opt-in detection and `build`/`test msdos` behavior."""
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("MSDOS_TESTING", None)
            assert precommit_matrix.is_msdos_opted_in(str(tmp_path)) is False

            # Commented-out msdos_testing: true must NOT opt in
            _write_yaml(
                tmp_path,
                ".github/workflows/ci.yml",
                """jobs:
  ci:
    with:
      # msdos_testing: true
      msdos_testing: false
""",
            )
            assert precommit_matrix.is_msdos_opted_in(str(tmp_path)) is False

            # Active msdos_testing: true MUST opt in
            _write_yaml(
                tmp_path,
                ".github/workflows/ci.yml",
                """jobs:
  ci:
    with:
      msdos_testing: true # enabled
""",
            )
            assert precommit_matrix.is_msdos_opted_in(str(tmp_path)) is True

            # Explicit MSDOS_TESTING=0 overrides YAML to false
            with mock.patch.dict(os.environ, {"MSDOS_TESTING": "0"}):
                assert precommit_matrix.is_msdos_opted_in(str(tmp_path)) is False

            # Explicit MSDOS_TESTING=1 enables opt-in even without workflow YAML
            empty_repo = tmp_path / "empty_repo"
            empty_repo.mkdir()
            with mock.patch.dict(os.environ, {"MSDOS_TESTING": "1"}):
                assert precommit_matrix.is_msdos_opted_in(str(empty_repo)) is True

        assert (
            precommit_matrix.resolve_c_ci_script("run_dos_watcom_matrix.sh") is not None
        )
        assert (
            precommit_matrix.resolve_c_ci_script("definitely_missing_script.xyz")
            is None
        )

        with mock.patch.object(precommit_matrix, "is_tool", return_value=False):
            assert precommit_matrix.has_msdos_watcom() is False

        # Test main() build msdos & test msdos when NOT opted in -> exits 0 without running
        (tmp_path / "CMakeLists.txt").write_text(
            "cmake_minimum_required(VERSION 3.10)" + chr(10), encoding="utf-8"
        )
        orig_cwd = os.getcwd()
        try:
            os.chdir(empty_repo)
            (empty_repo / "CMakeLists.txt").write_text(
                "cmake_minimum_required(VERSION 3.10)" + chr(10), encoding="utf-8"
            )
            with (
                mock.patch.dict(os.environ, {"MSDOS_TESTING": "0"}),
                mock.patch.object(precommit_matrix, "run_cmd") as run_mock,
            ):
                with mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "build", "msdos"]
                ):
                    with pytest.raises(SystemExit) as e_b:
                        precommit_matrix.main()
                    assert e_b.value.code == 0
                with mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "test", "msdos"]
                ):
                    with pytest.raises(SystemExit) as e_t:
                        precommit_matrix.main()
                    assert e_t.value.code == 0
                run_mock.assert_not_called()

            # Test main() build msdos & test msdos when opted in -> dispatches to DOS scripts
            with (
                mock.patch.dict(os.environ, {"MSDOS_TESTING": "1"}),
                mock.patch.object(
                    precommit_matrix, "has_msdos_watcom", return_value=True
                ),
                mock.patch.object(precommit_matrix, "is_tool", return_value=True),
                mock.patch.object(precommit_matrix, "run_cmd") as run_mock_on,
            ):
                with mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "build", "msdos"]
                ):
                    with pytest.raises(SystemExit) as e_bon:
                        precommit_matrix.main()
                    assert e_bon.value.code == 0
                with mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "test", "msdos"]
                ):
                    with pytest.raises(SystemExit) as e_ton:
                        precommit_matrix.main()
                    assert e_ton.value.code == 0
                assert run_mock_on.call_count == 2
        finally:
            os.chdir(orig_cwd)


def test_precommit_matrix_symlink_build_dirs_and_cmake_args() -> None:
    """Verify `ensure_build_dir` and `main` handle symlinked build directories without `..`."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        repo = root / "repo"
        ext_cache = root / "ext_builds"
        repo.mkdir()
        ext_cache.mkdir()
        (repo / "CMakeLists.txt").write_text(
            "cmake_minimum_required(VERSION 3.15)" + chr(10), encoding="utf-8"
        )

        # Dangling symlink pointing to non-existent external directory
        dangling_target = ext_cache / "repo__build_clang"
        build_link = repo / "build_clang"
        build_link.symlink_to(dangling_target)
        assert os.path.islink(str(build_link))
        assert not dangling_target.exists()

        orig_cwd = os.getcwd()
        try:
            os.chdir(repo)
            ret_dir = precommit_matrix.ensure_build_dir("build_clang")
            assert ret_dir == "build_clang"
            assert os.path.islink("build_clang")
            assert dangling_target.is_dir()

            # Valid logical CMakeCache.txt must be preserved
            cache_txt = build_link / "CMakeCache.txt"
            cm_files = dangling_target / "CMakeFiles"
            cm_files.mkdir()
            (cm_files / "marker.txt").write_text("keep", encoding="utf-8")
            nl = chr(10)
            cache_txt.write_text(
                f"CMAKE_HOME_DIRECTORY:INTERNAL={os.path.abspath('.')}{nl}"
                f"CMAKE_CACHEFILE_DIR:INTERNAL={os.path.abspath('build_clang')}{nl}",
                encoding="utf-8",
            )
            precommit_matrix.ensure_build_dir("build_clang")
            assert cache_txt.is_file()
            assert (cm_files / "marker.txt").is_file()

            # Stale/relocated CMakeCache.txt must be scrubbed while keeping symlink & _deps
            deps_dir = dangling_target / "_deps"
            deps_dir.mkdir()
            cache_txt.write_text(
                f"CMAKE_HOME_DIRECTORY:INTERNAL=/nonexistent/old_source{nl}"
                f"CMAKE_CACHEFILE_DIR:INTERNAL=/nonexistent/old_build{nl}",
                encoding="utf-8",
            )
            precommit_matrix.ensure_build_dir("build_clang")
            assert not cache_txt.exists()
            assert not cm_files.exists()
            assert deps_dir.is_dir()
            assert os.path.islink("build_clang")

            # Verify build clang uses `cmake -S . -B build_clang` and `cmake --build build_clang`
            with (
                mock.patch.object(precommit_matrix, "has_clang", return_value=True),
                mock.patch.object(precommit_matrix, "run_cmd") as run_mock,
                mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "build", "clang"]
                ),
            ):
                with pytest.raises(SystemExit) as exc_bc:
                    precommit_matrix.main()
                assert exc_bc.value.code == 0
                assert run_mock.call_count == 2
                cfg_args, cfg_kw = run_mock.call_args_list[0]
                bld_args, bld_kw = run_mock.call_args_list[1]
                assert cfg_args[0][:5] == ["cmake", "-S", ".", "-B", "build_clang"]
                assert ".." not in cfg_args[0]
                assert cfg_kw.get("cwd") is None
                assert bld_args[0] == ["cmake", "--build", "build_clang"]
                assert bld_kw.get("cwd") is None

            # Verify test clang runs ctest -C Release
            with (
                mock.patch.object(precommit_matrix, "run_cmd") as test_mock,
                mock.patch.object(
                    sys, "argv", ["precommit_matrix.py", "test", "clang"]
                ),
            ):
                with pytest.raises(SystemExit) as exc_tc:
                    precommit_matrix.main()
                assert exc_tc.value.code == 0
                test_mock.assert_called_once()
                t_cmd = test_mock.call_args[0][0]
                assert t_cmd == ["ctest", "-C", "Release", "--output-on-failure"]

            # Verify fallback shields gcovr runs from repo root without `..`
            gcc_target = ext_cache / "repo__build_gcc"
            gcc_target.mkdir()
            (repo / "build_gcc").symlink_to(gcc_target)
            (repo / "gcovr.cfg").write_text("filter = src/" + nl, encoding="utf-8")
            with (
                mock.patch.object(precommit_matrix, "is_tool", return_value=True),
                mock.patch("subprocess.run") as sub_mock,
                mock.patch.object(sys, "argv", ["precommit_matrix.py", "shields"]),
            ):
                sub_mock.return_value = mock.Mock(returncode=0, stdout="lines: 100.0%")
                with pytest.raises(SystemExit) as exc_sh:
                    precommit_matrix.main()
                assert exc_sh.value.code == 0
                g_cmd = sub_mock.call_args[0][0]
                g_kw = sub_mock.call_args[1]
                assert g_cmd[:4] == ["gcovr", "-r", ".", "build_gcc"]
                assert "--config" in g_cmd and "gcovr.cfg" in g_cmd
                assert ".." not in g_cmd and "../gcovr.cfg" not in g_cmd
                assert g_kw.get("cwd") is None
        finally:
            os.chdir(orig_cwd)


def _audit_python_doc_coverage(py_file: Path) -> list[str]:
    """Check 100% module, class, function, and parameter docstring coverage for a Python file.

    Args:
        py_file (Path): Path to the Python source file to inspect.

    Returns:
        list[str]: Human-readable documentation coverage violations (empty when 100%).
    """
    issues: list[str] = []
    tree = ast.parse(py_file.read_text(encoding="utf-8"), filename=str(py_file))
    if not ast.get_docstring(tree):
        issues.append(f"{py_file.name}: missing module docstring")

    for node in ast.walk(tree):
        if isinstance(node, ast.ClassDef):
            if not ast.get_docstring(node):
                issues.append(
                    f"{py_file.name}:{node.lineno}: class {node.name} missing docstring"
                )
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            doc = ast.get_docstring(node)
            if not doc:
                issues.append(
                    f"{py_file.name}:{node.lineno}: function {node.name} missing docstring"
                )
                continue
            params = [
                a.arg
                for a in (
                    list(node.args.posonlyargs)
                    + list(node.args.args)
                    + list(node.args.kwonlyargs)
                )
                if a.arg not in ("self", "cls")
            ]
            if node.args.vararg:
                params.append(node.args.vararg.arg)
            if node.args.kwarg:
                params.append(node.args.kwarg.arg)
            for param in params:
                if not re.search(rf"\b{re.escape(param)}\b", doc):
                    issues.append(
                        f"{py_file.name}:{node.lineno}: function {node.name} docstring missing arg '{param}'"
                    )
    return issues


def _audit_ruby_doc_coverage(rb_file: Path) -> list[str]:
    """Check 100% `@file`, module/class, method, `@param`, and `@return` YARD docs for a Ruby file.

    Args:
        rb_file (Path): Path to the Ruby source file to inspect.

    Returns:
        list[str]: Human-readable documentation coverage violations (empty when 100%).
    """
    issues: list[str] = []
    nl = chr(10)
    lines = rb_file.read_text(encoding="utf-8").splitlines()
    head = nl.join(lines[:15])
    if "@file" not in head:
        issues.append(f"{rb_file.name}: missing @file header comment")

    in_heredoc: str | None = None
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        if in_heredoc is not None:
            if line.strip() == in_heredoc:
                in_heredoc = None
            idx += 1
            continue

        h_match = re.search(r"""<<[-~]?['"]?([A-Z0-9_]+)['"]?""", line)
        if h_match and not line.lstrip().startswith("#"):
            in_heredoc = h_match.group(1)

        stripped = line.strip()
        if re.match(r"^(module|class)\s+[A-Z]", stripped):
            j = idx - 1
            comments: list[str] = []
            while j >= 0 and (
                lines[j].strip().startswith("#") or lines[j].strip() == ""
            ):
                if lines[j].strip().startswith("#"):
                    comments.append(lines[j].strip())
                elif comments:
                    break
                j -= 1
            if not comments:
                issues.append(
                    f"{rb_file.name}:{idx + 1}: {stripped} missing doc comment"
                )

        def_match = re.match(r"^def\s+([a-zA-Z0-9_!?=]+)(?:\((.*)\))?", stripped)
        if def_match:
            mname = def_match.group(1)
            raw_sig = def_match.group(2)
            sig_end = idx
            if "(" in stripped and ")" not in stripped:
                sig_parts = [stripped.split("(", 1)[1]]
                while sig_end + 1 < len(lines):
                    sig_end += 1
                    nxt = lines[sig_end].strip()
                    if ")" in nxt:
                        sig_parts.append(nxt.split(")", 1)[0])
                        break
                    sig_parts.append(nxt)
                raw_sig = " ".join(sig_parts)

            j = idx - 1
            doc_lines: list[str] = []
            while j >= 0 and lines[j].strip().startswith("#"):
                doc_lines.insert(0, lines[j].strip())
                j -= 1
            doc_text = nl.join(doc_lines)
            if not doc_lines:
                issues.append(
                    f"{rb_file.name}:{idx + 1}: method {mname} missing YARD doc"
                )
            else:
                if not mname.startswith("test_") and "@return" not in doc_text:
                    issues.append(
                        f"{rb_file.name}:{idx + 1}: method {mname} missing @return tag"
                    )
                if raw_sig:
                    for token in raw_sig.split(","):
                        tok = token.strip()
                        if not tok:
                            continue
                        pname = re.split(r"[:=\s]", tok, maxsplit=1)[0].lstrip("*&")
                        if pname and not re.search(
                            rf"@param\s+\[[^\]]+\]\s+{re.escape(pname)}\b", doc_text
                        ):
                            issues.append(
                                f"{rb_file.name}:{idx + 1}: method {mname} missing @param for '{pname}'"
                            )
            idx = sig_end
        idx += 1

    return issues


def _audit_shell_doc_coverage(sh_file: Path) -> list[str]:
    """Check `@file`/`@brief` headers and `@function`/`@description`/`@param`/`@return` tags in a shell script.

    Args:
        sh_file (Path): Path to the POSIX shell script to inspect.

    Returns:
        list[str]: Human-readable documentation coverage violations (empty when 100%).
    """
    issues: list[str] = []
    sh_text = sh_file.read_text(encoding="utf-8")
    if "@file" not in sh_text or "@brief" not in sh_text:
        issues.append(f"{sh_file.name}: missing @file/@brief header")
    for idx, line in enumerate(sh_text.splitlines()):
        fn_match = re.match(r"^([a-zA-Z0-9_]+)\(\)\s*\{", line)
        if fn_match:
            fn_name = fn_match.group(1)
            lines = sh_text.splitlines()
            j = idx - 1
            doc_block: list[str] = []
            while j >= 0 and lines[j].strip().startswith("#"):
                doc_block.insert(0, lines[j].strip())
                j -= 1
            joined = chr(10).join(doc_block)
            issues.extend(
                f"{sh_file.name}:{idx + 1}: shell function {fn_name} missing {tag}"
                for tag in ("@function", "@description", "@param", "@return")
                if tag not in joined
            )
    return issues


def _audit_cmd_doc_coverage(cmd_file: Path) -> list[str]:
    """Check `@file`, `@brief`, `@description`, and `@param` headers in a Windows `.cmd` batch script.

    Args:
        cmd_file (Path): Path to the Windows `.cmd` file to inspect.

    Returns:
        list[str]: Human-readable documentation coverage violations (empty when 100%).
    """
    cmd_text = cmd_file.read_text(encoding="utf-8")
    return [
        f"{cmd_file.name}: missing {tag} header documentation"
        for tag in ("@file", "@brief", "@description", "@param")
        if tag not in cmd_text
    ]


def _audit_ps1_doc_coverage(ps1_file: Path) -> list[str]:
    """Check `.SYNOPSIS`, `.DESCRIPTION`, and `.PARAMETER Msdos` comment-based help in a PowerShell script.

    Args:
        ps1_file (Path): Path to the `.ps1` file to inspect.

    Returns:
        list[str]: Human-readable documentation coverage violations (empty when 100%).
    """
    ps1_text = ps1_file.read_text(encoding="utf-8")
    return [
        f"{ps1_file.name}: missing {ps_tag}"
        for ps_tag in (".SYNOPSIS", ".DESCRIPTION", ".PARAMETER Msdos")
        if ps_tag not in ps1_text
    ]


def _audit_yaml_doc_coverage(yml_file: Path, label: str | None = None) -> list[str]:
    """Check valid YAML mapping structure and `@file`/`@brief` header documentation.

    Args:
        yml_file (Path): Path to the YAML file to inspect.
        label (str | None): Optional display label for error reporting.

    Returns:
        list[str]: Human-readable documentation coverage violations (empty when 100%).
    """
    disp = label or yml_file.name
    issues: list[str] = []
    yml_text = yml_file.read_text(encoding="utf-8")
    parsed_yml = yaml.safe_load(yml_text)
    if not isinstance(parsed_yml, dict):
        issues.append(f"{disp}: failed to parse as YAML mapping")
    if "@file" not in yml_text or "@brief" not in yml_text:
        issues.append(f"{disp}: missing @file/@brief header")
    return issues


def test_100_percent_documentation_coverage() -> None:
    """Enforce 100% file, module, class, function, and arg doc coverage across touched files."""
    violations: list[str] = []

    for py_name in (
        "replicate_gh_matrix.py",
        "precommit_matrix.py",
        "test_msdos_ci.py",
        "test_precommit_isolation.py",
    ):
        violations.extend(_audit_python_doc_coverage(REPO_ROOT / py_name))

    for rb_rel in (
        "vagrant/dos_ci_isolation.rb",
        "vagrant/dos_openwatcom_ci.rb",
        "vagrant/test_dos_openwatcom_ci.rb",
    ):
        violations.extend(_audit_ruby_doc_coverage(REPO_ROOT / rb_rel))

    for sh_name in (
        "run_dos_watcom_matrix.sh",
        "build_dos_watcom.sh",
        "build_msvc_wine.sh",
        "build_msvc2005_wine.sh",
    ):
        violations.extend(_audit_shell_doc_coverage(REPO_ROOT / sh_name))

    for cmd_name in (
        "run_dos_watcom_matrix.cmd",
        "build_dos_watcom.cmd",
        "build_all.cmd",
        "build_all_serial.cmd",
        "duplicate_gh_actions.cmd",
        "build_docker_ubuntu.cmd",
        "build_docker_alpine.cmd",
        "build_msvc2005_wine.cmd",
        "build_msvc2026_wine.cmd",
    ):
        violations.extend(_audit_cmd_doc_coverage(REPO_ROOT / cmd_name))

    violations.extend(_audit_ps1_doc_coverage(REPO_ROOT / "build_all_parallel.ps1"))

    for yml_rel in (
        ".github/workflows/c-cmake-ci.yml",
        ".github/workflows/example-caller.yml",
        ".pre-commit-config.yaml",
        ".pre-commit-config.yaml.template",
    ):
        violations.extend(_audit_yaml_doc_coverage(REPO_ROOT / yml_rel, label=yml_rel))

    nl = chr(10)
    assert violations == [], (
        "Documentation coverage violations:" + nl + nl.join(violations)
    )


def test_doc_auditors_detect_missing_docs() -> None:
    """Verify Python, Ruby, Shell, Batch, PowerShell, and YAML doc auditors detect all missing-doc cases."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        nl = chr(10)

        bad_py = root / "bad.py"
        bad_py.write_text(
            nl.join(
                [
                    "class UndocumentedClass:",
                    "    pass",
                    "",
                    "def undoc_fn(x):",
                    "    return x",
                    "",
                    "def partial_fn(a, *var_a, **kw_a):",
                    '    """Doc mentioning only a."""',
                    "    return (a, var_a, kw_a)",
                ]
            )
            + nl,
            encoding="utf-8",
        )
        py_issues = _audit_python_doc_coverage(bad_py)
        assert any("missing module docstring" in i for i in py_issues)
        assert any("class UndocumentedClass missing docstring" in i for i in py_issues)
        assert any("function undoc_fn missing docstring" in i for i in py_issues)
        assert any("missing arg 'var_a'" in i for i in py_issues)
        assert any("missing arg 'kw_a'" in i for i in py_issues)

        bad_rb = root / "bad.rb"
        bad_rb.write_text(
            nl.join(
                [
                    "module UndocMod",
                    "  def undoc_m(alpha)",
                    "    alpha",
                    "  end",
                    "",
                    "  # Incomplete doc without return or param",
                    "  def partial_m(beta, )",
                    "    beta",
                    "  end",
                    "end",
                ]
            )
            + nl,
            encoding="utf-8",
        )
        rb_issues = _audit_ruby_doc_coverage(bad_rb)
        assert any("missing @file header" in i for i in rb_issues)
        assert any("module UndocMod missing doc comment" in i for i in rb_issues)
        assert any("method undoc_m missing YARD doc" in i for i in rb_issues)
        assert any("method partial_m missing @return tag" in i for i in rb_issues)
        assert any("method partial_m missing @param for 'beta'" in i for i in rb_issues)

        bad_sh = root / "bad.sh"
        bad_sh.write_text(
            f"#!/bin/sh{nl}foo() {{{nl}  return 0{nl}}}{nl}", encoding="utf-8"
        )
        sh_issues = _audit_shell_doc_coverage(bad_sh)
        assert any("missing @file/@brief header" in i for i in sh_issues)
        assert any("shell function foo missing @function" in i for i in sh_issues)

        bad_cmd = root / "bad.cmd"
        bad_cmd.write_text(f"@echo off{nl}", encoding="utf-8")
        assert len(_audit_cmd_doc_coverage(bad_cmd)) == 4

        bad_ps1 = root / "bad.ps1"
        bad_ps1.write_text(f"Write-Host 'hi'{nl}", encoding="utf-8")
        assert len(_audit_ps1_doc_coverage(bad_ps1)) == 3

        bad_yml = root / "bad.yml"
        bad_yml.write_text(f"- item1{nl}- item2{nl}", encoding="utf-8")
        yml_issues = _audit_yaml_doc_coverage(bad_yml)
        assert any("failed to parse as YAML mapping" in i for i in yml_issues)
        assert any("missing @file/@brief header" in i for i in yml_issues)


def test_dos_shell_scripts_lifecycle_and_parallel_flags() -> None:
    """Verify shell script signal traps, owner-PID exports, help flags, and Vagrantfile scoping."""
    matrix_sh = REPO_ROOT / "run_dos_watcom_matrix.sh"
    matrix_txt = matrix_sh.read_text(encoding="utf-8")
    assert "trap 'cleanup' EXIT INT TERM HUP" in matrix_txt
    assert 'export DOS_SESSION_OWNER_PID="$$"' in matrix_txt
    assert "DosOpenWatcomCI.run_dos_matrix!" in matrix_txt

    help_res = subprocess.run(
        ["sh", str(matrix_sh), "--help"],
        capture_output=True,
        text=True,
        check=True,
    )
    assert "--parallel-vms" in help_res.stdout
    assert "--serial-vms" in help_res.stdout
    assert "--smoke-vm" in help_res.stdout

    build_sh = (REPO_ROOT / "build_dos_watcom.sh").read_text(encoding="utf-8")
    assert "DosOpenWatcomCI.compile_dos_archs!" in build_sh

    msdos_vf = (REPO_ROOT / "vagrant" / "msdos" / "Vagrantfile").read_text(
        encoding="utf-8"
    )
    freedos_vf = (REPO_ROOT / "vagrant" / "freedos" / "Vagrantfile").read_text(
        encoding="utf-8"
    )
    assert "DosOpenWatcomCI.resolve_vagrant_vm_name" in msdos_vf
    assert "DosOpenWatcomCI.resolve_vagrant_vm_name" in freedos_vf


def test_resolve_msdos_workflow_archs_and_example_caller_schema() -> None:
    """Verify `resolve_msdos_workflow_archs`, pre-commit propagation, and `example-caller.yml` schema."""
    nl = chr(10)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)

        # 1. Explicit environment variable overrides (`MSDOS_ARCHS`, `DOS_MATRIX_ARCH`, default os.environ)
        assert (
            precommit_matrix.resolve_msdos_workflow_archs(
                str(root), environ={"MSDOS_ARCHS": "I386"}
            )
            == "I386"
        )
        assert (
            precommit_matrix.resolve_msdos_workflow_archs(
                str(root), environ={"DOS_MATRIX_ARCH": "I86"}
            )
            == "I86"
        )
        with mock.patch.dict(os.environ, {"MSDOS_ARCHS": "I386"}, clear=False):
            assert precommit_matrix.resolve_msdos_workflow_archs(str(root)) == "I386"

        # 2. Missing .github/workflows directory defaults to "I86,I386"
        assert (
            precommit_matrix.resolve_msdos_workflow_archs(str(root), environ={})
            == "I86,I386"
        )

        # 3. Workflow files with comments, non-YAML files, nested dirs, and `--arch I386`
        wf_dir = root / ".github" / "workflows"
        wf_dir.mkdir(parents=True)
        (wf_dir / "README.txt").write_text("msdos_archs: I86" + nl, encoding="utf-8")
        (wf_dir / "subdir.yml").mkdir()
        (wf_dir / "ci.yml").write_text(
            nl.join(
                [
                    "# msdos_archs: 'I86'",
                    "env:",
                    "  msdos_testing: true",
                    "jobs:",
                    "  test-dos:",
                    "    steps:",
                    "      - run: sh run_dos_watcom_matrix.sh --mode standalone --arch I386",
                ]
            )
            + nl,
            encoding="utf-8",
        )
        assert (
            precommit_matrix.resolve_msdos_workflow_archs(str(root), environ={})
            == "I386"
        )

        # 4. Reusable workflow `msdos_archs:` variants (`I386` then `all`, duplicate tokens, unrecognized fallback)
        (wf_dir / "ci.yml").write_text(
            f'with:{nl}  msdos_archs: "I386"{nl}  msdos_archs: "I386"{nl}  msdos_archs: \'all\'{nl}',
            encoding="utf-8",
        )
        assert (
            precommit_matrix.resolve_msdos_workflow_archs(str(root), environ={})
            == "I386,I86"
        )

        (wf_dir / "ci.yml").write_text(
            f"with:{nl}  msdos_archs: unknown_arch{nl}",
            encoding="utf-8",
        )
        assert (
            precommit_matrix.resolve_msdos_workflow_archs(str(root), environ={})
            == "I86,I386"
        )

        # 5. Propagates workflow-inferred `I386` into `_run_build_job` and `_run_test_job`
        (wf_dir / "ci.yml").write_text(
            f"with:{nl}  msdos_testing: true{nl}  msdos_archs: 'I386'{nl}",
            encoding="utf-8",
        )
        (root / "CMakeLists.txt").write_text(
            "cmake_minimum_required(VERSION 3.15)\n", encoding="utf-8"
        )
        orig_cwd = os.getcwd()
        try:
            os.chdir(root)
            with (
                mock.patch.object(
                    precommit_matrix,
                    "resolve_c_ci_script",
                    side_effect=lambda name: f"/mock/{name}",
                ),
                mock.patch.object(precommit_matrix, "is_tool", return_value=True),
                mock.patch.object(
                    precommit_matrix, "has_msdos_watcom", return_value=True
                ),
                mock.patch.object(precommit_matrix, "run_cmd") as run_mock,
            ):
                base_env = precommit_matrix.prepare_isolated_env(".", base_env={})
                precommit_matrix._run_build_job("msdos", base_env)
                bld_env = run_mock.call_args[1]["env"]
                assert bld_env["MSDOS_ARCHS"] == "I386"

                run_mock.reset_mock()
                precommit_matrix._run_test_job("msdos", base_env)
                tst_cmd = run_mock.call_args[0][0]
                assert tst_cmd[tst_cmd.index("--arch") + 1] == "I386"
        finally:
            os.chdir(orig_cwd)

    # 6. Validate `.github/workflows/example-caller.yml` obeys GitHub Actions reusable-caller schema
    caller_path = REPO_ROOT / ".github" / "workflows" / "example-caller.yml"
    caller_raw = caller_path.read_text(encoding="utf-8")
    caller_wf = yaml.safe_load(caller_raw)
    assert "self-test" in caller_wf["jobs"]
    reusable_job = caller_wf["jobs"]["call-reusable-workflow"]
    assert "uses" in reusable_job
    forbidden_caller_keys = {
        "env",
        "runs-on",
        "steps",
        "defaults",
        "timeout-minutes",
        "continue-on-error",
        "container",
        "services",
        "environment",
        "outputs",
    }
    assert forbidden_caller_keys.isdisjoint(reusable_job.keys())
    assert "toJson(env)" not in caller_raw
    parsed_env_vars = json.loads(reusable_job["with"]["env_vars"])
    assert parsed_env_vars["MY_CUSTOM_VAR"] == "Hello World"
