#!/usr/bin/env python
"""PGO stage-1 sample collector: drive an instrumented strata.exe the way serve/server.py does.

The point is to make the instrumented engine run a real agent-shaped workload, so that the
.profraw files it writes at exit describe the code paths an actual session uses (prefill, decode,
sampling, KV management), and not only what `--version` touches.

What it does, step by step -- the same order server.py uses:
  1. read the launch profile (the launcher's saved profile): exe args, cwd, env, tokenizer folder;
  2. build the prompt ids with the pack's own tokenizer (the same strata_tokenizer the server
     imports, with the same vocab/merges/token_type/tokenizer.json inputs);
  3. start  <exe> --serve <args from the profile>   (stdin/stdout pipes, stderr to a log file);
  4. wait for the engine's READY line -- the model load here takes ~17 minutes, so the default
     ceiling is 45 minutes;
  5. send one GEN per prompt, and READ UNTIL THE ENGINE SAYS DONE. Nothing ends early: a request
     that stops before DONE is an error, not a shortened sample;
  6. STOP + QUIT, then wait for the process to exit -- that exit is what flushes the profile
     counters to disk (the clang profile runtime writes in an atexit handler);
  7. report the .profraw files this run wrote. No .profraw -> exit code 1, so the pipeline stops
     before it builds a stage-2 arm out of an empty profile.

Usage (the pipeline calls it; run by hand to re-collect):
  python pgo_agent_probe.py --exe "<engine library>\\0.1.70.37-windows-x86_64-hip-local\\strata.exe"
  python pgo_agent_probe.py --exe <...> --prompt-file ..\\test_novel.md --max-new 2000
  python pgo_agent_probe.py --exe <...> --prompt-file ..\\test_novel.md --max-new 2000 --dry-run

--prompt-file sends the whole file as ONE request. The build scripts use that by default (test_novel.md,
2000 new tokens) instead of the four short story prompts: one long document turn covers long prefill and a
long decode, which is the load the profile should describe.
"""

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent
# The scratch tree the build scripts use: STRATA_WORK, else <folder holding the checkout>/strata-hip-build.
WORK = Path(os.environ.get("STRATA_WORK") or (ROOT.parents[2].parent / "strata-hip-build"))

DEFAULT_CONFIG = os.environ.get("STRATA_RUN_CONFIG") or os.path.expandvars(r"%LOCALAPPDATA%\Strata\launch\qw4u.json")
# The collection's model and parameters come from --config.  Since 2026-12-16 the managed chain hands
# the Strata engine the profile the machine serves with (paths.ps1's $RunCfg, q38.json).  A flash_next
# engine (the Strata engine) refuses a q4_lite-geometry model at load (strata::geometry_unsupported), so
# profiling THAT exe needs a flash_next profile (--config q38.json); the q4_lite engine's own pass
# (pgo_q4lite.ps1) collects with qw4u (main arm) and qw4q2 (solo arm).
DEFAULT_PROMPTS = ["请创作一个爱情故事", "请创作一个鬼故事", "请创作一个武侠故事", "请写一段产品介绍文案"]
# server.py: QUIT gets 20 s (unpinning tens of GB takes a while), then terminate, then kill.
QUIT_WAIT_S, TERM_WAIT_S, KILL_WAIT_S = 20, 5, 20


def log(msg):
    print("{0}  {1}".format(time.strftime("%H:%M:%S"), msg), flush=True)


def preview(text, limit=70):
    """A prompt for the log: one line, short. A 20,000-character document must not be dumped into a step log."""
    one = " ".join(text.split())
    return one if len(one) <= limit else one[:limit] + "..."


