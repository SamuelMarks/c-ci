"""Pre-commit matrix build and multi-project host isolation script.

This module provides a self-contained (stdlib-only), cross-platform matrix build
tool that orchestrates pre-commit checks such as cppcheck, CMake builds, CTest
suites, Valgrind memory leak checks, opt-in MS-DOS OpenWatcom/QEMU runs, and
README shield updates.

To allow dozens of C repositories (and multiple git worktrees) to execute these
hooks concurrently on the same host without colliding on ports, Wine servers,
temporary files, or build directories, it deterministically derives per-project
identifiers and port blocks from ``os.path.realpath(project_dir)``:

- ``C_CI_PROJECT_NAME``: Sanitized lowercase repository directory basename.
- ``C_CI_CWD_HASH``: First 8 hex characters of ``SHA-256(realpath(project_dir))``.
- ``C_CI_PROJECT_SLUG``: ``<project_name[:24]>_<cwd_hash>``.
- ``C_CI_PORT_BASE`` / ``C_CI_TEST_PORT``: Dedicated 20-port block in ``20000..39980``.
- ``C_CI_TMPDIR`` / ``TMPDIR`` / ``TEMP`` / ``TMP``: Per-project temporary directory.
- ``WINEPREFIX``: Per-project Wine prefix isolating ``wineserver`` daemons.
"""

from __future__ import annotations

import contextlib
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Iterator, MutableMapping

try:
    import fcntl as _fcntl
except ImportError:  # pragma: no cover
    _fcntl = None  # type: ignore[assignment]

try:
    import msvcrt as _msvcrt
except ImportError:
    _msvcrt = None  # type: ignore[assignment]


class DummyResult:
    """Fallback result object returned when an optional command binary is missing."""

    returncode: int = 127
    """int: Exit status 127 indicating command not found."""


def strip_git_hook_env(environ: MutableMapping[str, str] | None = None) -> None:
    """Remove Git hook environment variables injected by ``git commit`` / ``pre-commit``.

    Args:
        environ (Optional[MutableMapping[str, str]]): Mapping to sanitize in place.
            Defaults to ``os.environ`` when ``None``.
    """
    target = environ if environ is not None else os.environ
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
        if key in target:
            del target[key]


strip_git_hook_env()


def sanitize_identifier(raw_value: str, fallback: str = "repo") -> str:
    """Normalize an arbitrary string into a lowercase alphanumeric/underscore slug.

    Args:
        raw_value (str): Input string (such as a directory basename or user slug).
        fallback (str): Fallback identifier returned when ``raw_value`` has no
            alphanumeric characters. Defaults to ``"repo"``.

    Returns:
        str: Lowercase identifier containing only ``[a-z0-9_]``.
    """
    replaced = re.sub(r"[^A-Za-z0-9_]", "_", raw_value)
    collapsed = re.sub(r"_+", "_", replaced).strip("_").lower()
    return collapsed if collapsed else fallback


def compute_project_slug(
    project_dir: str = ".",
    environ: MutableMapping[str, str] | None = None,
) -> tuple[str, str, str]:
    """Compute ``(project_name, cwd_hash, project_slug)`` for ``project_dir``.

    Matches ``DosOpenWatcomCI::Isolation#repo_scope_slug`` byte-for-byte so Python,
    Ruby, and POSIX shell scripts resolve identical per-repository slugs.

    Args:
        project_dir (str): Path to the consuming repository working directory.
        environ (Optional[MutableMapping[str, str]]): Optional environment mapping
            checked for an explicit ``C_CI_PROJECT_SLUG`` override.

    Returns:
        Tuple[str, str, str]: ``(project_name, 8_char_sha256, project_slug)``.
    """
    env = environ if environ is not None else os.environ
    expanded = os.path.abspath(project_dir)
    canonical = os.path.realpath(expanded) if os.path.exists(expanded) else expanded
    proj_name = sanitize_identifier(os.path.basename(canonical), fallback="repo")
    cwd_hash = hashlib.sha256(canonical.encode("utf-8")).hexdigest()[:8]

    raw_override = env.get("C_CI_PROJECT_SLUG", "").strip()
    if raw_override:
        clean_override = sanitize_identifier(raw_override, fallback="")
        if clean_override:
            return proj_name, cwd_hash, clean_override

    return proj_name, cwd_hash, f"{proj_name[:24]}_{cwd_hash}"


