#!/usr/bin/env python3
"""Install locally built picture readers into installed local engine packages, with backups and manifest updates.

The two readers are the standalone CPU and HIP programs built from terminal/tools/vision:

    strata-vision.exe       (CPU, built by build_vision_reader_pgo.ps1 -NoPgo [-Step cpu])
    strata-vision-hip.exe   (HIP gfx1101, same script [-Step hip])

`add_local_build.ps1` packages only strata.exe + the DLLs it finds + BUILD.json, and a shape package is assembled on
the official base (whose readers can be an older generation).  This copies the freshly built pair into named
packages, declares them in BUILD.json (vision / vision_cpu / vision_gpu / vision_archs, and rocm/bin in lib_dirs),
and rewrites those entries (plus BUILD.json itself) in engine-component.json so `strata components engines` and the
Control's verify still pass.  Everything replaced is backed up first.

    python tools/hip-local/install_vision_readers.py --package <package folder> [--package ...]

Defaults: readers from <Work>\\vision-pgo\\{cpu-nopgo,hip-nopgo}\\bin; backup under <Work>\\vision-pgo\\backup-<stamp>\\.
Override with --cpu / --hip / --backup-dir.  Nothing is stopped, restarted or downloaded.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import sys
import time
from pathlib import Path

CPU_NAME = "strata-vision.exe"
GPU_NAME = "strata-vision-hip.exe"
VISION_ARCHS = ["gfx1101"]


def default_work() -> Path:
    env = os.environ.get("STRATA_WORK")
    if env:
        return Path(env)
    repo = Path(__file__).resolve().parents[2]
    return repo.parent / "strata-hip-build"


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def package_tag(folder: Path) -> str:
    parts = [p.lower() for p in folder.parts]
    version = folder.name
    try:
        version = json.loads((folder / "BUILD.json").read_text(encoding="utf-8-sig")).get("version") or version
    except (OSError, ValueError):
        pass
    if "shapes" in parts:
        i = len(parts) - 1 - parts[::-1].index("shapes")
        shape = folder.parts[i + 1] if i + 1 < len(folder.parts) else "shape"
        return f"{shape}-{version}".replace(".", "_")
    return f"main-{version}".replace(".", "_")


def install(folder: Path, cpu: Path, hip: Path, backup_root: Path) -> list[str]:
    if not folder.is_dir():
        raise SystemExit(f"missing package folder: {folder}")
    for name in ("engine-component.json", "BUILD.json"):
        if not (folder / name).is_file():
            raise SystemExit(f"{folder} has no {name}; not a Strata engine package")
    man_p = folder / "engine-component.json"
    bj_p = folder / "BUILD.json"
    # Read everything before touching the folder.
    man = json.loads(man_p.read_text(encoding="utf-8-sig"))
    bj = json.loads(bj_p.read_text(encoding="utf-8-sig"))
    files = man.get("files")
    if not isinstance(files, list):
        raise SystemExit(f"{man_p} has no files list")
    bdir = backup_root / package_tag(folder)
    bdir.mkdir(parents=True, exist_ok=True)
    for p in (man_p, bj_p, folder / CPU_NAME, folder / GPU_NAME):
        if p.is_file():
            if p.stat().st_size > 50 * 1024 * 1024:
                raise SystemExit(f"refusing to back up unexpected large file {p}")
            shutil.copy2(p, bdir / p.name)
    # The two readers.
    for src, dst_name in ((cpu, CPU_NAME), (hip, GPU_NAME)):
        dst = folder / dst_name
        shutil.copy2(src, dst)
        print(f"  copied {dst_name:<22} <- {src}  ({dst.stat().st_size:,} bytes  sha256 {sha256(dst)[:16]})")
    # BUILD.json: what vision_reader.find/choose and package_lib_dirs read.
    bj["vision"] = "cpu+hip"
    bj["vision_cpu"] = CPU_NAME
    bj["vision_gpu"] = GPU_NAME
    bj["vision_archs"] = list(VISION_ARCHS)
    lib_dirs = bj.get("lib_dirs")
    if not isinstance(lib_dirs, list):
        lib_dirs = []
    if "rocm/bin" not in lib_dirs:
        lib_dirs.append("rocm/bin")
    bj["lib_dirs"] = lib_dirs
    bj_p.write_text(json.dumps(bj, indent=1) + "\n", encoding="utf-8")
    # Manifest: rewrite/add the readers and the changed BUILD.json.
    by = {e.get("path"): e for e in files if isinstance(e, dict)}
    for nm in (CPU_NAME, GPU_NAME, "BUILD.json"):
        p = folder / nm
        rec = {"path": nm, "sha256": sha256(p), "bytes": p.stat().st_size}
        if nm in by:
            by[nm].update(rec)
        else:
            entry = dict(rec)
            files.append(entry)
            by[nm] = entry
        print(f"    manifest {nm:<22} {rec['sha256'][:16]}  {rec['bytes']:,} bytes")
    man_p.write_text(json.dumps(man, indent=2) + "\n", encoding="utf-8")
    print(f"  BUILD.json vision={bj['vision']} vision_archs={bj['vision_archs']} lib_dirs={bj['lib_dirs']}  manifest entries={len(files)}")
    return [str(bdir)]


def main(argv=None) -> int:
    work = default_work()
    vroot = work / "vision-pgo"
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cpu", type=Path, default=vroot / "cpu-nopgo" / "bin" / CPU_NAME, help="locally built CPU reader")
    ap.add_argument("--hip", type=Path, default=vroot / "hip-nopgo" / "bin" / GPU_NAME, help="locally built HIP reader")
    ap.add_argument("--package", action="append", type=Path, required=True, help="installed package folder (repeatable)")
    ap.add_argument("--backup-dir", type=Path, default=None, help="default <Work>\\vision-pgo\\backup-<stamp>")
    a = ap.parse_args(argv)
    for p in (a.cpu, a.hip):
        if not p.is_file():
            raise SystemExit(f"missing reader: {p} (build it with build_vision_reader_pgo.ps1 -NoPgo first)")
    backup_root = a.backup_dir or (vroot / ("backup-" + time.strftime("%Y%m%d-%H%M%S")))
    print(f"CPU reader : {a.cpu}  ({a.cpu.stat().st_size:,} bytes  sha256 {sha256(a.cpu)[:16]})")
    print(f"HIP reader : {a.hip}  ({a.hip.stat().st_size:,} bytes  sha256 {sha256(a.hip)[:16]})")
    print(f"backup dir : {backup_root}")
    for folder in a.package:
        print(f"== {folder}")
        install(folder, a.cpu, a.hip, backup_root)
    print("done: packages updated; restart serving so a new Control/engine reads the refreshed readers")
    return 0


if __name__ == "__main__":
    sys.exit(main())