def load_tokenizer(tdir, ST):
    """The pack tokenizer, built exactly like serve/server.py builds it (server.py ~9667)."""
    tdir = Path(tdir)
    vocab = json.loads((tdir / "vocab.json").read_text(encoding="utf-8"))
    tokens = [None] * len(vocab)
    for t, i in vocab.items():
        tokens[i] = t
    merges = (tdir / "merges.txt").read_text(encoding="utf-8").split("\n")
    types = json.loads((tdir / "token_type.json").read_text())
    try:
        tcfg = json.loads((tdir / "tokenizer.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        tcfg = {}
    return ST.Tokenizer(tokens, merges, types, tcfg.get("pre") or "qwen35", tcfg.get("special_ids") or None)


def wrap_chat(prompt):
    """The user turn the engine reads, ChatML as the pack's template renders it: the assistant
    generation marker is what the engine continues from. Same shape server.py sends."""
    return "<|im_start|>user\n{0}<|im_end|>\n<|im_start|>assistant\n".format(prompt)


def read_until(proc, prefixes, deadline, what, echo=True):
    """Read stdout lines until one starts with any of `prefixes`.

    Returns that line. EOF (the engine died) raises: a workload that never finished produced no
    usable sample, and building stage 2 on it would be worse than not building it.
    """
    while True:
        if time.time() > deadline:
            raise RuntimeError("timed out waiting for {0}".format(what))
        line = proc.stdout.readline()
        if line == "":
            rc = proc.poll()
            raise RuntimeError("the engine closed stdout while waiting for {0} (exit {1}) - see the engine log"
                               .format(what, rc))
        line = line.strip("\r\n")
        if not line:
            continue
        for p in prefixes:
            if line.startswith(p):
                return line
        if echo:
            log("  engine| {0}".format(line[:160]))


def done_count(line):
    """`DONE <generated> <prompt_tokens> <prompt_ms> <decode_ms> <finish>` -> the engine's own count.

    The engine counts the tokens it emitted, which is what a profile-weighted build cares about;
    with --spec/MTP the `T ` lines agree, but the DONE figure is the authoritative one."""
    parts = line.split()
    for field in parts[1:2]:
        try:
            return int(field)
        except ValueError:
            return None
    return None


def send_request(proc, ids, max_new, sampler, deadline):
    """One GEN, read to DONE. Returns (tokens_emitted, seconds)."""
    keys = ""
    for k, v in sampler.items():
        keys += " {0}={1}".format(k, v)
    # Same line shape as server.py: "GEN <max-new><keys> <ids joined by commas>"
    line = "GEN {0}{1} {2}".format(max_new, keys, ",".join(str(int(t)) for t in ids))
    proc.stdin.write(line + "\n")
    proc.stdin.flush()
    started = time.time()
    emitted = 0
    while True:
        got = read_until(proc, ("DONE", "BDONE ", "T ", "ERR", "BADM "), deadline, "DONE")
        if got.startswith("T "):
            emitted += 1
            if emitted % 64 == 0:
                log("  ... {0} tokens, {1:.1f}s".format(emitted, time.time() - started))
            continue
        if got.startswith("ERR") or got.startswith("BADM "):
            raise RuntimeError("the engine refused or failed the request: {0}".format(got[:300]))
        reported = done_count(got)
        return (reported if reported is not None else emitted), time.time() - started


def shutdown(proc):
    """STOP + QUIT, then terminate, then kill -- and always wait for the exit.

    Waiting for the exit is not tidiness: the profile counters reach the disk in the engine's
    atexit handler, so a run that ends with a kill of a still-loaded engine may have written
    nothing.
    """
    try:
        proc.stdin.write("STOP\nQUIT\n")
        proc.stdin.flush()
    except (OSError, ValueError):
        pass
    try:
        proc.wait(timeout=QUIT_WAIT_S)
        return "quit"
    except subprocess.TimeoutExpired:
        pass
    log("  QUIT did not end it within {0}s (still freeing memory): terminating".format(QUIT_WAIT_S))
    proc.terminate()
    try:
        proc.wait(timeout=TERM_WAIT_S)
        return "terminate"
    except subprocess.TimeoutExpired:
        pass
    proc.kill()
    try:
        proc.wait(timeout=KILL_WAIT_S)
    except subprocess.TimeoutExpired:
        log("  WARNING: engine pid {0} is still alive after kill".format(proc.pid))
        return "stuck"
    return "kill"


def gemm_data_dirs(pkg):
    """The folders a HIP engine reads its rocBLAS / hipBLASLt data from.

    `strata components add-build` copies the data into the package's top level (add_local_build.ps1
    puts rocblas/, hipblaslt/, rocm/ and tuning/ there). A released shape package instead keeps it
    under `rocm/bin` and says so in BUILD.json's `lib_dirs`; the launcher puts that folder on PATH.
    Looking only at the top level made this guard fire on a q4_lite package that carried its data
    correctly, and stopped a build whose Strata engine had already been installed.
    """
    dirs = [pkg]
    try:
        manifest = json.loads((pkg / "BUILD.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        manifest = {}
    for rel in manifest.get("lib_dirs") or []:
        dirs.append(pkg / str(rel).replace("/", os.sep))
    return dirs


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--config", default=DEFAULT_CONFIG, help="launch profile to copy the engine's args from")
    ap.add_argument("--exe", required=True, help="strata.exe to drive (the instrumented stage-1 build)")
    ap.add_argument("--prompts", nargs="*", default=DEFAULT_PROMPTS, help="prompts to send, in order")
    ap.add_argument("--prompt-file", default="",
                    help="ONE prompt, read from this file (overrides --prompts): the whole file is a single request, "
                         "the way a real long-document turn arrives, so the sample covers long prefill + long decode")
    ap.add_argument("--max-new", type=int, default=512, help="max new tokens per request")
    ap.add_argument("--profile-dir", default=str(WORK / "pgo-profiles" / "agent-run"),
                    help="where this run's .profraw files go (LLVM_PROFILE_FILE)")
    ap.add_argument("--log", default=None, help="engine stderr log (default: <profile-dir>/engine.stderr.log)")
    ap.add_argument("--ready-timeout", type=int, default=2700, help="seconds to wait for READY (model load ~1000 s)")
    ap.add_argument("--request-timeout", type=int, default=1800, help="seconds per GEN request")
    ap.add_argument("--keep-run-dir", action="store_true", help="keep old .profraw in --profile-dir")
    ap.add_argument("--expect-no-profiles", action="store_true",
                    help="drive a NON-instrumented build (a stage-2 arm) only to measure tok/s: "
                         "absent .profraw is then normal, not a failure")
    ap.add_argument("--dry-run", action="store_true",
                    help="load the tokenizer, encode every prompt and report the token counts, then stop: "
                         "checks the profile, the tokenizer and the prompts without touching the GPU")
    a = ap.parse_args()

    exe = Path(a.exe)
    if not exe.exists():
        log("no such engine binary: {0}".format(exe))
        return 2
    # A HIP engine reads its GEMM data from beside itself (top level after add-build copies it there,
    # or a `lib_dirs` folder such as rocm/bin in a released shape package). Without it the engine
    # dies about 50 s into GPU init, long after the weights are in, and never answers READY - the run
    # then looks like a timeout. Catch it before the load.
    dirs = gemm_data_dirs(exe.parent)
    missing = [lib for lib in ("rocblas", "hipblaslt") if not any((d / lib).exists() for d in dirs)]
    if missing:
        log("no {0} for the GPU's GEMM data - GPU init will fail with a rocBLAS Tensile error".format(
            " / ".join(missing)))
        for d in dirs:
            log("  looked in {0}".format(d))
        parents = [p.name.lower() for p in exe.parents[:4]]
        if "shapes" in parents:
            log("fix: re-package the shape engine: pwsh -File {0} -Shape {1} -Force".format(
                ROOT / "add_local_shape_build.ps1", exe.parents[2].name))
            return 2
        if "components" in parents:
            log("fix: pwsh -File {0} -Pkg {1}".format((ROOT / "add_local_engine_data.ps1"), exe.parent.name))
            return 2
        log("(not an installed package folder, continuing anyway)")

    # The load: either the built-in story prompts, or ONE long document from a file (the default in the
    # build scripts: tools/hip-local/test_novel.md as the whole prompt, 2000 new tokens).
    if a.prompt_file:
        pfile = Path(a.prompt_file)
        if not pfile.is_file():
            log("no such prompt file: {0}".format(pfile))
            return 2
        text = pfile.read_text(encoding="utf-8", errors="replace")
        if not text.strip():
            log("the prompt file is empty: {0}".format(pfile))
            return 2
        prompts = [text]
        log("prompt file : {0}  ({1:,} chars)".format(pfile, len(text)))
    else:
        prompts = list(a.prompts)

    cfg = json.loads(Path(a.config).read_text(encoding="utf-8"))
    args = list(cfg.get("args") or [])
    if not args:
        log("{0} carries no engine args".format(a.config))
        return 2

    # The tokenizer comes from the pack folder named in the same profile.
    # strata_tokenizer.py ships inside the Control component the profile serves from (its cwd).
    ctrl = cfg.get("cwd") or (Path(os.path.expandvars(r"%LOCALAPPDATA%")) / "Strata" / "components" / "control")
    sys.path.insert(0, str(Path(ctrl) / "tools"))
    try:
        import strata_tokenizer as ST
    except ImportError as e:
        log("cannot import strata_tokenizer: {0}".format(e))
        return 2
    tdir = cfg.get("tokenizer")
    if not tdir or not (Path(tdir) / "vocab.json").exists():
        log("tokenizer folder missing or wrong: {0}".format(tdir))
        return 2
    tok = load_tokenizer(tdir, ST)

    if a.dry_run:
        total = 0
        for p in prompts:
            n = len(tok.encode(wrap_chat(p), parse_special=True))
            total += n
            log("prompt {0!r}: {1:,} chars, {2:,} tokens".format(preview(p), len(p), n))
        log("dry-run ok: {0} prompts, {1} prompt tokens in all, max-new {2} -> up to {3} new tokens".format(
            len(prompts), total, a.max_new, len(prompts) * a.max_new))
        return 0

    profile_dir = Path(a.profile_dir)
    profile_dir.mkdir(parents=True, exist_ok=True)
    if not a.keep_run_dir:
        for old in profile_dir.glob("*.profraw"):
            old.unlink()
    logf = Path(a.log) if a.log else profile_dir / "engine.stderr.log"
    logf.parent.mkdir(parents=True, exist_ok=True)

    env = dict(os.environ)
    env.update({k: str(v) for k, v in (cfg.get("env") or {}).items()})
    # %p keeps one file per process (the engine may start helper processes).
    env["LLVM_PROFILE_FILE"] = str(profile_dir / "agent-%p.profraw").replace("\\", "/")
    started_before = {p: p.stat().st_size for p in profile_dir.glob("*.profraw")}

    cmd = [str(exe), "--serve"] + args
    log("engine   : {0}".format(exe))
    log("cwd      : {0}".format(cfg.get("cwd")))
    log("profiles : {0}".format(env["LLVM_PROFILE_FILE"]))
    log("args     : {0}".format(" ".join(args)))
    log("prompts  : {0} x max-new {1}".format(len(prompts), a.max_new))
    if len(prompts) == 1:
        log("prompt   : {0!r} ({1:,} chars)".format(preview(prompts[0]), len(prompts[0])))

    sampler = {}
    for key, field in (("temperature", "temperature"), ("top_p", "top_p"), ("top_k", "top_k"),
                       ("min_p", "min_p"), ("penalty_repeat", "penalty_repeat")):
        if field in cfg:
            sampler[key] = cfg[field]

    t0 = time.time()
    with logf.open("a", encoding="utf-8", errors="replace") as errlog:
        errlog.write("\n==== {0} {1}\n".format(time.strftime("%Y-%m-%d %H:%M:%S"), " ".join(cmd)))
        errlog.flush()
        proc = subprocess.Popen(cmd, cwd=cfg.get("cwd") or None, env=env, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=errlog, text=True, encoding="utf-8",
                                bufsize=1, errors="replace",
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        results = []
        code = 0
        try:
            ready = read_until(proc, ("READY",), t0 + a.ready_timeout, "READY")
            log("ready after {0:.0f}s: {1}".format(time.time() - t0, ready))
            for n, p in enumerate(prompts, 1):
                ids = tok.encode(wrap_chat(p), parse_special=True)
                log("[{0}/{1}] {2!r}: {3:,} chars, {4:,} prompt tokens".format(n, len(prompts), preview(p), len(p), len(ids)))
                emitted, secs = send_request(proc, ids, a.max_new, sampler, time.time() + a.request_timeout)
                rate = emitted / secs if secs else 0.0
                log("[{0}/{1}] done: {2} tokens in {3:.1f}s = {4:.1f} tok/s".format(n, len(prompts), emitted, secs, rate))
                results.append({"prompt": preview(p, 100), "prompt_tokens": len(ids), "tokens": emitted,
                                "seconds": round(secs, 1), "tok_s": round(rate, 2)})
        except RuntimeError as e:
            log("FAILED: {0}".format(e))
            code = 1
            # The reason is always in the engine's own stderr - print its tail into the step log so
            # a failed collection explains itself instead of costing another 20 minutes of reading.
            try:
                tail = logf.read_text(encoding="utf-8", errors="replace").splitlines()
                for line in tail[-20:]:
                    if line.strip():
                        log("engine log | {0}".format(line.strip()))
            except OSError as e2:
                log("could not re-read the engine log {0}: {1}".format(logf, e2))
        finally:
            how = shutdown(proc)
            log("engine ended via {0} after {1:.0f}s total".format(how, time.time() - t0))

    raw = sorted(profile_dir.glob("*.profraw"), key=lambda p: p.stat().st_mtime)
    fresh = [p for p in raw if p not in started_before or p.stat().st_size != started_before[p]]
    # An instrumented engine creates the .profraw file at startup and fills it when it exits cleanly.
    # A 0-byte file therefore means the opposite of a sample: the process died before flushing (the
    # rocBLAS init failure leaves exactly this), so it must not be counted.
    samples = [p for p in fresh if p.stat().st_size > 0]
    log("profraw written this run: {0}, of which non-empty (a real sample): {1}".format(len(fresh), len(samples)))
    for p in raw:
        log("  {0}  {1:,} bytes  {2}".format(p.name, p.stat().st_size,
                                             time.strftime("%H:%M:%S", time.localtime(p.stat().st_mtime))))
    print("SUMMARY " + json.dumps({"requests": results, "profraw": len(raw), "samples": len(samples),
                                   "total_bytes": sum(p.stat().st_size for p in raw)}, ensure_ascii=False))
    if code == 0 and not samples and not a.expect_no_profiles:
        log("no non-empty .profraw this run - the engine produced no sample (it is not instrumented, "
            "or it died before writing one; a 0-byte file means the second)")
        code = 1
    return code


if __name__ == "__main__":
    sys.exit(main())
