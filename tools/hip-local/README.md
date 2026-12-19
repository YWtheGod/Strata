# tools/hip-local — building the HIP engine for one AMD desktop

These scripts build the engine from `engine/` with the HIP backend on a single AMD machine, tune the
host code for that machine's CPU, install the result as a **local** engine component, and measure it
against the official build. They are local tooling: nothing here runs in a release, and no script
here uploads anything.

Read [docs/AMD_HIP.md](../../docs/AMD_HIP.md) for the supported HIP build. The difference is that
these scripts stay on one PC: they never touch a feed, they keep their build trees outside the
checkout, and they measure one GPU against the package that machine already had.

## Every path comes from one file

```powershell
. (Join-Path $PSScriptRoot 'paths.ps1')     # a script in this folder does this for you
```

`paths.ps1` resolves the roots and exports `$env:ROCM_ROOT`. Nothing in this folder names a user
directory; each root can be overridden:

| variable | default | override |
| --- | --- | --- |
| `$RepoRoot` | the checkout holding this folder | — |
| `$Work` | `<folder holding the checkout>/strata-hip-build` | `STRATA_WORK` |
| `$Rocm` | `$Work/rocmenv/Lib/site-packages/_rocm_sdk_devel` | `ROCM_ROOT` |
| `$LocalPython` | `python` on the PATH | `STRATA_PY312` |
| `$ControlDir` | `components/control/active.json` → `folder`, else the newest folder with `serve\server.py` | — |
| `$RunCfg` | `%LOCALAPPDATA%\Strata\launch\q38.json` | `STRATA_RUN_CONFIG` |
| `$RunArgs` | the engine argv recorded in `$RunCfg` | — |

`$RunArgs` matters: the benchmark and the profile-collecting scripts run the engine with exactly the
arguments the launcher saved, so a measurement cannot drift away from what the service serves.
`Start-LocalServe` brings serving back up the same way the machine's own launcher shortcut does.

`$Work` (build trees, profiles, benchmark logs, the ROCm virtualenv) is deliberately **outside** the
checkout. Several hundred GB of build state does not belong in git.

## The build arms

| script | build tree | host codegen |
| --- | --- | --- |
| `fetch_rocm.ps1` | — | installs the ROCm devel SDK (its AMD clang compiles for the GPU; CMake rejects the Visual Studio clang-cl host) |
| `configure_hip.ps1` + `build_hip.ps1` | `build-hip` | `-O3 -DNDEBUG` — the baseline, what the official package is |
| `configure_hip_perf.ps1` + `build_hip_perf2.ps1` | `build-hip-perf2` | plus `-march=znver4 -mtune=znver4 -funroll-loops -fno-math-errno`, ThinLTO on the link line |

`znver4` is the Ryzen 5 7500F in this machine; the GPU flag is `--offload-arch=gfx1101` (RX 7800 XT),
fixed by the configure scripts. Device-side flags that change numeric semantics are deliberately not
used: the engine's parity check requires the HIP kernels to be byte-identical to the CUDA path, so
only host codegen moves between arms.

## Profile-guided optimisation, end to end

`pgo_full_build.ps1` runs the whole chain and is resumable (`-From <stage>`, `-DryRun` plans and
changes nothing, `-Lto` adds ThinLTO to stage 2):

1. write the fourth version segment (`0.1.70` → `0.1.70.37`), so the local build outranks the official
   package it was built from — the engine library only accepts four numeric segments, `0.1.70f` is refused
2. instrumented stage-1 build (`-fprofile-generate`, host C/C++ only: `.cu` objects are not instrumented,
   so the fatbin and the device link stay identical to the baseline)
3. package and install it as a local engine component, restart serving on it
4. collect profiles by running real generations through the serving API
5. `llvm-profdata` merge (`pgo_merge.ps1`, `-Top N`)
6. stage-2 build with `-fprofile-use`, then install it and switch back

Steps 3–4 piece by piece: `build_hip_pgo1.ps1`, then `pgo_collect.ps1` for scripted prompts, or
`pgo_agent_session.ps1` + `pgo_agent_probe.py` to drive an agent session through the API so the profile
matches the traffic the machine actually carries.

