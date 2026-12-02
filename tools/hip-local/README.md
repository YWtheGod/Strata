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
| `$RunCfg` | `%LOCALAPPDATA%\Strata\launch\qw38.json` | `STRATA_RUN_CONFIG` |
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

One PowerShell trap cost a whole run: `-output=$Out` on `llvm-profdata` is split into tokens, the tool
exits 0 and writes no file. Pass it as one quoted argument.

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

These scripts pick the Control component that is in use, they do not build it. A Control component whose
interpreter is this machine's CPython (clang-built, and its `sitecustomize.py` platform-tag patch kept)
is built by [../packaging/package_control_local.py](../packaging/package_control_local.py);
it keeps the official payload and its own cp312 `site-packages`, and adds no packages of its own.
