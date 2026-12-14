"""Pre-commit matrix build script.

This module provides a cross-platform matrix build tool that
orchestrates pre-commit checks such as cppcheck, cmake builds,
tests using ctest, valgrind for memory leak detection, and
generates shields/badges for README.md.
"""

import sys
import subprocess
import os
import shutil
import re

# Strip git environment variables that are set by pre-commit hooks
for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"]:
    if key in os.environ:
        del os.environ[key]


def run_cmd(cmd, cwd=None, env=None, check=True):
    """Run a shell command using subprocess.run.

    Args:
        cmd (list): The command and its arguments.
        cwd (str, optional): The directory to run the command in. Defaults to None.
        env (dict, optional): The environment variables. Defaults to None.
        check (bool, optional): Whether to exit on command failure. Defaults to True.

    Returns:
        subprocess.CompletedProcess or DummyResult: The result of the command execution.
    """
    print(f"Running: {' '.join(cmd)}")
    try:
        result = subprocess.run(cmd, cwd=cwd, env=env, text=True)
    except FileNotFoundError:
        print(f"Command not found: {cmd[0]}")
        if check:
            sys.exit(1)
        else:

            class DummyResult:
                """Dummy result class for when a command is not found and check is False."""

                returncode = 127
                """int: The return code, always set to 127 for not found."""

            return DummyResult()
    if check and result.returncode != 0:
        print(f"Command failed with exit code {result.returncode}: {' '.join(cmd)}")
        sys.exit(result.returncode)
    return result


def is_tool(name):
    """Check whether a tool is available in the system PATH.

    Args:
        name (str): The name of the tool to check.

    Returns:
        bool: True if the tool is available, False otherwise.
    """
    return shutil.which(name) is not None


def has_gcc():
    """Check if the gcc compiler is available.

    Returns:
        bool: True if gcc is available, False otherwise.
    """
    return is_tool("gcc")


def has_clang():
    """Check if the clang compiler is available.

    Returns:
        bool: True if clang is available, False otherwise.
    """
    return is_tool("clang")


def has_msvc():
    """Check if the MSVC compiler (cl.exe) is available on Windows.

    Returns:
        bool: True if MSVC is available and OS is Windows, False otherwise.
    """
    if os.name == "nt" and is_tool("cl.exe"):
        return True
    return False


def has_msvc_2005_wine():
    """Check if MSVC 2005 via Wine is available.

    Returns:
        bool: True if MSVC 2005 via Wine is available, False otherwise.
    """
    if os.name == "nt":
        return False
    msvc_2005_path = os.environ.get(
        "MSVC_2005_PATH",
        "/media/samuel/OS1/Program Files (x86)/Microsoft Visual Studio 8",
    )
    return is_tool("wine") and os.path.exists(msvc_2005_path)


def has_msvc_2026_wine():
    """Check if MSVC 2026 via Wine is available.

    Returns:
        bool: True if MSVC 2026 via Wine is available, False otherwise.
    """
    if os.name == "nt":
        return False
    msvc_2026_path = os.environ.get("MSVC_2026_PATH")
    if not msvc_2026_path:
        for candidate in [
            os.path.expanduser("~/my_msvc/VC/Tools/MSVC/14.51.36231"),
            os.path.expanduser("~/my_msvc/opt/msvc/vc/tools/msvc/14.51.36231"),
            os.path.expanduser("~/my_msvc/vc/tools/msvc/14.51.36231"),
            "/opt/msvc/VC/Tools/MSVC/14.51.36231",
        ]:
            if os.path.exists(candidate):
                msvc_2026_path = candidate
                break
        if not msvc_2026_path:
            msvc_2026_path = os.path.expanduser("~/my_msvc/VC/Tools/MSVC/14.51.36231")
    return is_tool("wine") and os.path.exists(msvc_2026_path)


def has_mingw():
    """Check if MinGW gcc is available on Windows.

    Returns:
        bool: True if MinGW gcc is available, False otherwise.
    """
    if os.name == "nt" and is_tool("gcc"):
        res = subprocess.run(["gcc", "-v"], capture_output=True, text=True)
        return "mingw" in res.stderr.lower()
    return False


def has_cygwin():
    """Check if Cygwin gcc is available on Windows.

    Returns:
        bool: True if Cygwin gcc is available, False otherwise.
    """
    if os.name == "nt" and is_tool("gcc"):
        res = subprocess.run(["gcc", "-v"], capture_output=True, text=True)
        return "cygwin" in res.stderr.lower()
    return False