def compute_project_port_base(
    cwd_hash: str,
    span: int = 20,
    base_port: int = 20000,
    slots: int = 1000,
    environ: MutableMapping[str, str] | None = None,
) -> int:
    """Derive a deterministic per-project base TCP port from ``cwd_hash``.

    Maps ``cwd_hash`` into ``slots`` non-overlapping port blocks of width ``span``
    starting at ``base_port`` (``20000..39980`` by default), honoring an explicit
    positive integer in ``C_CI_PORT_BASE`` when present.

    Args:
        cwd_hash (str): Hexadecimal SHA-256 prefix (at least 8 hex characters).
        span (int): Number of contiguous ports reserved per project slot.
        base_port (int): Lowest port number of slot 0.
        slots (int): Total number of distinct port slots.
        environ (Optional[MutableMapping[str, str]]): Optional environment mapping
            checked for ``C_CI_PORT_BASE``.

    Returns:
        int: Base TCP port assigned to this project working directory.
    """
    env = environ if environ is not None else os.environ
    override = env.get("C_CI_PORT_BASE", "").strip()
    if override.isdigit() and int(override) > 0:
        return int(override)
    slot = int(cwd_hash[:8], 16) % slots
    return base_port + (slot * span)


def resolve_project_wineprefix(
    project_slug: str,
    environ: MutableMapping[str, str] | None = None,
) -> str:
    """Resolve an isolated ``WINEPREFIX`` path scoped to ``project_slug``.

    Because Wine runs one ``wineserver`` daemon per ``WINEPREFIX``, scoping the
    prefix per project ensures concurrent builds/tests and ``wineserver -k``
    teardowns never kill another project's compiler or CTest processes.

    Args:
        project_slug (str): Canonical ``<project_name>_<cwd_hash>`` slug.
        environ (Optional[MutableMapping[str, str]]): Optional environment mapping
            inspected for ``WINEPREFIX``, ``C_CI_SHARED_WINEPREFIX``,
            ``C_CI_WINEPREFIX_ROOT``, and ``XDG_CACHE_HOME``.

    Returns:
        str: Absolute filesystem path for the project's ``WINEPREFIX``.
    """
    env = environ if environ is not None else os.environ
    legacy_shared = os.path.abspath(os.path.expanduser("~/.wine_cdd_c"))
    explicit_wp = env.get("WINEPREFIX", "").strip()
    shared_flag = env.get("C_CI_SHARED_WINEPREFIX", "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    )

    if shared_flag:
        return (
            os.path.abspath(os.path.expanduser(explicit_wp))
            if explicit_wp
            else legacy_shared
        )

    if explicit_wp:
        expanded_wp = os.path.abspath(os.path.expanduser(explicit_wp))
        if expanded_wp != legacy_shared:
            return expanded_wp

    custom_root = env.get("C_CI_WINEPREFIX_ROOT", "").strip()
    if custom_root:
        wine_root = os.path.abspath(os.path.expanduser(custom_root))
    else:
        xdg_cache = env.get("XDG_CACHE_HOME", "").strip()
        cache_base = (
            os.path.abspath(os.path.expanduser(xdg_cache))
            if xdg_cache
            else os.path.abspath(os.path.expanduser("~/.cache"))
        )
        wine_root = os.path.join(cache_base, "c-ci", "wine")

    return os.path.join(wine_root, project_slug)


def resolve_project_tmpdir(
    project_slug: str,
    environ: MutableMapping[str, str] | None = None,
) -> str:
    """Resolve and create a per-project temporary directory scoped to ``project_slug``.

    Avoids recursive ``c-ci-tmp/<slug>/c-ci-tmp/<slug>`` nesting when ``TMPDIR``
    was already scoped by an outer ``c-ci`` wrapper process.

    Args:
        project_slug (str): Canonical ``<project_name>_<cwd_hash>`` slug.
        environ (Optional[MutableMapping[str, str]]): Optional environment mapping
            inspected for ``C_CI_TMP_ROOT`` and ``TMPDIR``.

    Returns:
        str: Existing absolute path to the project-scoped temporary directory.
    """
    env = environ if environ is not None else os.environ
    explicit_root = env.get("C_CI_TMP_ROOT", "").strip()
    if explicit_root:
        base_tmp = os.path.abspath(os.path.expanduser(explicit_root))
    elif os.name != "nt" and os.path.isdir("/tmp") and os.access("/tmp", os.W_OK):
        base_tmp = "/tmp"
    else:
        raw_tmp = tempfile.gettempdir()
        marker = f"{os.sep}c-ci-tmp{os.sep}"
        if marker in raw_tmp:
            base_tmp = raw_tmp.split(marker, 1)[0]
        else:
            base_tmp = raw_tmp

    scoped = os.path.join(base_tmp, "c-ci-tmp", project_slug)
    os.makedirs(scoped, exist_ok=True)
    return scoped


def prepare_isolated_env(
    project_dir: str = ".",
    base_env: MutableMapping[str, str] | None = None,
) -> dict[str, str]:
    """Construct an environment dictionary populated with per-project isolation settings.

    Exports ``C_CI_PROJECT_NAME``, ``C_CI_CWD_HASH``, ``C_CI_PROJECT_SLUG``,
    ``C_CI_PORT_BASE``, ``C_CI_TEST_PORT``, ``PORT_BASE``, scoped ``TMPDIR``/``TEMP``/``TMP``
    (unless ``C_CI_ISOLATE_TMP=0``), and an isolated ``WINEPREFIX`` on POSIX hosts.

    Args:
        project_dir (str): Path to the consuming repository working directory.
        base_env (Optional[MutableMapping[str, str]]): Base environment dictionary.
            Defaults to ``os.environ`` when ``None``.

    Returns:
        Dict[str, str]: Isolated environment variable dictionary ready for subprocesses.
    """
    env: dict[str, str] = dict(base_env if base_env is not None else os.environ)
    proj_name, cwd_hash, slug = compute_project_slug(project_dir, environ=env)
    port_base = compute_project_port_base(cwd_hash, environ=env)

    env["C_CI_PROJECT_NAME"] = proj_name
    env["C_CI_CWD_HASH"] = cwd_hash
    env["C_CI_PROJECT_SLUG"] = slug
    env["C_CI_PORT_BASE"] = str(port_base)
    env["C_CI_TEST_PORT"] = str(port_base)
    env.setdefault("PORT_BASE", str(port_base))

    isolate_tmp = env.get("C_CI_ISOLATE_TMP", "1").strip().lower() not in (
        "0",
        "false",
        "no",
        "off",
    )
    if isolate_tmp:
        scoped_tmp = resolve_project_tmpdir(slug, environ=env)
        env["C_CI_TMPDIR"] = scoped_tmp
        env["TMPDIR"] = scoped_tmp
        env["TEMP"] = scoped_tmp
        env["TMP"] = scoped_tmp

    if os.name != "nt":
        env["WINEPREFIX"] = resolve_project_wineprefix(slug, environ=env)

    return env


def _try_lock_nonblocking(fd: int) -> bool:
    """Attempt a non-blocking exclusive advisory lock on file descriptor ``fd``.

    Args:
        fd (int): Open OS file descriptor supporting advisory locking.

    Returns:
        bool: ``True`` if the lock was acquired immediately, ``False`` on contention.
    """
    if _fcntl is not None:
        try:
            _fcntl.flock(fd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            return True
        except OSError:
            return False
    if _msvcrt is not None:
        try:
            os.lseek(fd, 0, os.SEEK_SET)
            _msvcrt.locking(fd, _msvcrt.LK_NBLCK, 1)  # type: ignore[attr-defined]
            return True
        except OSError:
            return False
    return True


def _lock_blocking(fd: int) -> None:
    """Acquire a blocking exclusive advisory lock on file descriptor ``fd``.

    Args:
        fd (int): Open OS file descriptor supporting advisory locking.
    """
    if _fcntl is not None:
        _fcntl.flock(fd, _fcntl.LOCK_EX)
    elif _msvcrt is not None:
        os.lseek(fd, 0, os.SEEK_SET)
        _msvcrt.locking(fd, _msvcrt.LK_LOCK, 1)  # type: ignore[attr-defined]


def _unlock_fd(fd: int) -> None:
    """Release an advisory lock held on file descriptor ``fd``.

    Args:
        fd (int): Open OS file descriptor supporting advisory locking.
    """
    if _fcntl is not None:
        _fcntl.flock(fd, _fcntl.LOCK_UN)
    elif _msvcrt is not None:
        os.lseek(fd, 0, os.SEEK_SET)
        _msvcrt.locking(fd, _msvcrt.LK_UNLCK, 1)  # type: ignore[attr-defined]


@contextlib.contextmanager
def project_lock(lock_path: str, label: str = "toolchain") -> Iterator[str]:
    """Context manager holding an exclusive advisory file lock on ``lock_path``.

    Serializes overlapping ``build``, ``test``, ``valgrind``, and ``shields``
    hook invocations targeting the same build directory within a worktree while
    allowing distinct repositories and distinct toolchains to run in parallel.

    Args:
        lock_path (str): Path to the advisory lockfile.
        label (str): Human-readable label logged if waiting on contention.

    Yields:
        str: Absolute path to the acquired lockfile.
    """
    abs_lock = os.path.abspath(lock_path)
    parent = os.path.dirname(abs_lock)
    if parent:
        os.makedirs(parent, exist_ok=True)
    fd = os.open(abs_lock, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        if os.fstat(fd).st_size == 0:
            os.write(fd, b"0\n")
        if not _try_lock_nonblocking(fd):
            print(f"==> [Lock] Waiting for concurrent lock on {label} ({abs_lock})...")
            _lock_blocking(fd)
        try:
            yield abs_lock
        finally:
            _unlock_fd(fd)
    finally:
        os.close(fd)


def run_cmd(
    cmd: list[str],
    cwd: str | None = None,
    env: dict[str, str] | None = None,
    check: bool = True,
) -> subprocess.CompletedProcess[str] | DummyResult:
    """Run an external command using ``subprocess.run``.

    Args:
        cmd (List[str]): Command and argument vector.
        cwd (Optional[str]): Working directory for the child process. Defaults to ``None``.
        env (Optional[Dict[str, str]]): Environment variable mapping. Defaults to ``None``.
        check (bool): Exit with the child's non-zero status on failure. Defaults to ``True``.

    Returns:
        Union[subprocess.CompletedProcess[str], DummyResult]: Completed process result.
    """
    print(f"Running: {' '.join(cmd)}")
    try:
        result = subprocess.run(cmd, cwd=cwd, env=env, text=True, check=False)
    except FileNotFoundError:
        print(f"Command not found: {cmd[0]}")
        if check:
            sys.exit(1)
        return DummyResult()
    if check and result.returncode != 0:
        print(f"Command failed with exit code {result.returncode}: {' '.join(cmd)}")
        sys.exit(result.returncode)
    return result


def is_tool(name: str) -> bool:
    """Check whether executable ``name`` is available in the system ``PATH``.

    Args:
        name (str): Executable binary name to locate.

    Returns:
        bool: ``True`` if ``name`` is found in ``PATH``, ``False`` otherwise.
    """
    return shutil.which(name) is not None


def has_gcc() -> bool:
    """Check whether the ``gcc`` compiler is available.

    Returns:
        bool: ``True`` if ``gcc`` is available, ``False`` otherwise.
    """
    return is_tool("gcc")


def has_clang() -> bool:
    """Check whether the ``clang`` compiler is available.

    Returns:
        bool: ``True`` if ``clang`` is available, ``False`` otherwise.
    """
    return is_tool("clang")


def has_msvc() -> bool:
    """Check whether native Windows MSVC (``cl.exe``) is available.

    Returns:
        bool: ``True`` when running on Windows with ``cl.exe`` in ``PATH``.
    """
    return os.name == "nt" and is_tool("cl.exe")


def has_msvc_2005_wine() -> bool:
    """Check whether MSVC 2005 under Wine is available on a non-Windows host.

    Returns:
        bool: ``True`` if Wine and ``MSVC_2005_PATH`` exist on a POSIX host.
    """
    if os.name == "nt":
        return False
    msvc_2005_path = os.environ.get(
        "MSVC_2005_PATH",
        "/media/samuel/OS1/Program Files (x86)/Microsoft Visual Studio 8",
    )
    return is_tool("wine") and os.path.exists(msvc_2005_path)


def has_msvc_2026_wine() -> bool:
    """Check whether MSVC 2026 under Wine is available on a non-Windows host.

    Returns:
        bool: ``True`` if Wine and an MSVC 2026 toolchain directory exist on POSIX.
    """
    if os.name == "nt":
        return False
    msvc_2026_path = os.environ.get("MSVC_2026_PATH", "").strip()
    if not msvc_2026_path:
        for candidate in (
            os.path.expanduser("~/my_msvc/VC/Tools/MSVC/14.51.36231"),
            os.path.expanduser("~/my_msvc/opt/msvc/vc/tools/msvc/14.51.36231"),
            os.path.expanduser("~/my_msvc/vc/tools/msvc/14.51.36231"),
            "/opt/msvc/VC/Tools/MSVC/14.51.36231",
        ):
            if os.path.exists(candidate):
                msvc_2026_path = candidate
                break
        if not msvc_2026_path:
            msvc_2026_path = os.path.expanduser("~/my_msvc/VC/Tools/MSVC/14.51.36231")
    return is_tool("wine") and os.path.exists(msvc_2026_path)


def has_mingw() -> bool:
    """Check whether native MinGW ``gcc`` is active on Windows.

    Returns:
        bool: ``True`` if ``gcc -v`` reports ``mingw`` on Windows.
    """
    if os.name == "nt" and is_tool("gcc"):
        res = subprocess.run(["gcc", "-v"], capture_output=True, text=True, check=False)
        return "mingw" in res.stderr.lower()
    return False


def has_cygwin() -> bool:
    """Check whether Cygwin ``gcc`` is active on Windows.

    Returns:
        bool: ``True`` if ``gcc -v`` reports ``cygwin`` on Windows.
    """
    if os.name == "nt" and is_tool("gcc"):
        res = subprocess.run(["gcc", "-v"], capture_output=True, text=True, check=False)
        return "cygwin" in res.stderr.lower()
    return False


def ensure_build_dir(build_dir: str) -> str:
    """Ensure ``build_dir`` exists (preserving symlinks) and scrub relocated CMake caches.

    When ``build_dir`` is a symbolic link (including a dangling link to an external
    build volume), creates the resolved target directory while preserving the link.
    If an existing ``CMakeCache.txt`` records a ``CMAKE_HOME_DIRECTORY`` or
    ``CMAKE_CACHEFILE_DIR`` that does not match the current source/build paths,
    removes ``CMakeCache.txt`` and ``CMakeFiles`` so CMake reconfigures cleanly.

    Args:
        build_dir (str): Logical build directory path (e.g., ``"build_clang"``).

    Returns:
        str: ``build_dir`` ready for ``cmake -S . -B <build_dir>``.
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


def resolve_c_ci_script(script_name: str) -> str | None:
    """Locate a ``c-ci`` helper script across local, ``C_CI_DIR``, sibling, and ``~/repos/c-ci`` paths.

    Args:
        script_name (str): Filename of the ``c-ci`` helper script.

    Returns:
        Optional[str]: Resolved path to ``script_name`` if found, otherwise ``None``.
    """
    candidates: list[str] = [script_name]
    c_ci_env = os.environ.get("C_CI_DIR", "").strip()
    if c_ci_env:
        candidates.append(os.path.join(os.path.expanduser(c_ci_env), script_name))
    mod_file = globals().get("__file__")
    if isinstance(mod_file, str) and mod_file:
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


def is_msdos_opted_in(repo_dir: str = ".") -> bool:
    """Determine whether the repository in ``repo_dir`` explicitly opts into MS-DOS testing.

    Checks ``MSDOS_TESTING`` in the environment first, then inspects
    ``.github/workflows/*.yml`` and ``.github/workflows/*.yaml`` for
    ``msdos_testing: true`` (using stdlib regex only).

    Args:
        repo_dir (str): Root directory of the consuming project. Defaults to ``"."``.

    Returns:
        bool: ``True`` if MS-DOS testing is explicitly opted in, ``False`` otherwise.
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


def resolve_msdos_workflow_archs(
    repo_dir: str = ".",
    environ: MutableMapping[str, str] | None = None,
) -> str:
    """Resolve target MS-DOS architectures from environment overrides or workflow YAML files.

    Checks ``MSDOS_ARCHS`` and ``DOS_MATRIX_ARCH`` in ``environ`` first, then scans
    ``.github/workflows/*.yml`` and ``.github/workflows/*.yaml`` for explicit
    ``msdos_archs: ...`` reusable-workflow inputs or ``run_dos_watcom_matrix.sh``
    ``--arch <list>`` flags, defaulting to ``"I86,I386"``.

    Args:
        repo_dir (str): Root directory of the consuming project. Defaults to ``"."``.
        environ (Optional[MutableMapping[str, str]]): Optional environment mapping
            inspected for ``MSDOS_ARCHS`` and ``DOS_MATRIX_ARCH``.

    Returns:
        str: Comma-separated uppercase MS-DOS architecture list (e.g., ``"I386"`` or ``"I86,I386"``).
    """
    env = environ if environ is not None else os.environ
    for env_key in ("MSDOS_ARCHS", "DOS_MATRIX_ARCH"):
        raw_env = env.get(env_key, "").strip()
        if raw_env:
            return raw_env

    wf_dir = os.path.join(repo_dir, ".github", "workflows")
    if not os.path.isdir(wf_dir):
        return "I86,I386"

    input_re = re.compile(
        r"^\s*msdos_archs\s*:\s*(?:'([^']+)'|\"([^\"]+)\"|([^\s#]+))\s*(?:#.*)?$",
        re.IGNORECASE,
    )
    cli_re = re.compile(
        r"--arch(?:=|\s+)(?:'([^']+)'|\"([^\"]+)\"|([A-Za-z0-9_,]+))",
        re.IGNORECASE,
    )
    discovered: list[str] = []
    for fname in sorted(os.listdir(wf_dir)):
        if not fname.endswith((".yml", ".yaml")):
            continue
        fpath = os.path.join(wf_dir, fname)
        if not os.path.isfile(fpath):
            continue
        with open(fpath, "r", encoding="utf-8", errors="ignore") as fh:
            for line in fh:
                if line.lstrip().startswith("#"):
                    continue
                for regex in (input_re, cli_re):
                    match = regex.search(line)
                    if match:
                        raw_val = next(g for g in match.groups() if g is not None)
                        for tok in re.findall(r"[A-Za-z0-9]+", raw_val):
                            up_tok = tok.upper()
                            if up_tok == "ALL":
                                for arch_cand in ("I86", "I386"):
                                    if arch_cand not in discovered:
                                        discovered.append(arch_cand)
                            elif up_tok in ("I86", "I386") and up_tok not in discovered:
                                discovered.append(up_tok)
    return ",".join(discovered) if discovered else "I86,I386"


def has_msdos_watcom() -> bool:
    """Check whether host prerequisites for standalone OpenWatcom + QEMU MS-DOS testing exist.

    Returns:
        bool: ``True`` if POSIX ``sh``, ``ruby``, ``cmake``, QEMU x86, ``c-ci`` DOS
        scripts, and ``bento`` exist on the host.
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


def get_badge_color(pct: float) -> str:
    """Determine the shields.io badge color name for a coverage percentage.

    Args:
        pct (float): Coverage percentage in ``0.0..100.0``.

    Returns:
        str: Shields.io color string.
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


def _compute_header_doc_coverage(include_dir: str = "include") -> float:
    """Estimate C header declaration documentation coverage under ``include_dir``.

    Args:
        include_dir (str): Directory tree scanned for ``.h`` header files.

    Returns:
        float: Percentage (``0.0..100.0``) of top-level declarations preceded by comments.
    """
    if not os.path.exists(include_dir):
        return 0.0

    total_decls = 0
    doc_decls = 0
    for root, _, files in os.walk(include_dir):
        for file_name in files:
            if not file_name.endswith(".h"):
                continue
            with open(
                os.path.join(root, file_name),
                "r",
                encoding="utf-8",
                errors="ignore",
            ) as fh:
                lines = fh.readlines()
            for i, line in enumerate(lines):
                if not line or line[0].isspace():
                    continue
                s = line.strip()
                if not s or s.startswith(("#", "/*", "*", "//")):
                    continue
                is_decl = (
                    "_API" in s
                    or "_EXPORT" in s
                    or (s.startswith("extern ") and "(" in s)
                    or (
                        s.startswith(
                            (
                                "void ",
                                "int ",
                                "char ",
                                "ui_error_t ",
                                "bool ",
                                "ui_bool_t ",
                            )
                        )
                        and "(" in s
                    )
                    or bool(
                        re.match(
                            r"^(?:typedef\s+)?(?:struct|enum)\s+[a-zA-Z0-9_]+\s*\{", s
                        )
                    )
                )

                if is_decl:
                    total_decls += 1
                    j = i - 1
                    while j >= 0 and lines[j].strip() == "":
                        j -= 1
                    if j >= 0 and ("*/" in lines[j] or "//" in lines[j]):
                        doc_decls += 1

    return (doc_decls / total_decls) * 100.0 if total_decls > 0 else 0.0


def _run_cppcheck_job(base_env: dict[str, str]) -> None:
    """Execute the ``cppcheck`` pre-commit job when explicitly enabled via ``C_CI_ENABLE_CPPCHECK=1``.

    Args:
        base_env (Dict[str, str]): Per-project isolated environment dictionary.
    """
    enabled = base_env.get("C_CI_ENABLE_CPPCHECK", "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    )
    if enabled and is_tool("cppcheck"):
        print("Running cppcheck...")
        dirs = [d for d in ("src", "include") if os.path.isdir(d)]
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
            run_cmd(cmd, env=base_env, check=False)
        else:
            print("No src or include directory found. Skipping cppcheck.")
    else:
        print("cppcheck not found or disabled. Skipping.")


def _run_build_job(toolchain: str | None, base_env: dict[str, str]) -> None:
    """Execute the ``build`` pre-commit job for ``toolchain`` under an isolated lock and env.

    Args:
        toolchain (Optional[str]): Requested compiler toolchain name.
        base_env (Dict[str, str]): Per-project isolated environment dictionary.
    """
    if not os.path.exists("CMakeLists.txt"):
        print("No CMakeLists.txt found in current directory. Skipping build.")
        return

    slug = base_env["C_CI_PROJECT_SLUG"]

    if toolchain == "gcc" and has_gcc():
        build_dir = ensure_build_dir("build_gcc")
        with project_lock(
            os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
            label=f"{slug}:build_gcc",
        ):
            env = base_env.copy()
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
        build_dir = ensure_build_dir("build_clang")
        with project_lock(
            os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
            label=f"{slug}:build_clang",
        ):
            env = base_env.copy()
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
        build_dir = ensure_build_dir("build_msvc2005_wine_static")
        with project_lock(
            os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
            label=f"{slug}:msvc_2005_wine",
        ):
            sh_script = resolve_c_ci_script("build_msvc2005_wine.sh")
            if sh_script and os.name != "nt":
                run_cmd(["sh", sh_script], env=base_env)
            else:
                script_path = resolve_c_ci_script("build_msvc2005_wine.cmd")
                if not script_path:
                    print("Could not find build_msvc2005_wine.cmd")
                    sys.exit(1)
                run_cmd(["wine", "cmd", "/c", script_path], env=base_env)
    elif toolchain == "msvc_2026_wine" and has_msvc_2026_wine():
        sh_script = resolve_c_ci_script("build_msvc_wine.sh")
        if sh_script and os.name != "nt":
            shared_dir = ensure_build_dir("build_msvc_wine_shared")
            ensure_build_dir("build_msvc_wine_static")
            with project_lock(
                os.path.join(os.path.realpath(shared_dir), ".cci_toolchain.lock"),
                label=f"{slug}:msvc_2026_wine",
            ):
                run_cmd(["sh", sh_script], env=base_env)
        else:
            shared_dir = ensure_build_dir("build_msvc2026_wine_shared")
            script_path = resolve_c_ci_script("build_msvc2026_wine.cmd")
            if not script_path:
                print("Could not find build_msvc2026_wine.cmd")
                sys.exit(1)
            with project_lock(
                os.path.join(os.path.realpath(shared_dir), ".cci_toolchain.lock"),
                label=f"{slug}:msvc_2026_wine",
            ):
                run_cmd(["wine", "cmd", "/c", script_path], env=base_env)
    elif toolchain == "msvc" and has_msvc():
        build_dir = ensure_build_dir("build_msvc")
        with project_lock(
            os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
            label=f"{slug}:build_msvc",
        ):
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
                env=base_env,
            )
            run_cmd(["cmake", "--build", build_dir], env=base_env)
    elif toolchain == "mingw" and has_mingw():
        build_dir = ensure_build_dir("build_mingw")
        with project_lock(
            os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
            label=f"{slug}:build_mingw",
        ):
            env = base_env.copy()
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
        with project_lock(
            os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
            label=f"{slug}:build_cygwin",
        ):
            env = base_env.copy()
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
            return
        build_sh = resolve_c_ci_script("build_dos_watcom.sh")
        if build_sh and is_tool("sh") and is_tool("cmake"):
            env = base_env.copy()
            env["MSDOS_ARCHS"] = resolve_msdos_workflow_archs(".", environ=env)
            run_cmd(["sh", build_sh], env=env)
        else:
            print(
                "OpenWatcom DOS build script or prerequisites not found on this host. Skipping."
            )
    else:
        print(
            f"Toolchain {toolchain} not found or not supported on this OS. Skipping build."
        )


def _run_test_job(toolchain: str | None, base_env: dict[str, str]) -> None:
    """Execute the ``test`` pre-commit job for ``toolchain`` under an isolated lock and env.

    Args:
        toolchain (Optional[str]): Requested compiler toolchain name.
        base_env (Dict[str, str]): Per-project isolated environment dictionary.
    """
    if toolchain == "msdos":
        if not is_msdos_opted_in("."):
            print(
                "MS-DOS testing not opted in (set msdos_testing: true in workflow or MSDOS_TESTING=1). Skipping."
            )
            return
        if not has_msdos_watcom():
            print(
                "MS-DOS QEMU/Bento/OpenWatcom prerequisites not available on this host. Skipping."
            )
            return
        matrix_sh = resolve_c_ci_script("run_dos_watcom_matrix.sh")
        if not matrix_sh:
            print("run_dos_watcom_matrix.sh not found. Skipping.")
            return
        os_targets = base_env.get("MSDOS_VERSIONS", "msdos")
        arch_targets = resolve_msdos_workflow_archs(".", environ=base_env)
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
            ],
            env=base_env,
        )
        return

    if toolchain in ("msvc_2005_wine", "msvc_2026_wine"):
        print("Tests already run during build script.")
        return

    build_dir = f"build_{toolchain}"
    if not os.path.exists(build_dir):
        print(f"Build directory {build_dir} not found. Skipping test.")
        return

    slug = base_env["C_CI_PROJECT_SLUG"]
    with project_lock(
        os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
        label=f"{slug}:test_{toolchain}",
    ):
        env = base_env.copy()
        if toolchain == "mingw" and os.name != "nt":
            winepath = (
                "/usr/lib/gcc/x86_64-w64-mingw32/13-win32;/usr/x86_64-w64-mingw32/lib;"
                + os.path.abspath(os.path.join(build_dir, "bin"))
            )
            env["WINEPATH"] = winepath

        env["_NO_DEBUG_HEAP"] = "1"
        ctest_cfg = "Release" if toolchain == "clang" else "Debug"
        run_cmd(
            ["ctest", "-C", ctest_cfg, "--output-on-failure"],
            cwd=build_dir,
            env=env,
        )


def _run_valgrind_job(toolchain: str | None, base_env: dict[str, str]) -> None:
    """Execute the ``valgrind`` pre-commit job on Linux for ``gcc`` or ``clang``.

    Args:
        toolchain (Optional[str]): Requested compiler toolchain (``"gcc"`` or ``"clang"``).
        base_env (Dict[str, str]): Per-project isolated environment dictionary.
    """
    is_supported = (
        toolchain in ("gcc", "clang")
        and is_tool("valgrind")
        and sys.platform.startswith("linux")
        and (
            (toolchain == "gcc" and has_gcc()) or (toolchain == "clang" and has_clang())
        )
    )
    if not is_supported:
        print("Valgrind skipped.")
        return

    build_dir = f"build_{toolchain}"
    if not os.path.exists(build_dir):
        print(f"Build directory {build_dir} not found. Skipping valgrind.")
        return

    slug = base_env["C_CI_PROJECT_SLUG"]
    with project_lock(
        os.path.join(os.path.realpath(build_dir), ".cci_toolchain.lock"),
        label=f"{slug}:valgrind_{toolchain}",
    ):
        print("Running valgrind on tests...")
        env = base_env.copy()
        env["RUNNING_UNDER_VALGRIND"] = "1"
        for dp, _dn, filenames in os.walk(build_dir):
            if "_deps" in dp:
                continue
            for file_name in filenames:
                full_bin = os.path.join(dp, file_name)
                if (
                    "test" in file_name.lower()
                    and os.access(full_bin, os.X_OK)
                    and not file_name.endswith((".c", ".h", ".sh", ".py", ".lock"))
                    and "parson" not in file_name.lower()
                ):
                    cmd = ["valgrind", "--leak-check=full", "--error-exitcode=1"]
                    if os.path.exists(".valgrind.supp"):
                        cmd.append(
                            f"--suppressions={os.path.abspath('.valgrind.supp')}"
                        )
                    rel_f = os.path.relpath(full_bin, build_dir)
                    cmd.append("." + os.sep + rel_f)
                    run_cmd(cmd, cwd=build_dir, env=env)
        print("Valgrind clean.")


def _run_shields_job(base_env: dict[str, str]) -> None:
    """Update documentation and test coverage shields in ``README.md``.

    Args:
        base_env (Dict[str, str]): Per-project isolated environment dictionary.
    """
    if os.path.exists(os.path.join("scripts", "pre_commit.py")):
        print("Running repo-specific pre_commit.py for shields...")
        run_cmd(
            [sys.executable, os.path.join("scripts", "pre_commit.py"), "shields"],
            env=base_env,
        )
        return
    if os.path.exists(os.path.join("scripts", "update_shields.py")):
        print("Running custom scripts/update_shields.py...")
        run_cmd(
            [sys.executable, os.path.join("scripts", "update_shields.py")],
            env=base_env,
        )
        return
    if os.path.exists(os.path.join("scripts", "update_badges.py")):
        print("Running custom scripts/update_badges.py...")
        run_cmd(
            [sys.executable, os.path.join("scripts", "update_badges.py")],
            env=base_env,
        )
        return
    if os.path.exists(os.path.join("scripts", "update_badges.sh")):
        print("Running custom scripts/update_badges.sh...")
        bash_bin = (
            "C:\\Program Files\\Git\\bin\\bash.exe"
            if os.name == "nt"
            else (shutil.which("bash") or "sh")
        )
        run_cmd([bash_bin, os.path.join("scripts", "update_badges.sh")], env=base_env)
        return

    print("Updating generic shields...")
    doc_cov = _compute_header_doc_coverage("include")

    test_cov: float | None = None
    if os.name != "nt" and is_tool("gcovr") and os.path.exists("build_gcc"):
        slug = base_env["C_CI_PROJECT_SLUG"]
        with project_lock(
            os.path.join(os.path.realpath("build_gcc"), ".cci_toolchain.lock"),
            label=f"{slug}:shields_gcovr",
        ):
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
                env=base_env,
                check=False,
            )
            if res.returncode == 0:
                match = re.search(r"lines:\s+([0-9.]+)%", res.stdout)
                if match:
                    test_cov = float(match.group(1))

    doc_color = get_badge_color(doc_cov)
    doc_shield = f"[![Doc Coverage](https://img.shields.io/badge/docs-{doc_cov:.0f}%25-{doc_color}.svg)](#)"

    test_shield = ""
    if test_cov is not None:
        test_color = get_badge_color(test_cov)
        test_shield = f"[![Test Coverage](https://img.shields.io/badge/coverage-{test_cov:.0f}%25-{test_color}.svg)](#)"

    if os.path.exists("README.md"):
        with open("README.md", "r", encoding="utf-8") as fh:
            readme = fh.read()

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

        with open("README.md", "w", encoding="utf-8") as fh:
            fh.write(readme)


def main() -> None:
    """Parse CLI arguments and dispatch the requested pre-commit matrix job."""
    if len(sys.argv) < 2:
        print(
            "Usage: python precommit_matrix.py [cppcheck|build|test|valgrind|shields] [toolchain]"
        )
        sys.exit(1)

    job = sys.argv[1]
    toolchain = sys.argv[2] if len(sys.argv) > 2 else None
    isolated_env = prepare_isolated_env(".")

    if job == "cppcheck":
        _run_cppcheck_job(isolated_env)
    elif job == "build":
        _run_build_job(toolchain, isolated_env)
    elif job == "test":
        _run_test_job(toolchain, isolated_env)
    elif job == "valgrind":
        _run_valgrind_job(toolchain, isolated_env)
    elif job == "shields":
        _run_shields_job(isolated_env)
    else:
        print(f"Unknown job: {job}")
        sys.exit(1)

    sys.exit(0)


if __name__ == "__main__":
    main()
