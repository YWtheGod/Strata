#!/usr/bin/env python3
"""Drive a strata-vision reader on one picture (PGO collection / timing).

    python vision_collect.py --exe <strata-vision.exe|strata-vision-hip.exe> --mmproj <mmproj.gguf>
                             --image <picture> --out <embeddings.sve> [--gpu] [--threads N]
                             [--max-tokens N] [--repeat N] [--rocm-bin <dir>] [--label NAME]

Starts the reader in its resident stdio mode (READY, then ENC lines), encodes the picture --repeat
times and prints one summary line (tokens, median/min ms).  The reader's own stderr (model load,
GPU warm-up) goes to <out>.stderr.log so nothing can fill a pipe.

For a stage-1 reader (-fprofile-generate=<dir>) each normal exit (QUIT) writes one .profraw into
that baked-in directory; the caller merges them with llvm-profdata.
"""
import argparse
import os
import statistics
import subprocess
import sys


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--exe", required=True)
    ap.add_argument("--mmproj", required=True)
    ap.add_argument("--image", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--repeat", type=int, default=3)
    ap.add_argument("--threads", type=int, default=6)
    ap.add_argument("--max-tokens", type=int, default=0)
    ap.add_argument("--gpu", action="store_true")
    ap.add_argument("--rocm-bin", default="")
    ap.add_argument("--label", default="")
    ap.add_argument("--env", action="append", default=[])
    a = ap.parse_args()

    exe = os.path.abspath(a.exe)
    mmproj = os.path.abspath(a.mmproj)
    image = os.path.abspath(a.image)
    out = os.path.abspath(a.out)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    log_path = out + ".stderr.log"

    args = [exe, "--mmproj", mmproj, "--model", "x", "--tower", "own"]
    if a.gpu:
        args.append("--gpu")
    if a.threads:
        args += ["--threads", str(a.threads)]
    if a.max_tokens:
        args += ["--max-tokens", str(a.max_tokens)]

    env = dict(os.environ)
    env.pop("LLVM_PROFILE_FILE", None)          # let the -fprofile-generate=<dir> baked in decide where .profraw goes
    if a.rocm_bin:
        env["PATH"] = os.path.abspath(a.rocm_bin) + os.pathsep + env.get("PATH", "")
    for kv in a.env:
        k, _, v = kv.partition("=")
        env[k] = v

    log = open(log_path, "w", encoding="utf-8", errors="replace")
    p = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
                         text=True, env=env, cwd=os.path.dirname(exe) or None)
    first = p.stdout.readline().strip()
    if not first.startswith("READY"):
        log.close()
        try:
            p.kill()
        except OSError:
            pass
        p.wait()
        tail = ""
        try:
            tail = "".join(open(log_path, encoding="utf-8", errors="replace").readlines()[-12:])
        except OSError:
            pass
        print("reader did not start: %r\n%s" % (first, tail))
        return 1

    rows = []
    for i in range(a.repeat):
        p.stdin.write("ENC %s %s\n" % (image, out))
        p.stdin.flush()
        r = p.stdout.readline().split()
        if not r or r[0] != "OK":
            print("encode #%d failed: %s" % (i, " ".join(r) or "(no reply)"))
            p.kill()
            p.wait()
            log.close()
            return 1
        rows.append((int(r[1]), int(r[2]), int(r[3]), float(r[4])))
    p.stdin.write("QUIT\n")
    p.stdin.flush()
    try:
        p.stdin.close()
    except OSError:
        pass
    rc = p.wait(timeout=300)
    log.close()
    if rc != 0:
        print("reader exit code %d (stderr: %s)" % (rc, log_path))
        return 1
    n, nx, ny = rows[-1][0], rows[-1][1], rows[-1][2]
    ms = [x[3] for x in rows]
    print("%-28s tokens %d (%dx%d)  median %.0f ms  min %.0f ms  max %.0f ms  repeats %d" %
          (a.label or os.path.basename(mmproj), n, nx, ny, statistics.median(ms), min(ms), max(ms), len(ms)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
