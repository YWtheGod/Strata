#!/usr/bin/env python3
"""Build a LOCAL Control component: this PC's own CPython under the official bundle's application and packages.

    python tools/packaging/package_control_local.py --version 0.1.70.37            # stage it under build/ and verify it
    python tools/packaging/package_control_local.py --version 0.1.70.37 --install  # and put it next to the official Control
    python tools/packaging/package_control_local.py --check 0.1.70.37              # re-verify an installed local Control

Why this exists: `packaging/package_terminal.py` builds the portable Control (a python-build-standalone interpreter,
hash-locked wheels, the same payload). That interpreter is a generic x86-64 build. This script keeps the official
component's payload and its exact package set, and swaps only the interpreter for the local one — here
`C:\\Users\\ywthe\\py312`, a CPython 3.12 built by Clang for this machine — then compiles every .pyc in the component
so no process of it pays compile cost at start. Nothing is downloaded: the wheels are the ones the official component
carries (they are cp312 win_amd64, and the local interpreter is 3.12, so they load unmodified).

The Control payload has no C/C++ of its own (23.9 MB, 850 files: Python, data, docs), so "compile for this machine"
means the interpreter and the bytecode, not a compiler run. The engine is a separate component
(`engine/`, built by the HIP/CUDA scripts under `build*/`).

What it writes (same layout the app's `stage-control.py` stages, so `strata update`'s hand-over and the app's
`findControl` both accept it): `python/`, `strata.py`, `strata_control/`, `strata_cli/`, `serve/`, `tools/`,
`setup.py`, `data/`, `VERSION`, `COMMIT`, `BUNDLE.json`. It never touches `active.json`: enabling the local Control
stays a manual step (see the folder's `HOW-TO-ENABLE.txt`).

With `--repo-terminal` it also lays this checkout's `terminal/` application (strata.py, strata_control/, strata_cli/,
serve/, tools/, setup.py) over the official payload, so the component runs the code that was built instead of the
release it was cut from. Without the flag the payload stays byte-identical to the official component's.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE))
import package_terminal as pt  # noqa: E402

#: The CPython to bundle: this machine's own build. Override with --python, or with STRATA_PY312 so a
#: different PC needs no flag (the scripts under tools/hip-local read the same variable).
LOCAL_PYTHON_DEFAULT = Path(os.environ.get("STRATA_PY312") or r"C:\Users\ywthe\py312")

#: The official component's names this build does not take over: the interpreter, the identity files, and what the
#: component wrote while it ran (its `marks` leases, crash dumps, bytecode caches).
SKIP_TOP = {"python", "BUNDLE.json", "VERSION", "COMMIT", "HOW-TO-ENABLE.txt", "marks", ".incoming"}
SKIP_NAMES = {"__pycache__", ".DS_Store", ".pytest_cache"}
SKIP_SUFFIX = (".pyc", ".dmp")

#: The interpreter's own files, from the local prefix: the executable, the DLLs it loads, the license. Everything else
#: at the top of a development prefix (`Scripts`, `bin`, `share`, `venvs`, hand-made folders) is not part of a bundle.
PY_KEEP_DIRS = ("DLLs", "include", "libs", "tcl")
PY_KEEP_FILES = re.compile(r"^(python\w*\.(exe|dll)|vcruntime140(_1)?\.dll|LICENSE\.txt|zlib1\.dll)$", re.IGNORECASE)
#: The stdlib folders a bundle never carries.
LIB_SKIP = {"site-packages", "test", "idle_test", "sitecustomize.py"}

#: The local interpreter must be a self-contained 3.12 for this machine: the official wheels are cp312 win_amd64, and
#: every extension module in them (numpy, PIL, psutil, regex) is loaded through the stable-ish 3.12 ABI.
LOCAL_PROBE = (
    "import sys, sysconfig, zlib, ssl, sqlite3, lzma, bz2, ctypes, multiprocessing, zoneinfo, selectors, select;"
    "print('interp ok', sys.version.split()[0], sysconfig.get_platform(), sys.maxsize > 2**32)")
#: The application's packages, the full set the component's BUNDLE.json lists — not only the serving ones.
DEEP_PROBE = (pt.PROBE + "; import textual, rich, pygments, certifi, urllib3, charset_normalizer, idna, colorama,"
              " truststore, platformdirs, typing_extensions, markupsafe, jinja2, mdurl, linkify_it, mdit_py_plugins;"
              " print('packages ok')")
#: The WMI guard (package_terminal.SITECUSTOMIZE) plus this machine's platform-tag override: a Clang-built 64-bit
#: 3.12 reports `win32` from sysconfig, which sends pip and every wheel-tag reader to the wrong archive.
PLATFORM_FIX = '''
#: This machine's interpreter reports "win32" from sysconfig.get_platform() although it is 64-bit, which makes
#: wheel-tag readers (pip, `packaging.tags`) look for win32 packages. Corrected here, in every process of this bundle.
import sysconfig as _sc
_orig_get_platform = _sc.get_platform


def _get_platform():
    platform = _orig_get_platform()
    if sys.maxsize > 2 ** 32 and platform == "win32":
        return "win-amd64"
    return platform


_sc.get_platform = _get_platform
'''


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def link_or_copy(src: Path, dst: Path) -> None:
    """A real copy. Never a hardlink: the component this build is taken from may be running (the desktop app starts
    its Control's `python.exe`), and two names for one file mean the build would be writing into a DLL that is mapped
    in memory — `CopyFile2` fails with a sharing violation, and the installed component would share interpreter files
    with the official one anyway. A copy is a few seconds on a local disk, and it is independent."""
    shutil.copy2(src, dst)


def mirror(src: Path, dst: Path, *, skip_top: set[str] = frozenset(), keep_pdb: bool = False,
           keep_bytecode: bool = False, skip_file=None) -> tuple[int, int]:
    """Copy a tree. `skip_top` names what to leave out at the top of the tree (folders and files alike);
    `skip_file(rel_path, name)` decides deeper files; crash dumps and debug files never come along, and neither do
    `__pycache__` and `.pyc` unless `keep_bytecode` asks for them - this build's whole point is the bytecode compiled
    in step 5, so the install copy must carry it. `copy2` keeps both mtimes, and a timestamp-based `.pyc` header
    records the source's mtime and size, so a copied pair stays valid where it lands."""
    files = total = 0
    skip_names = SKIP_NAMES if not keep_bytecode else SKIP_NAMES - {"__pycache__"}
    skip_suffix = SKIP_SUFFIX if keep_pdb else SKIP_SUFFIX + (".pdb",)
    if keep_bytecode:
        skip_suffix = tuple(s for s in skip_suffix if s != ".pyc")
    for dirpath, dirnames, filenames in os.walk(src):
        rel = Path(dirpath).relative_to(src)
        if rel == Path("."):
            dirnames[:] = [d for d in dirnames if d not in skip_names and d not in skip_top]
        else:
            dirnames[:] = [d for d in dirnames if d not in skip_names]
        target = dst / rel
        target.mkdir(parents=True, exist_ok=True)
        for name in filenames:
            if rel == Path(".") and name in skip_top:
                continue
            if name in SKIP_NAMES or any(name.endswith(s) for s in skip_suffix):
                continue
            if skip_file and skip_file(str(rel), name):
                continue
            link_or_copy(Path(dirpath) / name, target / name)
            files += 1
            total += (target / name).stat().st_size
    return files, total


def mirror_python(prefix: Path, dst: Path, *, with_pdb: bool) -> dict:
    """The local interpreter as the bundle's `python/`: executable + DLLs + include/libs/tcl + the stdlib without its
    packages. Its own site-packages are deliberately not taken (the official component's locked set is)."""
    dst.mkdir(parents=True, exist_ok=True)
    kept, dropped = [], []
    for entry in sorted(prefix.iterdir()):
        name = entry.name
        if entry.is_dir():
            if name in PY_KEEP_DIRS:
                mirror(entry, dst / name, keep_pdb=with_pdb)
                kept.append(name + "/")
            else:
                dropped.append(name + "/")
            continue
        if name.endswith(".pdb") and not with_pdb:
            dropped.append(name)
            continue
        if PY_KEEP_FILES.match(name):
            link_or_copy(entry, dst / name)
            kept.append(name)
        else:
            dropped.append(name)
    lib = prefix / "Lib"
    if not lib.is_dir():
        raise SystemExit(f"{prefix} has no Lib/: not a CPython prefix I can bundle")
    mirror(lib, dst / "Lib", skip_top=set(LIB_SKIP), keep_pdb=with_pdb)
    return {"kept": kept, "dropped": dropped}


def local_identity(prefix: Path) -> dict:
    """What the local interpreter says it is, and the digest of the DLL every process of this bundle maps."""
    py = prefix / "python.exe"
    code = ("import json, sys, sysconfig;"
            "print(json.dumps({'version': sys.version.split()[0], 'compiler': sys.version.split('(')[-1].split(')')[0]"
            " if '(' in sys.version else sys.compiler, 'executable': sys.executable,"
            " 'platform': sysconfig.get_platform(), 'pointer_size': sys.maxsize > 2**32,"
            " 'optimize': sys.flags.optimize}))")
    out = subprocess.run([str(py), "-c", code], capture_output=True, text=True, check=True, env=_clean_env()).stdout
    info = json.loads(out.strip().splitlines()[-1])
    info["python312_sha256"] = sha256(prefix / "python312.dll")
    info["prefix"] = str(prefix)
    return info


def _clean_env(**extra) -> dict:
    env = {**os.environ, "PYTHONNOUSERSITE": "1", "STRATA_NO_ACQUIRE": "1"}
    for key in ("PYTHONHOME", "PYTHONPATH", "PYTHONSTARTUP", "VIRTUAL_ENV", "STRATA_PYTHON", "STRATA_NATIVE_PYTHON"):
        env.pop(key, None)
    return {**env, **extra}


def run(py: Path, args: list[str], cwd: Path, *, timeout: int = 180, dont_write_bytecode: bool = True) -> subprocess.CompletedProcess:
    env = _clean_env(PYTHONDONTWRITEBYTECODE="1" if dont_write_bytecode else "0")
    return subprocess.run([str(py), *(["-B"] if dont_write_bytecode else []), *args], capture_output=True, text=True,
                          cwd=str(cwd), env=env, timeout=timeout)


def overlay_repo_terminal(terminal: Path, stage: Path) -> tuple[int, int]:
    """Replace the payload's application files with this checkout's. A local build should run the source tree it was
    built from: the NC endpoint, a launcher fix or a server change in `terminal/` otherwise never reaches the running
    component, because the payload comes from the official release. Only files the payload already carries are
    replaced — a new file in the checkout is not smuggled in, and tests, fixtures and caches stay the official
    component's (the release omits them too)."""
    replaced = skipped = 0
    for dirpath, dirnames, filenames in os.walk(terminal):
        rel = Path(dirpath).relative_to(terminal)
        if rel.parts and rel.parts[0] == "tests":
            dirnames[:] = []
            continue
        dirnames[:] = [d for d in dirnames if d not in SKIP_NAMES and d != "fixtures"]
        for name in filenames:
            if name in SKIP_NAMES or name.startswith("test_") or any(name.endswith(s) for s in SKIP_SUFFIX):
                continue
            target = stage / rel / name
            if target.exists():
                link_or_copy(Path(dirpath) / name, target)
                replaced += 1
            else:
                skipped += 1
    return replaced, skipped


def precompile(root: Path, py: Path, jobs: int = 0) -> dict:
    """Compile every .py in the component to .pyc with the bundle's own interpreter, so the first start of a command
    does not parse 850 application files and the stdlib. The official archive leaves this to the user's first run;
    a local build has one machine to serve, so it pays the cost once at build time."""
    targets = [root / "python" / "Lib", root / "python" / "DLLs"]
    targets += [p for p in (root / "strata.py", root / "strata_control", root / "strata_cli", root / "serve",
                            root / "tools", root / "setup.py", root / "ref", root / "bench") if p.exists()]
    started = time.time()
    done = run(py, ["-m", "compileall", "-q", "-j", str(jobs), *[str(t) for t in targets]], root, timeout=900,
               dont_write_bytecode=False)
    count = sum(1 for _ in root.rglob("*.pyc"))
    return {"seconds": round(time.time() - started, 1), "pyc": count, "returncode": done.returncode,
            "stderr": done.stderr.strip()[-500:]}


def check(folder: Path, version: str) -> int:
    """The checks the official staging scripts run, plus the two this build must not break: the platform-tag override
    and the local interpreter's own completeness. Mirrors app/desktop/scripts/stage-control.py --check."""
    py = folder / "python" / "python.exe"
    problems = [f"missing {need}" for need in (py, folder / "strata.py", folder / "strata_control",
                                               folder / "serve" / "server.py", folder / "BUNDLE.json",
                                               folder / "setup.py", folder / "tools" / "strata_mcp.py",
                                               folder / "data" / "draft_vocab.bin") if not need.exists()]
    if problems:
        print("\n".join(problems), file=sys.stderr)
        return 1
    steps = [("interpreter", LOCAL_PROBE),
             ("packages", DEEP_PROBE),
             ("wmi guard", "import sys, platform; assert sys.modules.get('_wmi') is None, 'the WMI guard is gone'; "
                           "print('wmi guard ok', platform.system())"),
             ("platform tag", "import sysconfig; assert sysconfig.get_platform() == 'win-amd64', sysconfig.get_platform(); "
                              "print('platform tag ok')")]
    for label, code in steps:
        done = run(py, ["-c", code], folder)
        print(f"  {label:12} {done.stdout.strip() or done.stderr.strip()[-400:]}")
        if done.returncode:
            return done.returncode
    print(f"  {'bytecode':12} {sum(1 for _ in folder.rglob('*.pyc'))} pyc on disk")
    started = time.time()
    version_run = run(py, [str(folder / "strata.py"), "--version"], folder)
    elapsed = (time.time() - started) * 1000
    print(f"  {'version':12} {version_run.stdout.strip() or version_run.stderr.strip()[-400:]} ({elapsed:.0f} ms)")
    if version_run.returncode:
        return version_run.returncode
    if version and version not in version_run.stdout:
        print(f"  version is not {version}: {version_run.stdout.strip()}", file=sys.stderr)
        return 1
    probe = ("import sys; sys.path.insert(0, %r); import importlib.util as u; s = u.spec_from_file_location('s', %r); "
             "m = u.module_from_spec(s); s.loader.exec_module(m); import iq_pack, strata_pack, pack_index, mtp_fetch; "
             "print('installer ok: %%d models, %%d families' %% (len(m.MODELS), len(m.FAMILIES)))") % (
                str(folder / "tools"), str(folder / "setup.py"))
    installer = run(py, ["-c", probe], folder)
    print(f"  {'installer':12} {installer.stdout.strip() or installer.stderr.strip()[-400:]}")
    return installer.returncode


def startup_ms(folder: Path, runs: int = 5) -> float:
    """Median `strata.py --version` wall time in this folder (the component's own start cost)."""
    py = folder / "python" / "python.exe"
    samples = []
    for _ in range(runs):
        started = time.perf_counter()
        run(py, [str(folder / "strata.py"), "--version"], folder)
        samples.append((time.perf_counter() - started) * 1000)
    samples.sort()
    return round(samples[len(samples) // 2], 1)


def newest_official(base: Path, version: str) -> Path:
    """The newest Control component that is not a local build.

    The version number cannot say which is which: an official Control carries four parts as of 0.1.75.0, and a local
    build adds a fourth of its own (0.1.75.37) - so "at most three parts" (the old rule) left this machine with no base
    at all once 0.1.75.0 arrived. The marker is BUNDLE.json: this script records a `local` block, an official
    component has none."""
    folders = []
    for d in base.iterdir():
        if not d.is_dir() or d.name == version or not re.fullmatch(r"[0-9]+(\.[0-9]+){1,3}", d.name):
            continue
        try:
            record = json.loads((d / "BUNDLE.json").read_text(encoding="utf-8-sig"))
        except (OSError, ValueError):
            continue
        if record.get("local"):
            continue                                     # a local build: never its own base, or a base for the next one
        folders.append(d)
    if not folders:
        raise SystemExit(f"no official Control component under {base}")
    return max(folders, key=lambda d: tuple(int(p) for p in d.name.split(".")) + (0,) * (4 - len(d.name.split("."))))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--version", default="0.1.70.37", help="the version to write (the fourth number marks the local build)")
    ap.add_argument("--base", type=Path, help="the official Control component to take over (default: the newest installed one)")
    ap.add_argument("--components", type=Path, help="the components folder (default: %%LOCALAPPDATA%%/Strata/components)")
    ap.add_argument("--python", type=Path, default=LOCAL_PYTHON_DEFAULT, help="the local CPython prefix to bundle")
    ap.add_argument("--out", type=Path, help="where to stage (default: <components>/build)")
    ap.add_argument("--install", action="store_true", help="copy the verified folder into <components>/control/<version>")
    ap.add_argument("--check", metavar="VERSION", help="only verify an installed local Control, then exit")
    ap.add_argument("--archive", action="store_true", help="also write the zip and its manifest (evidence; slow, the folder itself runs)")
    ap.add_argument("--with-pdb", action="store_true", help="keep the interpreter's .pdb debug files")
    ap.add_argument("--no-compile", action="store_true", help="skip the .pyc pass (the official bundles do this)")
    ap.add_argument("--repo-terminal", action="store_true",
                    help="replace the payload's application files with this checkout's terminal/ (run the built code)")
    ap.add_argument("--force", action="store_true", help="rebuild over an existing staging or install folder")
    ap.add_argument("--jobs", type=int, default=0, help="compileall jobs (0 = one per cpu)")
    a = ap.parse_args()

    version = a.version
    if not re.fullmatch(r"[0-9]+(\.[0-9]+){1,3}", version):
        raise SystemExit(f"not a version I can name a folder with: {version}")
    components = a.components or Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local") / "Strata" / "components"
    control_base = components / "control"
    if a.check:
        folder = control_base / a.check
        return check(folder, a.check)
    prefix = a.python.resolve()
    if not (prefix / "python.exe").is_file():
        raise SystemExit(f"no interpreter at {prefix}")
    base = (a.base or newest_official(control_base, version)).resolve()
    target = base.parent / version
    name = f"strata-control-local-{version}-{pt.host_target()}"
    stage = (a.out or components / "build") / name
    if stage.exists():
        if not a.force:
            raise SystemExit(f"{stage} exists (use --force to rebuild over it)")
        shutil.rmtree(stage)

    print(f"base      {base}")
    print(f"python    {prefix}")
    print(f"stage     {stage}")
    print(f"version   {version}")
    identity = local_identity(prefix)
    print(f"          python {identity['version']} ({identity['compiler']}), {identity['platform']}")

    # 1. the official component's application, packages and data, minus its interpreter and whatever it wrote while running
    files, size = mirror(base, stage, skip_top=set(SKIP_TOP))
    print(f"payload   {files} files, {size / 1e6:.1f} MB")
    # 1b. this checkout's own application, over the payload: the component runs the code that was built, not the
    #     release it was cut from. Off by default, so a plain build stays byte-identical to the official component.
    if a.repo_terminal:
        replaced, skipped = overlay_repo_terminal(REPO / "terminal", stage)
        print(f"repo      {replaced} application files replaced from terminal/, {skipped} left official (no counterpart)")
    # 2. this machine's interpreter in its place
    kept = mirror_python(prefix, stage / "python", with_pdb=a.with_pdb)
    print(f"python    kept {len(kept['kept'])} top-level names, dropped {', '.join(kept['dropped']) or 'nothing'}")
    # 3. the packages: exactly the ones the official component carries (cp312 win_amd64 wheels)
    site = base / "python" / "Lib" / "site-packages"
    if not site.is_dir():
        raise SystemExit(f"{base} has no site-packages to take over")
    files, size = mirror(site, stage / "python" / "Lib" / "site-packages")
    print(f"packages  {files} files, {size / 1e6:.1f} MB")
    # 4. pip out of the bundle (#5303) and the bundle's own sitecustomize: the WMI guard plus this machine's platform tag
    removed_pip = pt.drop_pip(stage, pt.host_target())
    sitecustom = stage / "python" / "Lib" / "site-packages" / "sitecustomize.py"
    sitecustom.write_text(pt.SITECUSTOMIZE.rstrip("\n") + "\n" + PLATFORM_FIX, encoding="utf-8", newline="\n")
    # 5. identity: VERSION is what the hand-over and the app compare, BUNDLE.json is what each records
    (stage / "VERSION").write_text(version + "\n", encoding="utf-8", newline="\n")
    for keep in ("COMMIT",):
        if (base / keep).is_file():
            shutil.copy2(base / keep, stage / keep)
    official = json.loads((base / "BUNDLE.json").read_text(encoding="utf-8"))
    record = {
        "schema_version": 1,
        "component": "strata-control",
        "version": version,
        "target": pt.host_target(),
        "local": {"base": official.get("version"), "base_python": official.get("python"),
                  "built_by": "tools/packaging/package_control_local.py",
                  "built_at": _dt.datetime.now().astimezone().isoformat(timespec="seconds"),
                  "bytecode": None, "start_ms": None, "start_ms_base": None,
                  "repo_terminal": bool(a.repo_terminal)},
        "python": {"version": identity["version"], "build": f"local:{identity['compiler']}",
                   "sha256": identity["python312_sha256"], "prefix": identity["prefix"],
                   "platform_fix": True},
        "lock": official.get("lock"),
        "installed": official.get("installed"),
        "archive": None,
        "acquires_at_runtime": False,
        "installer": official.get("installer"),
    }
    (stage / "BUNDLE.json").write_text(json.dumps(record, indent=1) + "\n", encoding="utf-8")
    if not a.no_compile:
        compiled = precompile(stage, stage / "python" / "python.exe", a.jobs)
        record["local"]["bytecode"] = compiled
        print(f"bytecode  {compiled['pyc']} pyc in {compiled['seconds']} s"
              + (f" (FAILED: {compiled['stderr']})" if compiled["returncode"] else ""))
        if compiled["returncode"]:
            return compiled["returncode"]
        (stage / "BUNDLE.json").write_text(json.dumps(record, indent=1) + "\n", encoding="utf-8")

    # 6. prove it: the checks the official scripts run, on the staged folder
    print("checks")
    if check(stage, version):
        return 1
    if (base / "python" / "python.exe").is_file():
        record["local"]["start_ms_base"] = startup_ms(base)
        record["local"]["start_ms"] = startup_ms(stage)
        print(f"start     official {record['local']['start_ms_base']} ms -> local {record['local']['start_ms']} ms"
              f" (median of 5 `strata.py --version`)")
        (stage / "BUNDLE.json").write_text(json.dumps(record, indent=1) + "\n", encoding="utf-8")

    # 7. the archive and its manifest (evidence and a rollback copy); off by default, the folder itself runs
    if a.archive:
        archive = pt.write_archive(stage, name, stage.parent, "zip")
        record["archive"] = {"name": archive.name, "sha256": sha256(archive), "bytes": archive.stat().st_size}
        (stage / "BUNDLE.json").write_text(json.dumps(record, indent=1) + "\n", encoding="utf-8")
        (archive.with_name(archive.name + ".manifest.json")).write_text(json.dumps(record, indent=1) + "\n",
                                                                        encoding="utf-8")
        print(f"archive   {archive} ({record['archive']['bytes'] / 1e6:.1f} MB, sha256 {record['archive']['sha256'][:16]}…)")

    if not a.install:
        print(f"\nstaged {version}: not installed. `--install` copies it into {target}.")
        return 0
    # 8. install: a real copy (never hardlinks, so this component is independent of the official one and of py312),
    #    under a temporary name, verified there, and only then named. active.json is not touched: enabling is manual.
    if target.exists():
        if not a.force:
            raise SystemExit(f"{target} exists (use --force to replace it)")
        # a rerun of the same version (the build number is pinned) replaces what is installed; on
        # Windows a read-only file makes plain shutil.rmtree give up, so clear the attribute first
        for p in target.rglob("*"):
            try:
                os.chmod(p, 0o777)
            except OSError:
                pass
        shutil.rmtree(target)
    incoming = target.with_name(target.name + ".incoming")
    shutil.rmtree(incoming, ignore_errors=True)
    mirror(stage, incoming, keep_bytecode=True)
    if not a.no_compile:
        # the bytecode is why this build is faster; never let the copy of it come up short
        staged, landed = sum(1 for _ in stage.rglob("*.pyc")), sum(1 for _ in incoming.rglob("*.pyc"))
        if landed != staged:
            print(f"the copy to {incoming} lost bytecode: {landed} pyc landed, {staged} were staged. "
                  f"{target} was NOT replaced.", file=sys.stderr)
            return 1
        print(f"bytecode  {landed} pyc carried into the installed folder")
    (incoming / "HOW-TO-ENABLE.txt").write_text(how_to_enable(version, target.parent / "active.json"),
                                                encoding="utf-8", newline="\n")
    if check(incoming, version):
        print(f"\nthe copy under {incoming} failed its checks: {target} was NOT replaced.", file=sys.stderr)
        return 1
    # The last step of a green build: name the verified copy. A freshly written folder can still be held
    # briefly by an indexer or an antivirus (WinError 5 on a folder whose files are all closed), and
    # failing here would discard a whole build for a handle that frees itself - retry instead.
    last = None
    for _attempt in range(5):
        try:
            incoming.rename(target)
            last = None
            break
        except OSError as e:
            last = e
            time.sleep(2)
    if last is not None:
        raise SystemExit(f"the copy under {incoming} passed its checks but could not be named {target} "
                         f"after 5 attempts: {last} - nothing was replaced")
    print(f"\ninstalled {version} at {target}")
    print((target / "HOW-TO-ENABLE.txt").read_text(encoding="utf-8"))
    return 0


def how_to_enable(version: str, pointer: Path) -> str:
    """The note left in the installed folder: what this build is, and the exact switch-over nobody performed for you."""
    return f"""Strata Control {version} — the local build: this machine's own CPython under the official component's application
and package set, with every .py of it compiled to .pyc. Nothing has been switched over. This folder is built, checked,
and left alone; `active.json` still names the official Control, and it stays that way until you write it yourself.

To run this Control, name it in the component pointer:

    Set-Content -Encoding utf8 -Path '{pointer}' -Value '{{"schema_version": 1, "folder": "{version}", "version": "{version}"}}'

The Terminal hands over to it when it starts (it compares this folder's VERSION against its own), and the desktop app
reads the same pointer and takes the newest Control it finds. Then check:

    strata --version

which should report build {version}. To verify this folder again without enabling it:

    python tools/packaging/package_control_local.py --check {version}

To go back: write the pointer with the official folder name instead, delete the pointer file, or run `strata update`.
"""


if __name__ == "__main__":
    raise SystemExit(main())