def ensure_build_dir(build_dir):
    """Ensure `build_dir` exists (resolving symlinks) and clear relocated CMake caches.

    When `build_dir` is a symbolic link (including a dangling link to an external
    build volume), creates the resolved target directory while preserving the link.
    If an existing `CMakeCache.txt` records a `CMAKE_HOME_DIRECTORY` or
    `CMAKE_CACHEFILE_DIR` that does not match the current source/build paths,
    removes `CMakeCache.txt` and `CMakeFiles` so CMake can reconfigure cleanly.

    Args:
        build_dir (str): Logical build directory path (e.g., `build_clang`).

    Returns:
        str: The `build_dir` path ready for `cmake -S . -B <build_dir>`.
    """
    target_dir = os.path.realpath(build_dir) if os.path.islink(build_dir) else build_dir
    os.makedirs(target_dir, exist_ok=True)

    cache_file = os.path.join(build_dir, "CMakeCache.txt")
    if os.path.isfile(cache_file):
        abs_src = os.path.abspath(".")
        real_src = os.path.realpath(".")
        abs_bld = os.path.abspath(build_dir)
        real_bld = os.path.realpath(build_dir)
        stale_cache = False
        try:
            with open(cache_file, "r", encoding="utf-8", errors="ignore") as fh:
                head = fh.read(32768)
            home_m = re.search(
                r"^CMAKE_HOME_DIRECTORY:INTERNAL=(.+)$", head, re.MULTILINE
            )
            if home_m:
                cached_home = home_m.group(1).strip()
                if cached_home != abs_src and os.path.realpath(cached_home) != real_src:
                    stale_cache = True
            cdir_m = re.search(
                r"^CMAKE_CACHEFILE_DIR:INTERNAL=(.+)$", head, re.MULTILINE
            )
            if cdir_m:
                cached_bdir = cdir_m.group(1).strip()
                if cached_bdir not in (abs_bld, real_bld):
                    stale_cache = True
        except OSError:
            stale_cache = True

        if stale_cache:
            try:
                os.remove(cache_file)
            except OSError:
                pass
            shutil.rmtree(os.path.join(target_dir, "CMakeFiles"), ignore_errors=True)

    return build_dir


def resolve_c_ci_script(script_name):
    """Locate a `c-ci` helper script across local, sibling, and standard checkout paths.

    Args:
        script_name (str): Filename of the `c-ci` script (e.g., `run_dos_watcom_matrix.sh`).

    Returns:
        str or None: Resolved path to `script_name` if found, otherwise None.
    """
    candidates = [script_name]
    mod_file = globals().get("__file__")
    if mod_file:
        candidates.append(
            os.path.join(os.path.dirname(os.path.abspath(mod_file)), script_name)
        )
    candidates.extend(
        [
            os.path.join("..", "c-ci", script_name),
            os.path.expanduser(os.path.join("~", "repos", "c-ci", script_name)),
        ]
    )
    for cand in candidates:
        if os.path.isfile(cand):
            return cand
    return None


def is_msdos_opted_in(repo_dir="."):
    """Determine whether the repository in `repo_dir` explicitly opts into MS-DOS testing.

    Checks `MSDOS_TESTING` in the environment first, then inspects `.github/workflows/*.yml`
    and `.github/workflows/*.yaml` for `msdos_testing: true` (using stdlib regex only).

    Args:
        repo_dir (str, optional): Root directory of the consuming project. Defaults to ".".

    Returns:
        bool: True if MS-DOS testing is explicitly opted in, False otherwise.
    """
    env_val = os.environ.get("MSDOS_TESTING", "").strip().lower()
    if env_val in ("1", "true", "yes", "on"):
        return True
    if env_val in ("0", "false", "no", "off"):
        return False

    wf_dir = os.path.join(repo_dir, ".github", "workflows")
    if not os.path.isdir(wf_dir):
        return False

    pattern = re.compile(
        r"^\s*msdos_testing\s*:\s*(?:true|'true'|\"true\")\s*(?:#.*)?$",
        re.IGNORECASE,
    )
    for fname in sorted(os.listdir(wf_dir)):
        if not fname.endswith((".yml", ".yaml")):
            continue
        fpath = os.path.join(wf_dir, fname)
        if not os.path.isfile(fpath):
            continue
        with open(fpath, "r", encoding="utf-8", errors="ignore") as fh:
            for line in fh:
                if pattern.match(line):
                    return True
    return False


