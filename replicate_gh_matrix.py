#!/usr/bin/env python3
"""Replicate GitHub Actions matrix runs locally.

This script parses a GitHub Actions workflow YAML file to extract the matrix of jobs,
and allows running specific MSVC, Apple Clang, Linux GCC/Clang, MinGW, Cygwin,
WebAssembly Emscripten, or opt-in MS-DOS (OpenWatcom v2 + Bento/QEMU) jobs locally
to replicate CI behavior without needing to push to GitHub.

It handles cross-platform execution intelligently:
- Runs macOS jobs natively on macOS.
- Runs MSVC jobs natively on Windows, or via WINE on Unix-like systems.
- Runs Linux jobs natively on Linux (with automatic clang/gcc fallbacks),
  via Docker on non-Linux systems, or via WSL (Windows Subsystem for Linux) on Windows.
- Runs WebAssembly (Emscripten) jobs via Docker using emscripten/emsdk.
- Runs MinGW cross-compilation jobs via Docker or native tools.
- Runs MS-DOS (4.00, 2.00, 1.25) OpenWatcom v2 jobs when opted in (`msdos_testing: true` or `--msdos`).
- Supports standalone workflow jobs like memory-check (ASAN / Valgrind).
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from typing import Any

import yaml

from precommit_matrix import (
    compute_project_port_base,
    compute_project_slug,
    prepare_isolated_env,
    sanitize_identifier,
)


def _docker_isolation_flags(source_dir: str, job_tag: str) -> list[str]:
    """Build project-prefixed Docker ``--name`` and isolation ``-e`` arguments.

    Args:
        source_dir (str): Path to the CMake project source directory.
        job_tag (str): Short job identifier (e.g., ``"wasm"``, ``"mingw"``, ``"msdos_4_0"``).

    Returns:
        List[str]: CLI flags appended after ``["docker", "run", "--rm"]``.
    """
    proj_name, cwd_hash, slug = compute_project_slug(source_dir)
    port_base = compute_project_port_base(cwd_hash)
    clean_tag = sanitize_identifier(job_tag, fallback="job")[:24]
    container_name = f"{slug}_{clean_tag}_{os.getpid()}"
    return [
        "--name",
        container_name,
        "-e",
        f"C_CI_PROJECT_NAME={proj_name}",
        "-e",
        f"C_CI_CWD_HASH={cwd_hash}",
        "-e",
        f"C_CI_PROJECT_SLUG={slug}",
        "-e",
        f"C_CI_PORT_BASE={port_base}",
        "-e",
        f"C_CI_TEST_PORT={port_base}",
    ]


def _normalize_msdos_jobs(with_cfg: dict[str, Any]) -> list[dict[str, Any]]:
    """Construct parallel MS-DOS matrix job definitions from caller `with` inputs.

    Args:
        with_cfg (Dict[str, Any]): Dictionary of reusable workflow `with` inputs.

    Returns:
        List[Dict[str, Any]]: Normalized MS-DOS matrix job dictionaries.
    """
    raw_versions = with_cfg.get("msdos_versions", "4.0,2.0,1.25")
    if isinstance(raw_versions, list):
        version_items = [str(x).strip() for x in raw_versions if str(x).strip()]
    else:
        ver_str = str(raw_versions).strip() or "4.0,2.0,1.25"
        if ver_str.startswith("["):
            version_items = [
                str(x).strip() for x in json.loads(ver_str) if str(x).strip()
            ]
        elif ver_str == "all":
            version_items = ["freedos", "4.0", "2.0", "1.25"]
        elif ver_str == "msdos":
            version_items = ["4.0", "2.0", "1.25"]
        else:
            version_items = [x.strip() for x in ver_str.split(",") if x.strip()]

    raw_archs = with_cfg.get("msdos_archs", "I86,I386")
    if isinstance(raw_archs, list):
        arch_items = [str(x).strip().upper() for x in raw_archs if str(x).strip()]
    else:
        arch_str = str(raw_archs).strip() or "I86,I386"
        if arch_str.startswith("["):
            arch_items = [
                str(x).strip().upper() for x in json.loads(arch_str) if str(x).strip()
            ]
        elif arch_str.lower() == "all":
            arch_items = ["I86", "I386"]
        else:
            arch_items = [x.strip().upper() for x in arch_str.split(",") if x.strip()]

    archs_csv = ",".join(arch_items)
    canonical = {
        "4.0": ("msdos-4.0", "MS-DOS 4.00"),
        "4.00": ("msdos-4.0", "MS-DOS 4.00"),
        "msdos-4.0": ("msdos-4.0", "MS-DOS 4.00"),
        "msdos-4.00": ("msdos-4.0", "MS-DOS 4.00"),
        "2.0": ("msdos-2.0", "MS-DOS 2.00"),
        "2.00": ("msdos-2.0", "MS-DOS 2.00"),
        "msdos-2.0": ("msdos-2.0", "MS-DOS 2.00"),
        "msdos-2.00": ("msdos-2.0", "MS-DOS 2.00"),
        "1.25": ("msdos-1.25", "MS-DOS 1.25"),
        "msdos-1.25": ("msdos-1.25", "MS-DOS 1.25"),
        "freedos": ("freedos", "FreeDOS 1.3"),
        "freedos-1.3": ("freedos", "FreeDOS 1.3"),
    }

    msdos_jobs: list[dict[str, Any]] = []
    for item in version_items:
        key = item.lower()
        if key not in canonical:
            raise ValueError(f"Unsupported msdos_versions entry: {item}")
        os_target, label = canonical[key]
        msdos_jobs.append(
            {
                "name": f"{label} | OpenWatcom v2 | Static Lib | ANSI | ({archs_csv})",
                "os": "ubuntu-latest",
                "compiler": "openwatcom_msdos",
                "os_target": os_target,
                "archs": archs_csv,
                "build_type": str(with_cfg.get("build_type", "Debug")),
                "project_name": str(with_cfg.get("project_name", "")),
                "auto_test_flag": bool(with_cfg.get("auto_test_flag", True)),
                "cmake_configure_flags": str(with_cfg.get("cmake_configure_flags", "")),
                "msdos_cmake_configure_flags": str(
                    with_cfg.get("msdos_cmake_configure_flags", "")
                ),
                "cmake_build_flags": str(with_cfg.get("cmake_build_flags", "")),
                "disable_env_inheritance": bool(
                    with_cfg.get("disable_env_inheritance", False)
                ),
                "bento_repo": str(with_cfg.get("bento_repo", "SamuelMarks/bento")),
                "bento_ref": str(with_cfg.get("bento_ref", "multi-os-qemu-aarch64")),
            }
        )
    return msdos_jobs


def _parse_bool_flag(value: Any, default: bool = False) -> bool:
    """Coerce a YAML boolean or string representation into a Python bool.

    Args:
        value (Any): Raw YAML input value.
        default (bool): Fallback boolean when `value` is None. Defaults to False.

    Returns:
        bool: Parsed boolean value.
    """
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    return str(value).strip().lower() in ("1", "true", "yes", "on")


def load_matrix(
    yaml_path: str, enable_msdos: bool | None = None
) -> list[dict[str, Any]]:
    """Load the GitHub Actions workflow YAML and extract matrix jobs.

    If yaml_path is a calling workflow (e.g., ci.yml) that invokes c-cmake-ci.yml,
    it resolves c-cmake-ci.yml and adds both the reusable matrix jobs, opt-in MS-DOS
    jobs (only when `msdos_testing: true` or `enable_msdos=True`), and any standalone
    jobs (like memory-check).

    Args:
        yaml_path (str): The file path to the GitHub Actions workflow YAML file.
        enable_msdos (Optional[bool]): Optional CLI override (`True` forces MS-DOS jobs on,
            `False` forces MS-DOS jobs off, `None` respects workflow `msdos_testing`).

    Returns:
        List[Dict[str, Any]]: A list of dictionaries representing jobs to run.
    """
    with open(yaml_path, "r", encoding="utf-8") as f:
        workflow = yaml.safe_load(f) or {}

    jobs_dict = workflow.get("jobs", {})
    supported_jobs: list[dict[str, Any]] = []
    caller_with: dict[str, Any] = {}
    for job_data in jobs_dict.values():
        if isinstance(job_data, dict) and isinstance(job_data.get("with"), dict):
            caller_with.update(job_data["with"])

    # Check if yaml_path is directly c-cmake-ci.yml
    if "build-and-test" in jobs_dict:
        matrix_includes = [
            dict(item)
            for item in (
                jobs_dict["build-and-test"]
                .get("strategy", {})
                .get("matrix", {})
                .get("include", [])
            )
        ]
        supported_jobs.extend(matrix_includes)
        extra_cmake_flags = str(caller_with.get("cmake_configure_flags", ""))
        if extra_cmake_flags:
            for job in supported_jobs:
                job["cmake_configure_flags"] = extra_cmake_flags
        should_msdos = (
            enable_msdos
            if enable_msdos is not None
            else _parse_bool_flag(caller_with.get("msdos_testing"), default=False)
        )
        if should_msdos:
            supported_jobs.extend(_normalize_msdos_jobs(caller_with))
        return supported_jobs

    # Otherwise, it might be a caller workflow (e.g., .github/workflows/ci.yml)
    # Check for references to c-cmake-ci.yml
    shared_ci_candidates = [
        os.path.join(
            os.path.dirname(__file__), ".github", "workflows", "c-cmake-ci.yml"
        ),
        os.path.expanduser("~/repos/c-ci/.github/workflows/c-cmake-ci.yml"),
    ]
    shared_ci_path = None
    for cand in shared_ci_candidates:
        if os.path.exists(cand):
            shared_ci_path = cand
            break

    if shared_ci_path:
        with open(shared_ci_path, "r", encoding="utf-8") as f:
            shared_wf = yaml.safe_load(f) or {}
        matrix_includes = [
            dict(item)
            for item in (
                shared_wf.get("jobs", {})
                .get("build-and-test", {})
                .get("strategy", {})
                .get("matrix", {})
                .get("include", [])
            )
        ]
        supported_jobs.extend(matrix_includes)

    extra_cmake_flags = str(caller_with.get("cmake_configure_flags", ""))
    if extra_cmake_flags:
        for job in supported_jobs:
            job["cmake_configure_flags"] = extra_cmake_flags

    should_msdos = (
        enable_msdos
        if enable_msdos is not None
        else _parse_bool_flag(caller_with.get("msdos_testing"), default=False)
    )
    if should_msdos:
        supported_jobs.extend(_normalize_msdos_jobs(caller_with))

    # Also detect standalone jobs like memory-check
    for job_id, job_data in jobs_dict.items():
        if job_id == "build":
            continue
        if job_id == "memory-check":
            supported_jobs.append(
                {
                    "name": "memory-check (ASAN & Valgrind)",
                    "type": "memory-check",
                    "os": "ubuntu-latest",
                    "compiler": "gcc",
                }
            )
        elif isinstance(job_data, dict) and "steps" in job_data:
            supported_jobs.append(
                {
                    "name": f"standalone job: {job_id}",
                    "type": "standalone",
                    "job_id": job_id,
                    "os": job_data.get("runs-on", "ubuntu-latest"),
                }
            )

    return supported_jobs


def print_jobs(jobs: list[dict[str, Any]]) -> None:
    """Print the list of available jobs to the console.

    Args:
        jobs (List[Dict[str, Any]]): A list of dictionaries containing job configurations.
    """
    print(
        "Available Matrix Jobs (MSVC, AppleClang, Linux GCC/Clang, MinGW, Cygwin, WebAssembly, Opt-in MS-DOS):"
    )
    print("-" * 70)
    for i, job in enumerate(jobs):
        print(f"[{i}] {job.get('name')}")
    print("-" * 70)


def _run_emscripten_in_docker(job: dict[str, Any], source_dir: str) -> None:
    """Run a WebAssembly / Emscripten job inside an emscripten/emsdk Docker container.

    Args:
        job (Dict[str, Any]): Dictionary containing job configurations.
        source_dir (str): Path to the source directory to build.
    """
    print(f"Replicating Job in Docker (Emscripten): {job.get('name')}")
    if not shutil.which("docker"):
        print("Error: 'docker' is required but not found in PATH.")
        sys.exit(1)

    docker_check = subprocess.run(
        ["docker", "info"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if docker_check.returncode != 0:
        print("Docker daemon not running; skipping")
        return

    build_type = "Debug"
    shared = str(job.get("shared", "OFF"))
    lto = str(job.get("lto", "OFF"))
    charset = str(job.get("charset", "ANSI"))
    thread = str(job.get("thread", "ON"))
    deps = str(job.get("deps", "FETCHCONTENT"))

    build_dir_name = "build_wasm_docker"
    container_src = "/workspace"
    container_build = f"/workspace/{build_dir_name}"
    proj_name = os.path.basename(os.path.abspath(source_dir)).replace("-", "_").upper()

    cmake_args = [
        "emcmake",
        "cmake",
        "-S",
        container_src,
        "-B",
        container_build,
        f"-DCMAKE_BUILD_TYPE={build_type}",
        f"-DBUILD_SHARED_LIBS={shared}",
        f"-DCMAKE_INTERPROCEDURAL_OPTIMIZATION={lto}",
        f"-DCDD_CHARSET={charset}",
        f"-DCDD_THREADING={thread}",
        f"-DCDD_DEPS={deps}",
        "-DBUILD_TESTING=ON",
        f"-D{proj_name}_BUILD_TESTING=ON",
    ]
    if job.get("cmake_configure_flags"):
        import shlex

        cmake_args.extend(shlex.split(job["cmake_configure_flags"]))

    extra_mounts: list[str] = []
    setup_steps: list[str] = []
    parent_dir = os.path.dirname(os.path.abspath(source_dir))
    for dep in [
        "cdd-c",
        "c-fs",
        "c-abstract-http",
        "c89stringutils",
        "c-str-span",
        "greatest",
        "parson",
        "sqlite3",
    ]:
        dep_path = os.path.join(parent_dir, dep)
        if os.path.isdir(dep_path):
            extra_mounts.extend(["-v", f"{dep_path}:/{dep}"])
    user_vcpkg = os.path.expanduser("~/repos/vcpkg")
    if deps == "VCPKG":
        setup_steps.append(
            "if ! which autoconf >/dev/null 2>&1; then apt-get update -yqq && apt-get install -yqq autoconf automake libtool; fi"
        )
        if os.path.exists(
            os.path.join(user_vcpkg, "scripts", "buildsystems", "vcpkg.cmake")
        ):
            extra_mounts.extend(["-v", f"{user_vcpkg}:/vcpkg"])
            cmake_args.append(
                "-DCMAKE_TOOLCHAIN_FILE=/vcpkg/scripts/buildsystems/vcpkg.cmake"
            )
        else:
            cmake_args.append(
                "-DCMAKE_TOOLCHAIN_FILE=/workspace/vcpkg/scripts/buildsystems/vcpkg.cmake"
            )

    all_steps = setup_steps + [
        " ".join(cmake_args),
        f"cmake --build {container_build} --config {build_type}",
        f"cd {container_build} && ctest -C {build_type} --output-on-failure",
    ]
    cmd_str = " && ".join(all_steps)

    docker_cmd = (
        ["docker", "run", "--rm"]
        + _docker_isolation_flags(source_dir, "wasm")
        + [
            "-v",
            f"{os.path.abspath(source_dir)}:{container_src}",
        ]
        + extra_mounts
        + [
            "-w",
            container_src,
            "emscripten/emsdk:latest",
            "sh",
            "-c",
            cmd_str,
        ]
    )

    print(f"\n> Executing Docker command:\n{' '.join(docker_cmd)}")
    res = subprocess.run(docker_cmd, check=False)
    if res.returncode != 0:
        print("\nEmscripten Docker execution failed!")
        sys.exit(res.returncode)
    else:
        print("\nAll tests passed successfully in Docker (Emscripten)!")


def _run_linux_in_docker(
    job: dict[str, Any], source_dir: str, run_valgrind: bool = True
) -> None:
    """Run a Linux CI job inside a Docker container.

    Args:
        job (Dict[str, Any]): Dictionary containing job configurations.
        source_dir (str): Path to the source directory to build.
        run_valgrind (bool): Whether to execute Valgrind memory tests. Defaults to True.
    """
    print(f"Replicating Job in Docker: {job.get('name')}")
    if not shutil.which("docker"):
        print("Error: 'docker' is required but not found in PATH.")
        sys.exit(1)

    docker_check = subprocess.run(
        ["docker", "info"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if docker_check.returncode != 0:
        print("Docker socket not running; skipping")
        return

    build_type = "Debug"
    shared = str(job.get("shared", "OFF"))
    lto = str(job.get("lto", "OFF"))
    charset = str(job.get("charset", "UNICODE"))
    thread = str(job.get("thread", "ON"))
    deps = str(job.get("deps", "FETCHCONTENT"))
    compiler = str(job.get("compiler", "gcc"))

    job_slug = (
        f"{compiler}_{job.get('shared', 'off')}_{job.get('deps', 'fetch')}".lower()
    )
    build_dir_name = f"build_docker_{job_slug}"
    container_src = "/workspace"
    container_build = f"/workspace/{build_dir_name}"

    proj_name = os.path.basename(os.path.abspath(source_dir)).replace("-", "_").upper()
    cc = compiler
    cxx = "clang++" if cc == "clang" else "g++"

    cmake_args = [
        "cmake",
        "-S",
        container_src,
        "-B",
        container_build,
        f"-DCMAKE_BUILD_TYPE={build_type}",
        f"-DBUILD_SHARED_LIBS={shared}",
        f"-DCMAKE_INTERPROCEDURAL_OPTIMIZATION={lto}",
        f"-DCDD_CHARSET={charset}",
        f"-DCDD_THREADING={thread}",
        f"-DCDD_DEPS={deps}",
        "-DBUILD_TESTING=ON",
        f"-D{proj_name}_BUILD_TESTING=ON",
        f"-DCMAKE_C_COMPILER={cc}",
        f"-DCMAKE_CXX_COMPILER={cxx}",
    ]

    os_name = str(job.get("os", ""))
    is_alpine = os_name.startswith("alpine")

    img_check = subprocess.run(
        ["docker", "image", "inspect", "c-ci-ubuntu:latest"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    has_local_image = (img_check.returncode == 0) and not is_alpine

    setup_steps = []
    if is_alpine:
        image = "alpine:latest"
        setup_steps.append(
            "apk add --no-cache cmake build-base clang dos2unix sqlite-dev valgrind linux-headers bash git curl zip unzip tar pkgconfig"
        )
    elif has_local_image:
        image = "c-ci-ubuntu:latest"
    else:
        image = "ubuntu:24.04"
        setup_steps.append(
            "apt-get update -yqq && apt-get install -yqq build-essential cmake clang gcc g++ dos2unix libsqlite3-dev git curl zip unzip tar pkg-config valgrind"
        )

    extra_mounts = []
    parent_dir = os.path.dirname(os.path.abspath(source_dir))
    for dep in [
        "cdd-c",
        "c-fs",
        "c-abstract-http",
        "c89stringutils",
        "c-str-span",
        "greatest",
        "parson",
        "sqlite3",
    ]:
        dep_path = os.path.join(parent_dir, dep)
        if os.path.isdir(dep_path):
            extra_mounts.extend(["-v", f"{dep_path}:/{dep}"])
    user_vcpkg = os.path.expanduser("~/repos/vcpkg")
    if deps == "VCPKG":
        setup_steps.append(
            "if ! which autoconf >/dev/null 2>&1; then apt-get update -yqq && apt-get install -yqq autoconf automake libtool; fi"
        )
        if os.path.exists(
            os.path.join(user_vcpkg, "scripts", "buildsystems", "vcpkg.cmake")
        ):
            extra_mounts.extend(["-v", f"{user_vcpkg}:/vcpkg"])
            cmake_args.append(
                "-DCMAKE_TOOLCHAIN_FILE=/vcpkg/scripts/buildsystems/vcpkg.cmake"
            )
        else:
            setup_steps.append(
                "if [ ! -d /workspace/vcpkg ]; then "
                "git clone https://github.com/offscale/vcpkg.git -b project0 /workspace/vcpkg && "
                "/workspace/vcpkg/bootstrap-vcpkg.sh; "
                "fi"
            )
            cmake_args.append(
                "-DCMAKE_TOOLCHAIN_FILE=/workspace/vcpkg/scripts/buildsystems/vcpkg.cmake"
            )

    build_cmd = f"cmake --build {container_build} --config {build_type} --parallel 4"
    test_cmd = f"cd {container_build} && ctest -C {build_type} --output-on-failure"

    all_commands = setup_steps + [" ".join(cmake_args), build_cmd, test_cmd]

    if run_valgrind:
        valgrind_cmd = f"cd {container_build} && ctest -T memcheck --output-on-failure"
        all_commands.append(valgrind_cmd)

    cmd_str = " && ".join(all_commands)

    docker_cmd = (
        ["docker", "run", "--rm"]
        + _docker_isolation_flags(source_dir, f"linux_{job_slug}")
        + [
            "-v",
            f"{os.path.abspath(source_dir)}:{container_src}",
        ]
        + extra_mounts
        + [
            "-w",
            container_src,
            image,
            "sh",
            "-c",
            cmd_str,
        ]
    )

    print(f"\n> Executing Docker command:\n{' '.join(docker_cmd)}")
    res = subprocess.run(docker_cmd, check=False)
    if res.returncode != 0:
        print("\nDocker execution failed!")
        sys.exit(res.returncode)
    else:
        print("\nAll tests passed successfully in Docker!")


def _run_memory_check_in_docker(job: dict[str, Any], source_dir: str) -> None:
    """Run memory-check (ASAN & Valgrind) inside Docker.

    Args:
        job (Dict[str, Any]): Dictionary containing job configurations.
        source_dir (str): Path to the source directory to build.
    """
    print("Replicating Memory-Check (ASAN & Valgrind) in Docker")
    if not shutil.which("docker"):
        print("Error: 'docker' is required but not found in PATH.")
        sys.exit(1)

    docker_check = subprocess.run(
        ["docker", "info"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if docker_check.returncode != 0:
        print("Docker socket not running; skipping")
        return

    container_src = "/workspace"
    img_check = subprocess.run(
        ["docker", "image", "inspect", "c-ci-ubuntu:latest"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    image = "c-ci-ubuntu:latest" if img_check.returncode == 0 else "ubuntu:24.04"
    pkg_cmd = (
        ""
        if img_check.returncode == 0
        else "apt-get update -yqq && apt-get install -yqq build-essential cmake clang gcc g++ dos2unix libsqlite3-dev git valgrind && "
    )

    cmd_str = (
        f"{pkg_cmd}"
        "rm -rf /workspace/build_asan_docker && "
        "cmake -S /workspace -B /workspace/build_asan_docker -DCMAKE_BUILD_TYPE=Debug -DCDD_DEPS=FETCHCONTENT -DC_CDD_USE_ASAN=ON -DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ && "
        "cmake --build /workspace/build_asan_docker --parallel 4 && "
        "cd /workspace/build_asan_docker && ctest --output-on-failure"
    )

    extra_mounts: list[str] = []
    docker_cmd = (
        ["docker", "run", "--rm"]
        + _docker_isolation_flags(source_dir, "asan_memcheck")
        + [
            "-v",
            f"{os.path.abspath(source_dir)}:{container_src}",
        ]
        + extra_mounts
        + [
            "-w",
            container_src,
            image,
            "sh",
            "-c",
            cmd_str,
        ]
    )

    print(f"\n> Executing Docker command:\n{' '.join(docker_cmd)}")
    res = subprocess.run(docker_cmd, check=False)
    if res.returncode != 0:
        print("\nMemory-check (ASAN) failed!")
        sys.exit(res.returncode)
    else:
        print("\nMemory-check passed successfully!")


def _run_mingw_in_docker(job: dict[str, Any], source_dir: str) -> None:
    """Run MinGW cross-compilation inside Docker with x86_64-w64-mingw32-gcc and wine.

    Args:
        job (Dict[str, Any]): Dictionary containing job configurations.
        source_dir (str): Path to the source directory to build.
    """
    print(f"Replicating MinGW Job in Docker: {job.get('name')}")
    if not shutil.which("docker"):
        print("Error: 'docker' is required but not found in PATH.")
        sys.exit(1)

    build_type = "Debug"
    shared = str(job.get("shared", "OFF"))
    lto = str(job.get("lto", "OFF"))
    charset = str(job.get("charset", "UNICODE"))
    thread = str(job.get("thread", "ON"))
    deps = str(job.get("deps", "FETCHCONTENT"))

    build_dir_name = "build_docker_mingw"
    container_src = "/workspace"
    container_build = f"/workspace/{build_dir_name}"
    proj_name = os.path.basename(os.path.abspath(source_dir)).replace("-", "_").upper()

    img_check = subprocess.run(
        ["docker", "image", "inspect", "c-ci-ubuntu:latest"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    image = "c-ci-ubuntu:latest" if img_check.returncode == 0 else "ubuntu:24.04"

    pkg_cmd = (
        ""
        if img_check.returncode == 0
        else "apt-get update -yqq && apt-get install -yqq gcc-mingw-w64-x86-64 g++-mingw-w64-x86-64 wine wine64 && "
    )
    extra_mounts = []
    user_vcpkg = os.path.expanduser("~/repos/vcpkg")
    if deps == "VCPKG" and os.path.exists(
        os.path.join(user_vcpkg, "scripts", "buildsystems", "vcpkg.cmake")
    ):
        extra_mounts.extend(["-v", f"{user_vcpkg}:/vcpkg"])

    cmake_args = [
        "cmake",
        "-S",
        container_src,
        "-B",
        container_build,
        f"-DCMAKE_BUILD_TYPE={build_type}",
        f"-DBUILD_SHARED_LIBS={shared}",
        f"-DCMAKE_INTERPROCEDURAL_OPTIMIZATION={lto}",
        f"-DCDD_CHARSET={charset}",
        f"-DCDD_THREADING={thread}",
        f"-DCDD_DEPS={deps}",
        "-DBUILD_TESTING=ON",
        f"-D{proj_name}_BUILD_TESTING=ON",
        "-DCMAKE_SYSTEM_NAME=Windows",
        "-DCMAKE_SYSTEM_PROCESSOR=x86_64",
        "-DTARGET_ARCH=AMD64",
        "-DCMAKE_C_COMPILER=x86_64-w64-mingw32-gcc",
        "-DCMAKE_CXX_COMPILER=x86_64-w64-mingw32-g++",
        "-DCMAKE_CROSSCOMPILING_EMULATOR=wine",
    ]

    build_cmd = f"cmake --build {container_build} --config {build_type} --parallel 4"
    test_cmd = f"cd {container_build} && ctest -C {build_type} --output-on-failure"

    cmd_str = f"{pkg_cmd}{' '.join(cmake_args)} && {build_cmd} && {test_cmd}"

    docker_cmd = (
        ["docker", "run", "--rm"]
        + _docker_isolation_flags(source_dir, "mingw")
        + [
            "-v",
            f"{os.path.abspath(source_dir)}:{container_src}",
        ]
        + extra_mounts
        + [
            "-w",
            container_src,
            image,
            "sh",
            "-c",
            cmd_str,
        ]
    )

    print(f"\n> Executing Docker command:\n{' '.join(docker_cmd)}")
    res = subprocess.run(docker_cmd, check=False)
    if res.returncode != 0:
        print("\nMinGW Docker execution failed!")
        sys.exit(res.returncode)
    else:
        print("\nMinGW tests passed successfully in Docker!")


def _run_linux_in_wsl(job: dict[str, Any], source_dir: str) -> None:
    """Run a Linux CI job using Windows Subsystem for Linux (WSL).

    Args:
        job (Dict[str, Any]): Dictionary containing job configurations.
        source_dir (str): Path to the source directory to build.
    """
    print(f"Replicating Job in WSL: {job.get('name')}")
    if not shutil.which("wsl"):
        print("Error: 'wsl' is required but not found in PATH.")
        sys.exit(1)

    build_type = "Debug"
    shared = str(job.get("shared", "OFF"))
    lto = str(job.get("lto", "OFF"))
    charset = str(job.get("charset", "UNICODE"))
    thread = str(job.get("thread", "ON"))
    deps = str(job.get("deps", "FETCHCONTENT"))
    compiler = str(job.get("compiler", "gcc"))

    job_slug = (
        f"{compiler}_{job.get('shared', 'off')}_{job.get('deps', 'fetch')}".lower()
    )
    build_dir_name = f"build_wsl_{job_slug}"

    proj_name = os.path.basename(os.path.abspath(source_dir)).replace("-", "_").upper()
    cc = compiler
    cxx = "clang++" if cc == "clang" else "g++"

    cmake_args = [
        "cmake",
        "-S",
        ".",
        "-B",
        build_dir_name,
        f"-DCMAKE_BUILD_TYPE={build_type}",
        f"-DBUILD_SHARED_LIBS={shared}",
        f"-DCMAKE_INTERPROCEDURAL_OPTIMIZATION={lto}",
        f"-DCDD_CHARSET={charset}",
        f"-DCDD_THREADING={thread}",
        f"-DCDD_DEPS={deps}",
        "-DBUILD_TESTING=ON",
        f"-D{proj_name}_BUILD_TESTING=ON",
        f"-DCMAKE_C_COMPILER={cc}",
        f"-DCMAKE_CXX_COMPILER={cxx}",
    ]

    build_args = [
        "cmake",
        "--build",
        build_dir_name,
        "--config",
        build_type,
        "--parallel",
        "4",
    ]
    ctest_args = ["ctest", "-C", build_type, "--output-on-failure"]

    cmd_str = (
        " ".join(cmake_args)
        + " && "
        + " ".join(build_args)
        + " && "
        + f"cd {build_dir_name} && "
        + " ".join(ctest_args)
    )

    wsl_cmd = ["wsl", "--exec", "bash", "-c", cmd_str]

    print(f"\n> Executing WSL command:\n{' '.join(wsl_cmd)}")
    res = subprocess.run(wsl_cmd, cwd=source_dir, check=False)
    if res.returncode != 0:
        print("\nWSL execution failed!")
        sys.exit(res.returncode)
    else:
        print("\nAll tests passed successfully in WSL!")


def _resolve_bento_checkout(source_dir: str, c_ci_dir: str) -> str | None:
    """Locate a local `bento` repository checkout containing `msdos-builder.sh`.

    Args:
        source_dir (str): Path to the C project source directory.
        c_ci_dir (str): Path to the `c-ci` repository directory.

    Returns:
        Optional[str]: Absolute path to the `bento` directory if found, else None.
    """
    abs_src = os.path.abspath(source_dir)
    candidates = [
        os.environ.get("BENTO_DIR", ""),
        os.path.join(os.path.dirname(c_ci_dir), "bento"),
        os.path.join(os.path.dirname(abs_src), "bento"),
        os.path.expanduser("~/repos/bento"),
    ]
    for cand in candidates:
        if cand and os.path.isfile(os.path.join(cand, "msdos-builder.sh")):
            return os.path.abspath(cand)
    return None


def _run_msdos_job(job: dict[str, Any], source_dir: str) -> None:
    """Execute an OpenWatcom v2 + Bento/QEMU MS-DOS job natively or via Docker.

    Args:
        job (Dict[str, Any]): Normalized MS-DOS job dictionary.
        source_dir (str): Path to the CMake project source directory.
    """
    print(f"Replicating MS-DOS Job: {job.get('name')}")
    c_ci_dir = os.path.dirname(os.path.abspath(__file__))
    matrix_script = os.path.join(c_ci_dir, "run_dos_watcom_matrix.sh")
    if not os.path.isfile(matrix_script):
        alt_c_ci = os.path.expanduser("~/repos/c-ci")
        if os.path.isfile(os.path.join(alt_c_ci, "run_dos_watcom_matrix.sh")):
            c_ci_dir = alt_c_ci
            matrix_script = os.path.join(alt_c_ci, "run_dos_watcom_matrix.sh")
        else:
            print("Error: Could not locate run_dos_watcom_matrix.sh")
            sys.exit(1)

    os_target = str(job.get("os_target", "msdos-4.0"))
    archs = str(job.get("archs", "I86,I386"))
    bento_dir = _resolve_bento_checkout(source_dir, c_ci_dir)
    abs_source = os.path.abspath(source_dir)

    has_qemu = bool(
        shutil.which("qemu-system-i386") or shutil.which("qemu-system-x86_64")
    )
    has_host_disk_tools = (
        sys.platform == "darwin" and bool(shutil.which("hdiutil"))
    ) or (bool(shutil.which("mcopy")) and bool(shutil.which("nasm")))
    can_run_natively = (
        bool(bento_dir)
        and has_qemu
        and has_host_disk_tools
        and bool(shutil.which("sh"))
        and bool(shutil.which("ruby"))
        and bool(shutil.which("cmake"))
    )

    if can_run_natively and bento_dir is not None:
        env = prepare_isolated_env(abs_source)
        env["DOS_BUILD_TYPE"] = str(job.get("build_type", "Debug"))
        env["DOS_PROJECT_NAME"] = str(job.get("project_name", ""))
        env["DOS_AUTO_TEST_FLAG"] = (
            "true" if job.get("auto_test_flag", True) else "false"
        )
        env["DOS_CMAKE_CONFIGURE_FLAGS"] = str(job.get("cmake_configure_flags", ""))
        env["DOS_MSDOS_CMAKE_CONFIGURE_FLAGS"] = str(
            job.get("msdos_cmake_configure_flags", "")
        )
        env["DOS_CMAKE_BUILD_FLAGS"] = str(job.get("cmake_build_flags", ""))
        env["DOS_DISABLE_ENV_INHERITANCE"] = (
            "true" if job.get("disable_env_inheritance", False) else "false"
        )

        cmd = [
            "sh",
            matrix_script,
            "--mode",
            "standalone",
            "--os",
            os_target,
            "--arch",
            archs,
            "--bento-dir",
            bento_dir,
            "--project",
            abs_source,
        ]
        print(f"\n> Executing MS-DOS standalone runner:\n{' '.join(cmd)}")
        res = subprocess.run(cmd, env=env, check=False)
        if res.returncode != 0:
            print("\nMS-DOS execution failed!")
            sys.exit(res.returncode)
        print("\nAll MS-DOS tests passed successfully!")
        return

    if shutil.which("docker"):
        docker_check = subprocess.run(
            ["docker", "info"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if docker_check.returncode == 0:
            bento_repo = str(job.get("bento_repo", "SamuelMarks/bento"))
            bento_ref = str(job.get("bento_ref", "multi-os-qemu-aarch64"))
            mounts = [
                "-v",
                f"{abs_source}:/workspace",
                "-v",
                f"{c_ci_dir}:/c-ci",
            ]
            if bento_dir:
                mounts.extend(["-v", f"{bento_dir}:/bento"])
                bento_setup = "true"
            else:
                bento_setup = (
                    f"git clone --depth 1 --branch {bento_ref} "
                    f"https://github.com/{bento_repo}.git /bento"
                )

            docker_script = (
                "apt-get update -yqq && "
                "apt-get install -yqq --no-install-recommends "
                "qemu-system-x86 qemu-utils mtools dosfstools nasm unzip xz-utils "
                "ruby cmake curl ca-certificates git && "
                f"{bento_setup} && "
                f"sh /c-ci/run_dos_watcom_matrix.sh --mode standalone "
                f"--os {os_target} --arch {archs} --bento-dir /bento --project /workspace"
            )
            docker_cmd = (
                ["docker", "run", "--rm"]
                + _docker_isolation_flags(abs_source, f"msdos_{os_target}")
                + mounts
                + [
                    "-e",
                    f"DOS_BUILD_TYPE={job.get('build_type', 'Debug')}",
                    "-e",
                    f"DOS_CMAKE_CONFIGURE_FLAGS={job.get('cmake_configure_flags', '')}",
                    "-e",
                    f"DOS_MSDOS_CMAKE_CONFIGURE_FLAGS={job.get('msdos_cmake_configure_flags', '')}",
                    "ubuntu:24.04",
                    "sh",
                    "-c",
                    docker_script,
                ]
            )
            print(f"\n> Executing MS-DOS Docker command:\n{' '.join(docker_cmd)}")
            res = subprocess.run(docker_cmd, check=False)
            if res.returncode != 0:
                print("\nMS-DOS Docker execution failed!")
                sys.exit(res.returncode)
            print("\nAll MS-DOS tests passed successfully in Docker!")
            return

    print(
        "Error: MS-DOS replication requires either native QEMU+Ruby+CMake+bento "
        "(plus hdiutil on macOS or mtools+nasm on Linux/Windows) or a running Docker daemon."
    )
    sys.exit(1)


def run_job(
    job: dict[str, Any],
    source_dir: str,
    use_wsl: bool = False,
    run_valgrind: bool = True,
) -> None:
    """Run a specific job locally by constructing and executing CMake commands.

    Args:
        job (Dict[str, Any]): Dictionary containing job configurations.
        source_dir (str): Path to the source directory to build.
        use_wsl (bool): Whether to run Linux jobs under WSL. Defaults to False.
        run_valgrind (bool): Whether to execute Valgrind memory checks. Defaults to True.
    """
    if job.get("type") == "memory-check":
        _run_memory_check_in_docker(job, source_dir)
        return

    os_name = str(job.get("os", ""))
    compiler = str(job.get("compiler", ""))

    if compiler == "emscripten":
        _run_emscripten_in_docker(job, source_dir)
        return

    if compiler == "openwatcom_msdos":
        _run_msdos_job(job, source_dir)
        return

    host_os = sys.platform

    if compiler == "mingw":
        if host_os == "win32" or (
            shutil.which("x86_64-w64-mingw32-gcc") and shutil.which("wine")
        ):
            pass
        else:
            _run_mingw_in_docker(job, source_dir)
            return

    if compiler == "cygwin" and host_os != "win32":
        print(f"Skipping Cygwin job: {job.get('name')} (requires Windows/Cygwin host)")
        return

    deps = job.get("deps", "FETCHCONTENT")
    if (
        compiler == "msvc"
        and os_name.startswith("windows")
        and deps == "VCPKG"
        and host_os != "win32"
    ):
        print(
            f"Skipping MSVC Vcpkg job: {job.get('name')} (vcpkg with MSVC requires Windows host)"
        )
        return

    is_msvc = compiler == "msvc" and os_name.startswith("windows")
    is_apple_clang = compiler == "clang" and os_name.startswith("macos")
    is_linux = os_name.startswith(("ubuntu", "alpine")) and compiler in (
        "gcc",
        "clang",
    )

    # Delegate Linux jobs to Docker or WSL if we are not on a Linux host
    if is_linux and host_os != "linux":
        if host_os == "win32" and use_wsl:
            _run_linux_in_wsl(job, source_dir)
        else:
            _run_linux_in_docker(job, source_dir, run_valgrind=run_valgrind)
        return

    # Prevent macOS jobs from running on non-macOS hosts
    if is_apple_clang and host_os != "darwin":
        print(f"Skipping Job: {job.get('name')} (macOS jobs require a macOS host)")
        return

    print(f"Replicating Job: {job.get('name')}")

    build_type = "Debug"
    shared = str(job.get("shared", "OFF"))
    lto = str(job.get("lto", "OFF"))
    charset = str(job.get("charset", "UNICODE"))
    thread = str(job.get("thread", "ON"))
    deps = str(job.get("deps", "FETCHCONTENT"))

    rtc = str(job.get("rtc", "OFF"))
    crt = str(job.get("crt", "MultiThreadedDLL"))

    is_mingw = compiler == "mingw"
    if is_msvc:
        build_dir_name = (
            "build_local_msvc_native" if host_os == "win32" else "build_local_msvc_wine"
        )
    elif is_mingw:
        build_dir_name = "build_local_mingw"
    elif is_apple_clang:
        build_dir_name = "build_local_apple_clang"
    else:
        build_dir_name = f"build_local_linux_{compiler}"

    build_dir = os.path.abspath(os.path.join(source_dir, build_dir_name))
    if os.path.exists(build_dir):
        import time

        for _ in range(5):
            try:
                shutil.rmtree(build_dir)
                break
            except OSError:
                time.sleep(1)
    env = prepare_isolated_env(source_dir)

    cmake_args = [
        "cmake",
        "-S",
        source_dir,
        "-B",
        build_dir,
        f"-DCMAKE_BUILD_TYPE={build_type}",
        f"-DBUILD_SHARED_LIBS={shared}",
        f"-DCMAKE_INTERPROCEDURAL_OPTIMIZATION={lto}",
        f"-DCDD_CHARSET={charset}",
        f"-DCDD_THREADING={thread}",
        f"-DCDD_DEPS={deps}",
        "-DBUILD_TESTING=ON",
    ]

    proj_name = os.path.basename(os.path.abspath(source_dir)).replace("-", "_").upper()
    cmake_args.append(f"-D{proj_name}_BUILD_TESTING=ON")
    for dep, dname in [
        ("PARSON", "parson"),
        ("C-ABSTRACT-HTTP", "c-abstract-http"),
        ("C89STRINGUTILS", "c89stringutils"),
        ("CDD-C", "cdd-c"),
        ("CDD_C", "cdd-c"),
        ("C-STR-SPAN", "c-str-span"),
        ("C_STR_SPAN", "c-str-span"),
        ("C-ORM", "c-orm"),
        ("CFS", "c-fs"),
    ]:
        cand = os.path.abspath(os.path.join(source_dir, "..", dname))
        if os.path.exists(cand):
            cmake_args.append(f"-DFETCHCONTENT_SOURCE_DIR_{dep}={cand}")

    if job.get("cmake_configure_flags"):
        import shlex

        cmake_args.extend(shlex.split(job["cmake_configure_flags"]))
    user_vcpkg_toolchain = os.path.expanduser(
        "~/repos/vcpkg/scripts/buildsystems/vcpkg.cmake"
    )
    if deps == "VCPKG" and os.path.exists(user_vcpkg_toolchain):
        cmake_args.append(f"-DCMAKE_TOOLCHAIN_FILE={user_vcpkg_toolchain}")

    if is_msvc:
        if host_os == "win32":
            if not shutil.which("cl"):
                print("Warning: cl.exe not found in PATH.")
            cmake_args.extend(
                [
                    "-DCMAKE_C_COMPILER=cl",
                    "-DCMAKE_CXX_COMPILER=cl",
                    f"-DCDD_MSVC_RTC={rtc}",
                    f"-DCMAKE_MSVC_RUNTIME_LIBRARY={crt}",
                ]
            )
        else:
            msvc_wine_path = os.environ.get("MSVC_WINE_PATH")
            if not msvc_wine_path:
                candidates = [
                    os.path.join(os.path.expanduser("~"), "my_msvc"),
                    os.path.join(os.path.expanduser("~"), "my_msvc", "opt", "msvc"),
                    "/opt/msvc",
                ]
                for candidate in candidates:
                    if os.path.exists(
                        os.path.join(candidate, "bin", "x64", "cl")
                    ) or os.path.exists(
                        os.path.join(candidate, "bin", "x64", "cl.exe")
                    ):
                        msvc_wine_path = candidate
                        break
                if not msvc_wine_path:
                    msvc_wine_path = os.path.join(os.path.expanduser("~"), "my_msvc")

            if not os.path.exists(msvc_wine_path):
                print(f"Error: MSVC_WINE_PATH not found at {msvc_wine_path}")
                sys.exit(1)

            wine_sh = os.path.join(
                os.path.dirname(os.path.abspath(__file__)), "build_msvc_wine.sh"
            )
            if os.path.isfile(wine_sh) and shutil.which("sh"):
                subprocess.run(
                    ["sh", wine_sh, "--print-isolation", "--bootstrap-wine"],
                    cwd=os.path.abspath(source_dir),
                    env=env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
            elif shutil.which("wineserver"):
                os.makedirs(env["WINEPREFIX"], exist_ok=True)
                subprocess.run(
                    ["wineserver", "-p"],
                    env=env,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
            env["MVK_CONFIG_LOG_LEVEL"] = "0"

            cmake_args.extend(
                [
                    "-DCMAKE_SYSTEM_NAME=Windows",
                    "-DCMAKE_C_COMPILER=cl",
                    "-DCMAKE_CXX_COMPILER=cl",
                    "-DCMAKE_CROSSCOMPILING_EMULATOR=wine",
                    "-DCMAKE_LINKER=link",
                    f"-DCDD_MSVC_RTC={rtc}",
                    f"-DCMAKE_MSVC_RUNTIME_LIBRARY={crt}",
                    "-DCMAKE_MSVC_DEBUG_INFORMATION_FORMAT=Embedded",
                ]
            )
            env["PATH"] = f"{msvc_wine_path}/bin/x64:" + env.get("PATH", "")

    elif is_mingw:
        cmake_args.extend(
            [
                "-DCMAKE_SYSTEM_NAME=Windows",
                "-DCMAKE_SYSTEM_PROCESSOR=x86_64",
                "-DTARGET_ARCH=AMD64",
                "-DCMAKE_C_COMPILER=x86_64-w64-mingw32-gcc",
                "-DCMAKE_CXX_COMPILER=x86_64-w64-mingw32-g++",
                "-DCMAKE_CROSSCOMPILING_EMULATOR=wine",
            ]
        )
    elif is_apple_clang:
        cmake_args.extend(
            [
                "-DCMAKE_C_COMPILER=clang",
                "-DCMAKE_CXX_COMPILER=clang++",
            ]
        )

    elif is_linux:
        cc = compiler
        if not shutil.which(cc):
            print(f"Warning: {cc} not found in PATH. Trying fallback...")
            cc = "gcc" if compiler == "clang" else "clang"

        cxx = "clang++" if cc == "clang" else "g++"

        if not shutil.which(cc):
            print("Error: Neither clang nor gcc found on this Linux host.")
            sys.exit(1)

        cmake_args.extend(
            [
                f"-DCMAKE_C_COMPILER={cc}",
                f"-DCMAKE_CXX_COMPILER={cxx}",
            ]
        )

    print(f"\n> Running CMake Configure:\n{' '.join(cmake_args)}")
    stdbuf_cmd = (
        ["stdbuf", "-oL", "-eL"] if shutil.which("stdbuf") else []
    ) + cmake_args
    res = subprocess.run(stdbuf_cmd, env=env, check=False)
    if res.returncode != 0:
        print("CMake Configure failed!")
        sys.exit(res.returncode)

    build_args = [
        "cmake",
        "--build",
        build_dir,
        "--config",
        build_type,
        "--parallel",
        "1" if (is_msvc and host_os != "win32") else "4",
    ]
    print(f"\n> Running CMake Build:\n{' '.join(build_args)}")
    res = subprocess.run(build_args, env=env, check=False)
    if res.returncode != 0:
        print("CMake Build failed!")
        sys.exit(res.returncode)

    print("\n> Running Tests (CTest)")
    ctest_env = env.copy()

    if is_msvc and host_os != "win32":
        winepath_parts = [build_dir, f"{msvc_wine_path}/bin/x64"]
        for rc_dir in [
            f"{msvc_wine_path}/VC/Redist/MSVC/14.51.36231/debug_nonredist/x64/Microsoft.VC145.DebugCRT",
            f"{msvc_wine_path}/VC/Redist/MSVC/14.51.36231/x64/Microsoft.VC145.CRT",
        ]:
            if os.path.exists(rc_dir):
                winepath_parts.append(rc_dir)
                break
        for uc in [
            f"{msvc_wine_path}/Windows Kits/10/bin/10.0.26100.0/x64/ucrt",
            f"{msvc_wine_path}/kits/10/bin/10.0.26100.0/x64/ucrt",
        ]:
            if os.path.exists(uc):
                winepath_parts.append(uc)
                break
        winepath = ";".join(winepath_parts)
        deps_dir = os.path.join(build_dir, "_deps")
        if os.path.exists(deps_dir):
            for dep in os.listdir(deps_dir):
                if dep.endswith("-build"):
                    winepath += f";{os.path.join(deps_dir, dep)}"
        ctest_env["WINEPATH"] = winepath
        ctest_env["_NO_DEBUG_HEAP"] = "1"
        ctest_env["WINEDEBUG"] = "-all"
    elif is_mingw and host_os != "win32":
        mingw_lib_dirs = []
        gcc_path = shutil.which("x86_64-w64-mingw32-gcc")
        if gcc_path:
            res_lib = subprocess.run(
                [gcc_path, "-print-file-name=libgcc_s_seh-1.dll"],
                capture_output=True,
                text=True,
                check=False,
            )
            dll_path = res_lib.stdout.strip()
            if os.path.exists(dll_path):
                mingw_lib_dirs.append(os.path.dirname(dll_path))
                bin_dir = os.path.join(
                    os.path.dirname(os.path.dirname(dll_path)), "bin"
                )
                if os.path.isdir(bin_dir):
                    mingw_lib_dirs.append(bin_dir)
        winepath_parts = [build_dir, os.path.join(build_dir, "bin")] + mingw_lib_dirs
        deps_dir = os.path.join(build_dir, "_deps")
        if os.path.isdir(deps_dir):
            for root, dirs, files in os.walk(deps_dir):
                if any(f.endswith(".dll") for f in files):
                    winepath_parts.append(root)
        ctest_env["WINEPATH"] = ";".join(winepath_parts)
    elif is_msvc and host_os == "win32":
        ctest_env["_NO_DEBUG_HEAP"] = "1"
        ctest_env["WINEDEBUG"] = "-all"

    ctest_args = ["ctest", "-C", build_type, "--output-on-failure"]
    res = subprocess.run(ctest_args, cwd=build_dir, env=ctest_env, check=False)

    if res.returncode != 0:
        print("\nTests failed!")
        sys.exit(res.returncode)
    else:
        print("\nAll tests passed successfully!")


def main() -> None:
    """Main entry point for the replication script."""
    parser = argparse.ArgumentParser(
        description="Replicate GitHub Actions matrix runs locally"
    )
    parser.add_argument(
        "--yaml",
        default=None,
        help="Path to workflow YAML (c-cmake-ci.yml or project ci.yml)",
    )
    parser.add_argument(
        "--source", default=".", help="Path to the source directory to build"
    )
    parser.add_argument(
        "--list", action="store_true", help="List available jobs from the workflow"
    )
    parser.add_argument("--run", type=int, help="Index of the job to run")
    parser.add_argument(
        "--all", action="store_true", help="Run all available jobs sequentially"
    )
    parser.add_argument(
        "--wsl",
        action="store_true",
        help="Use WSL instead of Docker for Linux jobs (Windows hosts only)",
    )
    parser.add_argument(
        "--no-valgrind",
        action="store_true",
        help="Skip running Valgrind memcheck on Linux jobs",
    )
    msdos_group = parser.add_mutually_exclusive_group()
    msdos_group.add_argument(
        "--msdos",
        action="store_true",
        help="Force-enable opt-in MS-DOS jobs even if msdos_testing is not set in YAML",
    )
    msdos_group.add_argument(
        "--no-msdos",
        action="store_true",
        help="Skip MS-DOS jobs even if msdos_testing: true is set in YAML",
    )

    args = parser.parse_args()

    if args.yaml is None:
        proj_ci = os.path.join(args.source, ".github", "workflows", "ci.yml")
        if os.path.exists(proj_ci):
            args.yaml = proj_ci
        else:
            args.yaml = os.path.join(
                os.path.dirname(__file__), ".github", "workflows", "c-cmake-ci.yml"
            )

    if not os.path.exists(args.yaml):
        print(f"Error: Workflow YAML not found at {args.yaml}")
        sys.exit(1)

    enable_msdos: bool | None = None
    if args.msdos:
        enable_msdos = True
    elif args.no_msdos:
        enable_msdos = False

    jobs = load_matrix(args.yaml, enable_msdos=enable_msdos)
    if not jobs:
        print("No jobs found in the matrix.")
        sys.exit(0)

    if args.list:
        print_jobs(jobs)
        sys.exit(0)

    run_valgrind = not args.no_valgrind

    if args.all:
        failed_jobs = []
        for i, job in enumerate(jobs):
            print("\n============================================================")
            print(f"Running Job [{i}]: {job.get('name')}")
            print("============================================================")
            try:
                run_job(job, args.source, use_wsl=args.wsl, run_valgrind=run_valgrind)
            except SystemExit as e:
                if e.code != 0:
                    failed_jobs.append((i, job.get("name"), e.code))
        if failed_jobs:
            print("\nSummary of Failed Jobs:")
            for idx, name, code in failed_jobs:
                print(f"  [{idx}] {name} (exit code: {code})")
            sys.exit(1)
        else:
            print("\nAll jobs in matrix succeeded!")
    elif args.run is not None:
        if args.run < 0 or args.run >= len(jobs):
            print(f"Invalid job index. Choose a number between 0 and {len(jobs) - 1}.")
            sys.exit(1)
        run_job(
            jobs[args.run], args.source, use_wsl=args.wsl, run_valgrind=run_valgrind
        )
    else:
        parser.print_help()
        print("\nExample usage:")
        print("  ./replicate_gh_matrix.py --list")
        print(f"  ./replicate_gh_matrix.py --run 0 --source ..{os.path.sep}c-str-span")
        print(f"  ./replicate_gh_matrix.py --all --source ..{os.path.sep}c-str-span")
        print(
            "  ./replicate_gh_matrix.py --run 4 --wsl  # Runs a Linux job via WSL on Windows"
        )


if __name__ == "__main__":
    main()