### What the collection sends now

One request, not four: the prompt is the whole `test_novel.md` in this folder (56,296 bytes, **14,309
prompt tokens** by the pack's own tokenizer — measured 12-06) and the engine is asked for **2000 new
tokens**. A long document covers a long prefill *and* a long decode, which is what a real long-document
turn costs; four 13-token stories only ever described the decode loop's first steps.

- `-PromptFile <path>` collects with another document; `-PromptFile ''` goes back to the four built-in
  story prompts; `-MaxNew` changes the 2000 (with `-PromptFile ''` it applies to each story, so pass
  `-MaxNew 512` to reproduce the old run exactly).
- The probe reports the prompt as `19000 chars, 14309 tokens` before it starts, and refuses a missing file
  before anything is stopped.
- The shape pass gets the same document twice, once per q4_lite launch profile, in the order `paths.ps1`'s
  `$CollectPref` gives (qw4q2 first, then qw4u — see "Which model the profiles are collected on"). Since 0.2.34
  both serve the same program, so the two arms differ in the model and the arguments, not in the exe.

One PowerShell trap cost a whole run: `-output=$Out` on `llvm-profdata` is split into tokens, the tool
exits 0 and writes no file. Pass it as one quoted argument.

### Which model the profiles are collected on

`paths.ps1` decides the model, in this order (owner's choice 2026-12-19): **qw38, then qw4q2, then qw4u** — each one
only where its model fits the engine the pass builds.

| variable | holds | used by |
| --- | --- | --- |
| `$CollectCfg` | the first profile whose model the Strata engine can load (here `qw38.json`, the IQ3_S Flash-Next setup) | `pgo_full_build.ps1` / `pgo_collect.ps1` / `pgo_agent_session.ps1` as the default `-Config` |
| `$CollectShapeCfgs` | the q4_lite profiles of the same order (`qw4q2.json`, then `qw4u.json`) | `pgo_q4lite.ps1` as its two collection arms |

A profile is taken for the Strata engine when its `arch` is **not** `qwen4exp_q4_*`: the Strata engine is compiled at
the flash_next geometry and refuses a q4_lite model at load (`strata::geometry_unsupported`), which is why qw4q2 and
qw4u are not offered to it. The shape engine takes the other end. Where the model fits, qw38's arguments win: they
are the ones this machine's serving actually uses (`--vram-reserve-mib 1024`, `--resident-budget-gib 38`, the
conversation-cache guards — see the qw38 preset). `$RunCfg` and `$Preset` are untouched by all this: which preset the
machine serves, and which one a build brings back, stay as they were. `-Config <file>` overrides any single pass.

## One command: build, deploy, activate, serve

`build_activate.ps1` is the same pass with the last step done for you, meant for a person at the keyboard:

```powershell
.\build_activate.ps1 -DryRun        # both engines' plan, the exact commands, nothing touched
.\build_activate.ps1                # build x2 each -> deploy -> pin BOTH -> serve again
.\build_activate.ps1 -NoServe       # activate both, leave serving stopped
.\build_activate.ps1 -Shape ''      # the Strata engine only
.\build_activate.ps1 -From collect  # resume a run whose stage 1 is built and packaged
.\build_activate.ps1 -From activate # build nothing: pin the packages already installed, then serve
.\build_activate.ps1 -Control       # and rebuild + activate the local Control (this checkout's terminal/)
```

`-From activate` is the way back in after a run that stopped late: it skips the build pass, refuses early
(before stopping serving) when a package it is supposed to pin is not on disk, and does only the two pins
and the restart.

`-Control` adds one stage in front of the build pass: `../packaging/package_control_local.py --version
<official Control base>.<BuildNumber> --install --repo-terminal --force`, then `components\control\active.json`
-> that folder (the old pointer is copied to `active.json.bak-<stamp>` first). The folder is the official
payload + this machine's CPython + this checkout's `terminal/`, so the Terminal and the server run the
working tree — `/NC`, a launcher fix, a server change — instead of the release it was cut from. In front on
purpose: a Control that will not build costs minutes, not a stopped model. Opt-in, so a pass without the
switch leaves `strata` on whatever Control it was on, and a rebuild of a folder something is still running
from is refused before the `--force` delete can half-remove it.

It calls `pgo_full_build.ps1 -Shape q4_lite`, then activates what that pass installed:

| engine | package | activated by |
| --- | --- | --- |
| Strata | `components\engine\<version>-windows-x86_64-hip-local` | `strata components use <pkg>` |
| q4_lite | `components\shapes\q4_lite\engine\<version>-...-local` | the shape's pin (`add_local_shape_build.ps1 -Use`) |

Why it exists: `pgo_full_build.ps1` deliberately leaves the Strata engine's pin where it found it, so its
new package verifies and then sits unused until somebody switches by hand. Two pins in two components, so
activating one never undoes the other. Activation needs nothing serving (`use` answers exit 7 and changes
nothing while a model runs — measured 12-06), so the script stops first, waits for the process to go, then
switches.

Costs: serving stops at the first collection and comes back at the end; the Strata engine's pass alone was
14 minutes (12-04), the shape engine's adds two model loads. `-Preset` defaults to whatever was serving
before; with more than one model up, only that one comes back.

## Into the engine library

A self-built engine becomes a component named `<version>-windows-x86_64-hip-local`, `"local": true`,
`"signature": null`, so it is listed as *local build, not signed* and never selected automatically.

| script | what it does |
| --- | --- |
| `add_local_build.ps1` | `strata components add-build`, then the data fix below |
| `add_local_engine_data.ps1` | copies `rocm/`, `rocblas/library/`, `hipblaslt/library/`, `tuning/` from a complete official package |
| `clean_local_engine_dlls.ps1` | removes duplicated GEMM DLLs from the package top level and re-syncs the manifest |
| `sync_local_engine_manifest.ps1` | rebuilds `engine-component.json` file entries after the folder is edited by hand |
| `switch-local-engine.ps1` | 120 s grace → stop → `components use` → restart on the saved profile → poll ready → roll back to official on failure |

Two packaging failures measured on this machine, both fixed by the scripts above:

- `add-build` copies only `strata.exe`, the top-level DLLs and `BUILD.json`; subdirectories are skipped.
  The package then dies **after** loading the weights, inside rocBLAS: `Cannot read <pkg>/rocblas/library/TensileLibrary.dat`.
  `add_local_engine_data.ps1` fills the gap, and picks the *newest* official package as the donor.
- When the six GEMM DLLs (`rocblas.dll`, `hipblas.dll`, `libhipblaslt.dll`, `libtensilelite-host.dll`,
  `origami.dll`, `rocsolver.dll`) sit next to `strata.exe` **and** in `rocm\bin`, every prefill over a few
  hundred tokens fails: `hipErrorInvalidDeviceFunction:98` → `prefill gemm: cublasGemmEx: cuBLAS status 6`
  → the engine process exits. The two copies were byte-identical (sha256), so this is a packaging location
  problem, not a build problem. Measured with one exe and one 654-token prompt: complete official contents
  → OK, 388 rocBLAS calls; the same plus the six top-level DLLs → crash at the 9th GEMM
  (m=10240, n=654, k=2560); data folders kept, top-level DLLs deleted → OK.
  `add_local_build.ps1` calls `clean_local_engine_dlls.ps1` automatically when it sees stray top-level DLLs.

While serving is up, `add-build` cannot switch the engine (`use_engine` raises Busy, exit 7): run
`strata launch --stop` first. To roll back: `strata components use <official package name>`; do not use
`use newest`. Editing a package folder by hand desyncs its manifest, and resolution then falls back to
an older engine silently — that is what `sync_local_engine_manifest.ps1` is for.

**Every `components use` here passes `--family qwen`, and so must yours.** A local Strata engine and a local
q4_lite shape engine of the same version are both built to `<version>-windows-x86_64-hip-local` — the same folder
name, in two different roots. `components use <that name>` then matches two installed engines and stops with exit 2
("use the folder name", which cannot help: the name is identical). The version is not unique, the family is:
`--family qwen` for the Strata engine, `--family shape:q4_lite` for the shape engine. Measured on 2026-12-06, the
first run of `build_activate.ps1 -From activate` after both builds had landed.

## The q4_lite shape engine (Qwen4-35B-A3B)

A Qwen4 model of the `q4_lite` shape is **not** served by the Strata engine: it has an engine component of its own,
`strata-q4-lite`, installed beside it and never inside it
(`terminal/strata_control/shape_engine.py`). Since 0.2.34 that component carries **one program**:

```
%LOCALAPPDATA%\Strata\components\shapes\q4_lite\engine\<version>-<platform>-<backend>[-<variant>]\
    strata.exe            the Strata engine at the q4_lite geometry — the manifest's entrypoint; `--geometry` must
                          answer q4_lite, and every Qwen4 build runs on it (`qwen4_family.GGUF_PROGRAM = "strata"`)
    rocm\  rocblas\library\  hipblaslt\library\  tuning\  licenses\     the GEMM data and runtime (not in add-build)
    engine-component.json  id strata-q4-lite, "shape": "q4_lite", the file hashes
```

It used to carry a second program beside it, `strata-q4-lite.exe` (built from `engine/src/q4lite` with
`-DQ4LITE_HIP=ON`), which a run config could name directly (`"exe": "component:strata-q4-lite/strata-q4-lite"`). The
0.2.34 one-engine decision removed it, the AMD cards included — owner 2026-12-16: *"remove the lite engine, transition
all from lite engine to the main one"*. In the code: `package_engine.Q4LITE_PACKAGE_BACKENDS` is empty, a q4_lite
package that names the program is refused, and a saved run config that still names it is moved to the entrypoint
before the start (`qwen4_family`). Measured here: the 0.1.83 shape package these scripts were built on still listed
`strata-q4-lite.exe` (31,440,384 bytes); the official 0.1.84 rdna3 shape package is `strata` plus the picture readers
and the ROCm runtime. `-Standalone` in `build_hip_q4lite.ps1` and `add_local_shape_build.ps1` builds and installs the
old program anyway, in its own build folder with its own profile, for a run against an older package; without it, a
base that still holds the file loses it — file and manifest entry both.

What the switch means for this machine's card (`docs/QWEN4_35B.md`, read 12-19): on AMD the main route covers **every**
card class since 0.2.34 — 0.2.33 moved only the gated classes (gfx12, gfx11 with gfx1151, gfx103) and left the rest,
several requests, and `STRATA_QWEN4_ON_MAIN=0` on the old program; that switch is retired and no code reads it. The
default on AMD is one request at a time (`MAIN_PARALLEL_DEFAULT_ONE`), and `--batch N` asks for more. An **official**
HIP shape package must name a `MIN_RUNTIME` (0.1.84 — `tools/packaging/build_hip_linux.sh` aborts a `SHAPE=q4_lite`
package without one), so a Control older than 0.1.84 keeps its older package; a local package writes no floor
(`min_runtime: null`) because the pin, not the floor, is what selects it here.

That older pair is what the official `0.1.74-windows-x86_64-hip-rdna3` package is (measured here: `BUILD.json` source
`release 0.2.26 766fd0920035`, rocm 10.2.0, hipblaslt 100500, archs gfx1100/1101/1102/1151, 1057 files / 615 MB;
`strata --geometry` = q4_lite, `strata-q4-lite --version` = `strata-q4-lite 0.1.74`; the picture readers are
`strata-vision.exe` + `strata-vision-hip.exe`, and the manifest is signed). An **official** package needs no pin:
the newest installed official package is what a start resolves. An engine built here does need one, because
`resolve()` never picks a local package by itself (see below).

| script | what it does |
| --- | --- |
| `build_hip_q4lite.ps1` | the one program (`strata.exe` at `-DSTRATA_GEOMETRY=q4_lite`), HIP/gfx1101, `-Stage 0` (plain) / `1` (`-fprofile-generate`) / `2` (`-fprofile-use`); refuses unless `strata --geometry` says q4_lite and the exe reports the version. `-Standalone` adds the retired program and its own profile |
| `add_local_shape_build.ps1` | copies an installed **official** package of the shape as the base, replaces the program and `BUILD.json`, rewrites the manifest (`version`, `local: true`, no signature, the archs built) and re-hashes every file; then runs the start check (`verify(full=True)` + `geometry` + what a start would resolve) from the Control's own python. `-Use` pins it; `-Unpin` releases the pin |
| `pgo_q4lite.ps1` | the whole PGO cycle for the shape: version → stage 1 → package → collect → merge → stage 2 → install (with `-Use`). **Two collection arms, one program**: the same load runs twice, once per q4_lite launch profile (`qw4q2.json`, then `qw4u.json`), and the two profiles are merged |

Using a local shape engine needs the pin, and that is not obvious: `engine_component.resolve` never picks a local
package by itself (#5114 - "a local build is only ever the chosen engine (the pin above)"), which is why a package this
script writes without `-Use` verifies fine and still changes nothing. The pin is the same field `strata components use`
writes for the Strata engine, in the **shape's** state file (one level above `engine\`; written under `engine\.updates`
it is silently ignored - measured 12-06):

```
components\shapes\q4_lite\.updates\state.json     {"engine": {"pinned": "0.1.75.37-windows-x86_64-hip-local"}}
```

With the pin, `resolve()` returns that folder; `-Unpin` deletes the field and the newest official package is used again
(measured: `0.1.74-windows-x86_64-hip-rdna3`).

Which profile a collection runs with is what the profile then describes (`"exe"` in the run config,
`engine_component.expand`):

| run config's `exe` | program that starts | measured here |
| --- | --- | --- |
| `component:strata-q4-lite` | the component's **entrypoint**, `strata.exe` — the Strata engine at the q4_lite geometry | qw4q2 and qw4u: Qwen4-35B-A3B packs, `component:strata-q4-lite`, 256K context (qw4u adds `--vision`). The serving process is `…\engine\<version>-windows-x86_64-hip-local\strata.exe` and its log carries `strata serve: checkpoint pool: …` |
| `component:strata-q4-lite/strata-q4-lite` | the **retired** program; a 0.2.34 start moves it to the entrypoint before the start (`qwen4_family`) | qw4b: a `.strata` Balanced build, `--ple-gguf`, int8 K/V |

So `pgo_q4lite.ps1` takes its two arms from `$CollectShapeCfgs` in the `$CollectPref` order: `-Config` (default
`qw4q2.json`, the IQ2_S pack) profiles first, `-SoloConfig` (default `qw4u.json`, the UD-Q8_K_XL pack with
`--vision`) second, and both run the same program with the model and arguments that model is served with. `-Standalone`
adds a third arm for the retired program on `-StandaloneConfig` (default `qw4b.json`). A program with no profile is
built without PGO and the script says so; the other one still gets its own profile.

`pgo_q4lite.ps1` is the one command for the whole thing. It runs both builds (instrumented, then optimized), packages
each into the shape's engine folder, and pins the last one, so afterwards every start of that model uses it; add
`-RestartServe` to also put serving on it in the same run:

```powershell
.\pgo_q4lite.ps1 -DryRun                                  # the plan: profiles found, version, package name
.\pgo_q4lite.ps1 -RestartServe -Preset qw4u               # build x2 -> deploy -> activate -> serve on it
.\pgo_full_build.ps1 -Shape q4_lite                       # the Strata engine's stages, then the shape's
.\pgo_q4lite.ps1 -From collect                            # resume: stage 1 is built and packaged
.\build_activate.ps1                                      # both engines, and the Strata one activated too

.\build_hip_q4lite.ps1 -Stage 0                           # without PGO: build, then the two lines below
.\add_local_shape_build.ps1 -Use                          # package whatever is built and pin it
```

The base is copied from the official package rather than assembled: the ROCm tree, the Tensile libraries and the
hipBLASLt tuning tables are what a HIP engine dies without, and the top-level DLL layout of an official package is the
one that works (see the two packaging failures above). Both programs are built from this checkout, so the shape engine
carries the same local changes the Strata engine does — including `NCGEN`: `q4lite` has one resident state and no
conversation cache to park into, so `NCGEN` there forces its own full prefill *and* the next request's, which is the
same two rules the Strata engine applies around its park.

Three things cost time here and are now in the scripts:

- CMake writes `-D` values into a `.cmake` file verbatim: a Windows `-D...ROCM_ROOT=C:\Users\...` is a syntax error
  there (`Invalid character escape '\U'`). Every path is passed with forward slashes.
- clang 24 + MSVC 14.52, HIP on Windows: `std::min<int64_t>` (the template argument written out) makes the host pass
  emit both the wrapper's and the CRT's definition — `definition with same mangled name … as another definition`.
  `q4_elastic.cu` writes that one comparison as a ternary.
- The collector runs the program from the **package** (`strata.exe` since 0.2.34), with the package's `rocm\bin` first
  on `PATH`: a build folder has the exe but no Tensile data, and a HIP engine without it dies at GPU init, after the
  weights are in.
- Where that Tensile data sits differs by package kind, and `pgo_agent_probe.py` checks both places: a local engine
  package made by `add_local_build.ps1` has `rocblas\` and `hipblaslt\` at the top level, a released shape package
  keeps them under `rocm\bin` (its `BUILD.json` says `lib_dirs: ["rocm/bin"]`). Checking only the top level refused a
  q4_lite package that carried the data correctly and stopped a build whose Strata engine had already installed
  (12-06).

## Measuring an arm

`run_ab.ps1` runs the arms serially (`bench_ab.ps1` is one cell), never two at a time, with `$RunArgs`
from the launch profile, greedy, fixed prompt ids and fixed `--max-new`. It **stops the local service**,
which is also the service an agent session is talking to, so run it from a normal PowerShell window and
not from an assistant session. `-DryRun` prints the argument list and checks the paths without starting
anything.

Measured 2026-12-02 on Ryzen 5 7500F + RX 7800 XT (gfx1101), engine 0.1.70 official against the PGO
build 0.1.70.37, same run configuration, same prompts, temperature 0, seed 1234, first request after
start (so cold start is included):

| prompt | official prefill | PGO prefill | official decode | PGO decode |
| --- | --- | --- | --- | --- |
| 59 tokens | 1305 ms / 45.2 tok/s | 1089 ms / 54.2 tok/s | 25.6 tok/s | 33.3 tok/s |
| 659 tokens | 2443 ms / 269.7 tok/s | 2065 ms / 319.1 tok/s | 36.5 tok/s | 40.8 tok/s |
| 4865 tokens | 6070 ms / 801.5 tok/s | 5941 ms / 818.9 tok/s | 49.4 tok/s | 50.0 tok/s |

The PGO arm is consistently a little faster and the gap shrinks as the prompt grows. Same greedy request,
different wording between arms: the optimisation level changes floating-point association order. Not
tested here: a gfx1101 hipBLASLt tuning table — the shipped packages carry gfx1100 and gfx1151 only
(see `docs/AMD_HIP.md`).

## The Control side

These scripts pick the Control component that is in use; `build_activate.ps1 -Control` is the one that builds
it too. A Control component whose interpreter is this machine's CPython (clang-built, and its
`sitecustomize.py` platform-tag patch kept) is built by
[../packaging/package_control_local.py](../packaging/package_control_local.py);
it keeps the official payload and its own cp312 `site-packages`, and adds no packages of its own.

The base is the newest installed OFFICIAL Control, decided by `BUNDLE.json` (a local build carries a `local`
block, an official one does not) — not by the version number, which cannot tell them apart now that official
Controls carry four parts (`0.1.75.0`) just as local builds do (`0.1.75.37`). Before 12-06 the script looked
for "at most three parts" and refused to find a base on this machine at all.