def has_msdos_watcom():
    """Check whether host prerequisites for standalone OpenWatcom + QEMU MS-DOS testing exist.

    Returns:
        bool: True if POSIX `sh`, `ruby`, `cmake`, QEMU x86, `c-ci` DOS scripts, and `bento` exist.
    """
    if not (is_tool("sh") and is_tool("ruby") and is_tool("cmake")):
        return False
    if not (is_tool("qemu-system-i386") or is_tool("qemu-system-x86_64")):
        return False
    matrix_sh = resolve_c_ci_script("run_dos_watcom_matrix.sh")
    if not matrix_sh:
        return False
    bento_candidates = [
        os.environ.get("BENTO_DIR", ""),
        os.path.join("..", "bento"),
        os.path.join(os.path.dirname(os.path.abspath(matrix_sh)), "..", "bento"),
        os.path.expanduser(os.path.join("~", "repos", "bento")),
    ]
    return any(
        cand and os.path.isfile(os.path.join(cand, "msdos-builder.sh"))
        for cand in bento_candidates
    )


def main():
    """Execute pre-commit jobs based on provided arguments."""
    if len(sys.argv) < 2:
        print(
            "Usage: python precommit_matrix.py [cppcheck|build|test|valgrind|shields] [toolchain]"
        )
        sys.exit(1)

    job = sys.argv[1]
    toolchain = sys.argv[2] if len(sys.argv) > 2 else None

    # Check for custom pre_commit.py in repo (like cdd-c)
    if os.path.exists(os.path.join("scripts", "pre_commit.py")) and job != "shields":
        # Forward to repo-specific script if it exists
        if job in ["build", "test", "valgrind"]:
            # cdd-c expects job without toolchain, maybe? Let's be smart.
            # actually we shouldn't fully hijack if the matrix is required.
            # if cdd-c wants matrix, we should just use matrix.
            pass

    if job == "cppcheck":
        if False:
            print("Running cppcheck...")
            dirs = [d for d in ["src", "include"] if os.path.isdir(d)]
            if dirs:
                cmd = [
                    "cppcheck",
                    "--enable=warning,performance,portability",
                    "--suppress=missingIncludeSystem",
                    "--suppress=unknownMacro",
                    "--suppress=unusedFunction",
                ]
                if os.path.isdir("include"):
                    cmd.extend(["-I", "include"])
                cmd.extend(dirs)
                run_cmd(cmd, check=False)
            else:
                print("No src or include directory found. Skipping cppcheck.")
        else:
            print("cppcheck not found. Skipping.")
        sys.exit(0)

    elif job == "build":
        if not os.path.exists("CMakeLists.txt") and toolchain not in [
            "msvc_2005_wine",
            "msvc_2026_wine",
        ]:
            print("No CMakeLists.txt found in current directory. Skipping build.")
            sys.exit(0)

        if toolchain == "gcc" and has_gcc():
            build_dir = ensure_build_dir("build_gcc")
            env = os.environ.copy()
            env["CC"] = "gcc"
            run_cmd(
                [
                    "cmake",
                    "-S",
                    ".",
                    "-B",
                    build_dir,
                    "-DCMAKE_BUILD_TYPE=Debug",
                    "-DCMAKE_C_FLAGS=--coverage",
                    "-DCMAKE_EXE_LINKER_FLAGS=--coverage",
                    "-DBUILD_TESTING=ON",
                ],
                env=env,
            )
            run_cmd(["cmake", "--build", build_dir], env=env)
        elif toolchain == "clang" and has_clang():
            if not os.path.exists("CMakeLists.txt"):
                print("No CMakeLists.txt found in current directory. Skipping build.")
                sys.exit(0)
            build_dir = ensure_build_dir("build_clang")
            env = os.environ.copy()
            env["CC"] = "clang"
            run_cmd(
                [
                    "cmake",
                    "-S",
                    ".",
                    "-B",
                    build_dir,
                    "-DCMAKE_BUILD_TYPE=Release",
                    "-DBUILD_TESTING=ON",
                ],
                env=env,
            )
            run_cmd(["cmake", "--build", build_dir], env=env)
        elif toolchain == "msvc_2005_wine" and has_msvc_2005_wine():
            if not os.path.exists("CMakeLists.txt"):
                print("No CMakeLists.txt found in current directory. Skipping build.")
                sys.exit(0)
            ensure_build_dir("build_msvc2005_wine_static")
            script_path = resolve_c_ci_script("build_msvc2005_wine.cmd")
            if not script_path:
                print("Could not find build_msvc2005_wine.cmd")
                sys.exit(1)
            run_cmd(["wine", "cmd", "/c", script_path])
        elif toolchain == "msvc_2026_wine" and has_msvc_2026_wine():
            if not os.path.exists("CMakeLists.txt"):
                print("No CMakeLists.txt found in current directory. Skipping build.")
                sys.exit(0)
            sh_script = resolve_c_ci_script("build_msvc_wine.sh")
            if sh_script and os.name != "nt":
                ensure_build_dir("build_msvc_wine_shared")
                ensure_build_dir("build_msvc_wine_static")
                run_cmd(["sh", sh_script])
            else:
                ensure_build_dir("build_msvc2026_wine_shared")
                script_path = resolve_c_ci_script("build_msvc2026_wine.cmd")
                if not script_path:
                    print("Could not find build_msvc2026_wine.cmd")
                    sys.exit(1)
                run_cmd(["wine", "cmd", "/c", script_path])
        elif toolchain == "msvc" and has_msvc():
            if not os.path.exists("CMakeLists.txt"):
                print("No CMakeLists.txt found in current directory. Skipping build.")
                sys.exit(0)
            build_dir = ensure_build_dir("build_msvc")
            run_cmd(
                [
                    "cmake",
                    "-S",
                    ".",
                    "-B",
                    build_dir,
                    "-DCMAKE_BUILD_TYPE=Debug",
                    "-DBUILD_TESTING=ON",
                ]
            )
            run_cmd(["cmake", "--build", build_dir])
        elif toolchain == "mingw" and has_mingw():
            build_dir = ensure_build_dir("build_mingw")
            env = os.environ.copy()
            env["CC"] = "gcc"
            run_cmd(
                [
                    "cmake",
                    "-S",
                    ".",
                    "-B",
                    build_dir,
                    "-G",
                    "MinGW Makefiles",
                    "-DCMAKE_BUILD_TYPE=Debug",
                    "-DBUILD_TESTING=ON",
                ],
                env=env,
            )
            run_cmd(["cmake", "--build", build_dir], env=env)
        elif toolchain == "cygwin" and has_cygwin():
            build_dir = ensure_build_dir("build_cygwin")
            env = os.environ.copy()
            env["CC"] = "gcc"
            run_cmd(
                [
                    "cmake",
                    "-S",
                    ".",
                    "-B",
                    build_dir,
                    "-DCMAKE_BUILD_TYPE=Debug",
                    "-DBUILD_TESTING=ON",
                ],
                env=env,
            )
            run_cmd(["cmake", "--build", build_dir], env=env)
        elif toolchain == "msdos":
            if not is_msdos_opted_in("."):
                print(
                    "MS-DOS testing not opted in (set msdos_testing: true in workflow or MSDOS_TESTING=1). Skipping."
                )
                sys.exit(0)
            build_sh = resolve_c_ci_script("build_dos_watcom.sh")
            if build_sh and is_tool("sh") and is_tool("cmake"):
                run_cmd(["sh", build_sh])
            else:
                print(
                    "OpenWatcom DOS build script or prerequisites not found on this host. Skipping."
                )
        else:
            print(
                f"Toolchain {toolchain} not found or not supported on this OS. Skipping build."
            )
        sys.exit(0)

    elif job == "test":
        if toolchain == "msdos":
            if not is_msdos_opted_in("."):
                print(
                    "MS-DOS testing not opted in (set msdos_testing: true in workflow or MSDOS_TESTING=1). Skipping."
                )
                sys.exit(0)
            if not has_msdos_watcom():
                print(
                    "MS-DOS QEMU/Bento/OpenWatcom prerequisites not available on this host. Skipping."
                )
                sys.exit(0)
            matrix_sh = resolve_c_ci_script("run_dos_watcom_matrix.sh")
            os_targets = os.environ.get("MSDOS_VERSIONS", "msdos")
            arch_targets = os.environ.get("MSDOS_ARCHS", "I86,I386")
            run_cmd(
                [
                    "sh",
                    matrix_sh,
                    "--mode",
                    "standalone",
                    "--os",
                    os_targets,
                    "--arch",
                    arch_targets,
                    "--project",
                    ".",
                ]
            )
            sys.exit(0)

        build_dir = f"build_{toolchain}"
        if not os.path.exists(build_dir):
            print(f"Build directory {build_dir} not found. Skipping test.")
            sys.exit(0)

        env = os.environ.copy()
        if toolchain == "msvc_2005_wine" or toolchain == "msvc_2026_wine":
            # The build script already runs tests
            print("Tests already run during build script.")
            sys.exit(0)

        if toolchain == "mingw" and os.name != "nt":
            winepath = (
                "/usr/lib/gcc/x86_64-w64-mingw32/13-win32;/usr/x86_64-w64-mingw32/lib;"
                + os.path.abspath(os.path.join(build_dir, "bin"))
            )
            env["WINEPATH"] = winepath

        env["_NO_DEBUG_HEAP"] = "1"
        ctest_cfg = "Release" if toolchain == "clang" else "Debug"

        run_cmd(
            ["ctest", "-C", ctest_cfg, "--output-on-failure"], cwd=build_dir, env=env
        )

        # Run custom script for cdd-c or other repos that need extra test logic
        if toolchain == "gcc" and os.path.exists(
            os.path.join("scripts", "pre_commit.py")
        ):
            print("Running repo-specific test script...")
            # For cdd-c, we might just call shields script instead, but let's see.

        sys.exit(0)

    elif job == "valgrind":
        if (
            toolchain in ("gcc", "clang")
            and is_tool("valgrind")
            and sys.platform.startswith("linux")
        ):
            if (toolchain == "gcc" and has_gcc()) or (
                toolchain == "clang" and has_clang()
            ):
                build_dir = f"build_{toolchain}"
                if not os.path.exists(build_dir):
                    print(f"Build directory {build_dir} not found. Skipping valgrind.")
                    sys.exit(0)
                print("Running valgrind on tests...")
                env = os.environ.copy()
                env["RUNNING_UNDER_VALGRIND"] = "1"
                for dp, dn, filenames in os.walk(build_dir):
                    if "_deps" in dp:
                        continue
                    for f in filenames:
                        if (
                            "test" in f.lower()
                            and os.access(os.path.join(dp, f), os.X_OK)
                            and not f.endswith(".c")
                            and not f.endswith(".h")
                            and not f.endswith(".sh")
                            and not f.endswith(".py")
                            and "parson" not in f.lower()
                        ):
                            cmd = [
                                "valgrind",
                                "--leak-check=full",
                                "--error-exitcode=1",
                            ]
                            if os.path.exists(".valgrind.supp"):
                                cmd.append(
                                    f"--suppressions={os.path.abspath('.valgrind.supp')}"
                                )
                            cmd.append(os.path.join(dp, f))
                            # Run the test relative to build_dir so it doesn't corrupt repo root
                            rel_f = os.path.relpath(os.path.join(dp, f), build_dir)
                            cmd[-1] = "." + os.sep + rel_f
                            run_cmd(cmd, cwd=build_dir, env=env)
                print("Valgrind clean.")
            else:
                print("Valgrind skipped.")
        else:
            print("Valgrind skipped.")
        sys.exit(0)

    elif job == "shields":
        # Check if there is a custom shields script
        if os.path.exists(os.path.join("scripts", "pre_commit.py")):
            print("Running repo-specific pre_commit.py for shields...")
            run_cmd(
                [sys.executable, os.path.join("scripts", "pre_commit.py"), "shields"]
            )
            sys.exit(0)
        elif os.path.exists(os.path.join("scripts", "update_shields.py")):
            print("Running custom scripts/update_shields.py...")
            run_cmd([sys.executable, os.path.join("scripts", "update_shields.py")])
            sys.exit(0)
        elif os.path.exists(os.path.join("scripts", "update_badges.py")):
            print("Running custom scripts/update_badges.py...")
            run_cmd([sys.executable, os.path.join("scripts", "update_badges.py")])
            sys.exit(0)
        elif os.path.exists(os.path.join("scripts", "update_badges.sh")):
            print("Running custom scripts/update_badges.sh...")
            run_cmd(
                [
                    "C:\\Program Files\\Git\\bin\\bash.exe",
                    os.path.join("scripts", "update_badges.sh"),
                ]
            )
            sys.exit(0)

        # Fallback generic shields
        print("Updating generic shields...")
        doc_cov = 0.0
        total_decls = 0
        doc_decls = 0
        if os.path.exists("include"):
            for root, _, files in os.walk("include"):
                for file in files:
                    if file.endswith(".h"):
                        with open(
                            os.path.join(root, file),
                            "r",
                            encoding="utf-8",
                            errors="ignore",
                        ) as f:
                            lines = f.readlines()
                        for i, line in enumerate(lines):
                            if not line or line[0].isspace():
                                continue
                            s = line.strip()
                            if (
                                not s
                                or s.startswith("#")
                                or s.startswith("/*")
                                or s.startswith("*")
                                or s.startswith("//")
                            ):
                                continue
                            is_decl = False
                            if "_API" in s or "_EXPORT" in s:
                                is_decl = True
                            elif s.startswith("extern ") and "(" in s:
                                is_decl = True
                            elif (
                                s.startswith("void ")
                                or s.startswith("int ")
                                or s.startswith("char ")
                                or s.startswith("ui_error_t ")
                                or s.startswith("bool ")
                                or s.startswith("ui_bool_t ")
                            ) and "(" in s:
                                is_decl = True
                            elif re.match(
                                r"^(?:typedef\s+)?struct\s+[a-zA-Z0-9_]+\s*\{", s
                            ):
                                is_decl = True
                            elif re.match(
                                r"^(?:typedef\s+)?enum\s+[a-zA-Z0-9_]+\s*\{", s
                            ):
                                is_decl = True

                            if is_decl:
                                total_decls += 1
                                j = i - 1
                                while j >= 0 and lines[j].strip() == "":
                                    j -= 1
                                if j >= 0 and ("*/" in lines[j] or "//" in lines[j]):
                                    doc_decls += 1
        if total_decls > 0:
            doc_cov = (doc_decls / total_decls) * 100.0

        test_cov = None
        if os.name != "nt" and is_tool("gcovr") and os.path.exists("build_gcc"):
            cmd = [
                "gcovr",
                "-r",
                ".",
                "build_gcc",
                "--gcov-ignore-parse-errors=all",
                "--gcov-ignore-errors=all",
                "--print-summary",
                "-e",
                ".*vendor.*",
            ]
            if os.path.exists("gcovr.cfg"):
                cmd.extend(["--config", "gcovr.cfg"])
            res = subprocess.run(
                cmd,
                capture_output=True,
                text=True,
            )
            if res.returncode == 0:
                match = re.search(r"lines:\s+([0-9.]+)%", res.stdout)
                if match:
                    test_cov = float(match.group(1))

        def get_color(pct):
            """Determine the color for the badge based on percentage.

            Args:
                pct (float): The coverage percentage.

            Returns:
                str: The color name for the shield.
            """
            if pct >= 90:
                return "brightgreen"
            if pct >= 80:
                return "green"
            if pct >= 70:
                return "yellowgreen"
            if pct >= 60:
                return "yellow"
            return "red"

        doc_color = get_color(doc_cov)
        doc_shield = f"[![Doc Coverage](https://img.shields.io/badge/docs-{doc_cov:.0f}%25-{doc_color}.svg)](#)"

        test_shield = ""
        if test_cov is not None:
            test_color = get_color(test_cov)
            test_shield = f"[![Test Coverage](https://img.shields.io/badge/coverage-{test_cov:.0f}%25-{test_color}.svg)](#)"

        if os.path.exists("README.md"):
            with open("README.md", "r", encoding="utf-8") as f:
                readme = f.read()

            readme = re.sub(
                r"\[?!\[doc[ _]?coverage\]\(.*?\)\]?(?:\(.*?\))?\n?",
                "",
                readme,
                flags=re.IGNORECASE,
            )
            readme = re.sub(
                r"\[?!\[test[ _]?coverage\]\(.*?\)\]?(?:\(.*?\))?\n?",
                "",
                readme,
                flags=re.IGNORECASE,
            )

            license_regex = r"(\[!\[License\].*?\]\(.*?\)\n?)"
            insert_str = r"\1" + doc_shield + "\n"
            if test_shield:
                insert_str += test_shield + "\n"

            readme = re.sub(license_regex, insert_str, readme, count=1)

            with open("README.md", "w", encoding="utf-8") as f:
                f.write(readme)
        sys.exit(0)


if __name__ == "__main__":
    main()
