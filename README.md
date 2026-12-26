# `uml-veristat`

`uml-veristat` is a drop-in CLI replacement for `veristat` that runs BPF verification inside a User-Mode Linux (UML) guest running the `bpf-next` kernel pinned by [`bpf-next-commit`](bpf-next-commit).

It allows you to test BPF programs against that upstream verifier without needing root privileges, QEMU, KVM, or a dedicated VM.

## Current checkpoint

The [project status and roadmap](docs/project-status.md) records the kernel
pin, validation evidence, supported capabilities, and next work.
The December kernel pin [`204d9a620`](bpf-next-commit) reports Linux
7.4.0 and includes changes from the 7.5 merge window. The
[runtime baseline](reports/selftests-baseline/2026-12-25-204d9a620-correctness-gate.md)
records **787 OK / 40 FAIL / 72 SKIP / 0 NORESULT**. The
[kernel fixes](reports/kernel-correctness/2026-12-25.md) recovered five
tests and 32 named subtests while preserving every prior pass. The
[fixture comparison](reports/runtime-fixtures/2026-12-25.md) explains
how 20 failures and one skip became passes. The
[kernel comparison](reports/bpf-next-2026-12-25.md) explains changes in
coverage, the remaining failures and the updated patch stack.

Normal builds use [LLVM 23.1.8](llvm-release) and
[upstream pahole `23e59e8f`](pahole-commit). Both were validated separately
on the September kernel. See the [compiler](reports/llvm-update/2026-12-25.md)
and [pahole](reports/pahole-update/2026-12-24.md) comparisons.

## How it works

When you run `uml-veristat prog.bpf.o`:
1. It boots a pre-compiled UML kernel (`linux`) in the background.
2. The UML guest mounts your host filesystem via `hostfs` so it can see your `.bpf.o` files.
3. It runs the real `veristat` binary *inside* the UML guest.
4. It streams the verifier output back to your terminal and exits with `veristat`'s exact exit code.

Boot overhead is typically under 1 second.

## Setup

Before you can use `uml-veristat`, you need to build the UML kernel and the `veristat` binary. A one-time setup script is provided.

```bash
cd uml-veristat
./build.sh
```

### What `build.sh` does
1. Installs host build dependencies (`apt`, `dnf`, `zypper`, or `pacman`).
2. Downloads the LLVM/Clang release in `llvm-release` and verifies its published archive digest (or builds that tag from source with `--llvm-source`).
3. Builds `pahole` from the upstream revision in `pahole-commit`.
4. Clones `bpf-next` and checks out the committed kernel pin.
5. Applies the UML/BPF patch stack (see [`patches/`](patches/)).
6. Builds the UML kernel (`linux`) with BPF and BTF enabled.
7. Builds the `veristat` binary.
8. Installs the artifacts to `~/.local/share/uml-veristat/`.

The selftests build runs in keep-going mode. A small set of UML-incompatible or
upstream-drifting selftests can fail to compile without aborting the overall
install. The supported standalone corpus is tracked by
`scripts/report_coverage.py`.

LLVM installs into `.build/llvm-install-<version>`. An update preserves the
previous compiler and archives its generated selftest outputs for comparison.
Use `LLVM_RELEASE_TAG=llvmorg-<version>` for an explicit release override;
`LLVM_INSTALL=... --reuse-llvm` requires tools matching that selected release.
`--update` refreshes the selected LLVM release while advancing the kernel pin.

*Note: The initial build takes about 15–20 minutes depending on your CPU and network speed. Subsequent `./build.sh` runs reuse build artifacts. `--update` explicitly advances the kernel pin and requires a new regression baseline.*

## Usage

Simply use `uml-veristat` exactly as you would use `veristat`:

```bash
# Basic verification
./uml-veristat my_prog.bpf.o

# Show detailed verifier log on failure
./uml-veristat -l 1 my_prog.bpf.o

# Compare two programs
./uml-veristat -C old.bpf.o new.bpf.o
```

### GDB Debugging

To stop the UML guest before `veristat` runs and attach host `gdb` to the UML
kernel process, use:

```bash
./uml-veristat --gdb-wait my_prog.bpf.o
```

The wrapper will:

1. Boot UML and pause before `veristat` runs
2. Print the UML host PID and example `gdb` commands
3. Wait until you resume the guest by creating the trigger file it prints

This reuses the same host-attach model documented in
[`gdb_demo/`](gdb_demo), but against the real
installed `uml-veristat` kernel and binaries. The recommended
[`verifier.gdb`](gdb_demo/verifier.gdb) script
now includes the usual UML signal handling and default verifier breakpoints.

### Environment Variables

You can override the paths to the kernel and veristat binaries using environment variables:

- `UML_KERNEL`: Path to the UML kernel binary (default: `~/.local/share/uml-veristat/linux`)
- `VERISTAT`: Path to the veristat binary (default: `~/.local/share/uml-veristat/veristat`)
- `UML_MEM`: Memory to allocate to the UML guest (default: `512M`)
- `UML_VERBOSE`: Set to `1` to see the full UML kernel boot log (useful for debugging kernel panics)
- `UML_MODULES`: Space-separated kernel modules (`.ko`) to load before running veristat (defaults to the installed BPF selftest modules; set to `""` to disable)

### Running `test_progs` in UML

`uml-test-progs` runs the linked BPF selftests harness inside the same UML
kernel. It is intended for runtime triage and baseline collection, while
`uml-veristat` remains the standalone verifier tool.

```bash
./uml-test-progs --list
./uml-test-progs --count
./uml-test-progs -j1 --watchdog-timeout=60 -t arena
```

The runner mounts bpffs, cgroup2 and debugfs when available and brings
loopback up with the host's `ip` command. If you use `SKIP_DEP_INSTALL=1`,
install `iproute2` (`iproute` on Fedora and Rocky Linux) on the host.
Each guest gets a fresh `/tmp` on tmpfs so tests can set
extended attributes. If the build or an explicit input lives under the
host's `/tmp`, the runner links its top-level entry into the guest.

The build places `bpf_test_no_cfi.ko` beside `test_progs` for
`struct_ops_no_cfi` to load and unload. The standalone verifier still
autoloads and packages only `bpf_testmod.ko` and the two module-order
fixtures.

## Kernel Patches

`build.sh` applies 36 patches in the following order.

| Folder | Patches | Purpose |
|--------|---------|---------|
| [`patches/uml-veristat/`](patches/uml-veristat/) | 15 | UML memory management, BPF arenas, BTF, JIT, tracing, irq_work and nofault support |
| [`patches/bpf-selftests-uml/`](patches/bpf-selftests-uml/) | 18 | Runtime support, libbpf compatibility, cpumask, arena, timer and task storage selftests |
| [`patches/test-coverage/`](patches/test-coverage/) | 3 | Program-iterator coverage, build dependency fixes, and optional gcov instrumentation |

All three folders participate in normal builds. The gcov markers only enable
instrumentation when `CONFIG_GCOV_KERNEL` is set (`UML_GCOV_BUILD=1`).

Pahole uses an upstream commit pin and source/recipe identity to rebuild
when its inputs change, regenerating kernel/module BTF and selftests.
Package and distro CI check the `tracing_struct` runtime test. The
[historical pahole correction](patches/pahole/) is no longer applied.

The stack now uses real BPF tracing/LSM and software perf implementations,
plus dynamic ftrace with direct calls. The former verification stubs and
arena allocation workarounds were removed. See the
[patch descriptions](patches/README.md) and
[current upstreaming plan](docs/upstreaming-series.md).
The [patch-impact comparison](docs/patch-impact.md) is historical;
use the [current baseline](reports/selftests-baseline/CURRENT) for runtime status.

## Verification Model

`uml-veristat` exposes an upstream kernel reality that is easy to miss: BPF
"verification" is not a single platform-independent pass.

In practice there are two layers:

1. Generic verifier checks
   - CFG validity, register typing, pointer provenance, bounds, lifetimes,
     reference tracking, helper/kfunc signatures, etc.
2. Backend-dependent compatibility checks
   - whether the selected execution target can actually lower the verified
     program: interpreter vs JIT, architecture-specific code generation, and
     feature-specific backend support.

The current kernel mixes those layers together in the verifier instead of
reporting them as two separate phases. For `uml-veristat`, that means some
failures are not "your program is invalid BPF", but "this UML/x86 JIT backend
does not support lowering this valid construct yet".

### Why arena requires JIT

Arena is the clearest example. In
`kernel/bpf/verifier.c`, `BPF_MAP_TYPE_ARENA` is rejected unless:

- `prog->jit_requested` is true
- `bpf_jit_supports_arena()` is true
- the arena has a user VM base address

This is not just a generic kfunc restriction. Arena pointers rely on
architecture-specific JIT lowering. As explained in `kernel/bpf/arena.c`,
arena pointers use the lower 32 bits of the user-space address as an offset
into a kernel VM area, and the JIT emits special addressing sequences for arena
loads/stores. `kernel/bpf/fixups.c` and `kernel/bpf/core.c` also contain
arena-specific instruction rewrites (`BPF_PROBE_MEM32`/`MEM32SX`) that are only
meaningful if the JIT backend knows how to lower them.

So arena currently means:

- generically valid verifier state is necessary but not sufficient
- the selected JIT backend must explicitly claim arena support

### Current backend-dependent gates

The upstream verifier currently folds several backend-dependent checks into
program load/verification:

- kfunc calls: `bpf_jit_supports_kfunc_call()`
- far kfunc calls: `bpf_jit_supports_far_kfunc_call()`
- arena programs: `bpf_jit_supports_arena()`
- arena-specific instruction forms: `bpf_jit_supports_insn(..., true)`
- percpu map instructions: `bpf_jit_supports_percpu_insn()`
- subprog tailcalls: `bpf_jit_supports_subprog_tailcalls()`
- private stack: `bpf_jit_supports_private_stack()`
- exceptions / throwing kfuncs: `bpf_jit_supports_exceptions()`
- fsession support: `bpf_jit_supports_fsession()`
- pointer exchange lowering: `bpf_jit_supports_ptr_xchg()`
- timed `may_goto`: `bpf_jit_supports_timed_may_goto()`

This is why `uml-veristat` should be interpreted as testing both:

- verifier semantics on the pinned `bpf-next`
- backend support of the current UML/x86 execution target

## Reproducible Coverage

Coverage numbers should be generated from the installed artifacts, not edited by
hand. Use:

```bash
cd uml-veristat
python3 scripts/report_coverage.py
```

The script runs two sweeps over the top-level installed selftest corpus:

- default `uml-veristat` output for file-level counts
- `uml-veristat -o csv` for per-program verdict counts

The default report now separates the top-level corpus into:

- standalone positive files that should load under `uml-veristat`
- expected-negative tests that are supposed to fail
- fixture-only linked/subskeleton objects that are not standalone load targets

The corpus classification and expected regression baseline live in the
machine-readable manifest
[`corpus_manifest.json`](corpus_manifest.json).
To assert that the current installed build still matches the expected file
bucket and errno baseline, run:

```bash
cd uml-veristat
python3 scripts/check_expectations.py
```

For arena-specific work, run the focused arena regression:

```bash
cd uml-veristat
python3 scripts/check_arena_expectations.py
```

The focused check requires all 11 arena objects to open and process.
It checks all 81 program verdicts, including the names of the 11
expected rejections in `verifier_arena.bpf.o`.

The top-level check uses exact file error lists and errno values,
plus limits on aggregate counts. The December build measured the
following results. The [kernel comparison](reports/bpf-next-2026-12-25.md)
documents the changes since September.

| Metric | Count |
| --- | ---: |
| Top-level objects | 1,173 |
| Expected-negative files | 7 |
| Link and subskeleton fixtures | 14 |
| Standalone inputs | 1,152 |
| Open failures | 3 |
| Processing failures | 6 |
| Program verdicts | 8,099 |
| Accepted | 5,672 |
| Rejected | 2,427 |

### Clean Upstream Baseline

It is also possible to build a clean upstream UML variant with no local patch
stack:

```bash
cd uml-veristat
./build.sh --clean --rebuild-kernel --rebuild-bpftool --rebuild-selftests --rebuild-testmod
```

This installs to `~/.local/share/uml-veristat-clean` and leaves the normal
patched install untouched.

The important point is that the clean upstream build is still usable. The
headline corpus size is only slightly smaller, because `standalone input files`
is just the filename-based input corpus after excluding expected-negative and
fixture-only objects. It is not a success count.

A historical comparison from the `9012cf249` snapshot shows the real
difference in the verification results:

| Metric | Patched UML | Clean upstream UML |
|--------|-------------|--------------------|
| Standalone input files | `873` | `862` |
| Processed files | `871` | `860` |
| Processed programs | `4378` | `4323` |
| Successful CSV rows | `2282` | `1336` |
| Failing CSV rows | `2096` | `2987` |
| Remaining failed-to-process files | `0` | `104` |
| Remaining failed-to-open files | `1` | `2` |

So the local patch stack does not merely increase the input corpus a little. It
substantially improves effective coverage by:

- turning many hard file-level failures into processable objects
- converting a large number of per-program failures into successes
- restoring whole feature classes such as tracing/session-style programs,
  `bpf_testmod`/module-BTF-dependent objects, struct_ops-heavy cases, and more
  stable diagnostic runs

The current [manifest](corpus_manifest.json) lists every excluded file
and the reasons for expected file and arena program failures.

See `patches/README.md` for detailed descriptions of each patch.

## Limitations

- Each invocation boots a fresh guest; repeated calls incur boot overhead.
- Verification depends on the guest kernel configuration and UML/x86 backend
  capabilities. A load failure can indicate an unavailable feature or missing
  harness setup, as well as invalid BPF.
- Kprobes, uprobes, hardware perf, stack unwinding and private stacks
  remain limited or unavailable. The single-CPU guest can emit a constant
  per-CPU displacement. Other guests retain the helper path.
- The guest runs as a host user process, with privileges managed inside the
  guest. Host restrictions on UML execution and host filesystem access still
  apply; guest BPF capabilities do not require granting host root privileges.
- The runtime gate excludes the known `uprobe_multi_test` hang and tolerates
  the documented `timer_mim` flake. It gates top-level results, which can
  include skipped subtests.

## Next work

Prepare the small independent upstream fixes, classify remaining runtime
failures, then refresh code coverage before choosing another gap. The
[project roadmap](docs/project-status.md#next-work-in-order) gives the order
and completion criteria. Runtime regression gating, package/distro CI,
compiler caching, and optional gcov/kmemleak workflows are already present.

## Repository layout

The project lives at the repository root (flattened from the former
`uml-veristat/` subdirectory in 2026-07): `build.sh`, the `uml-veristat`
wrapper, the `uml-test-progs` runner, `patches/`, `scripts/`,
`corpus_manifest.json`, and the `bpf-next-commit` pin. Build output goes
to `.build/` (override with `UML_VERISTAT_WORKDIR`). Also at the root:

- [`docs/`](docs/) — follow-ups, upstreaming plans, and design notes.
- [`gdb_demo/`](gdb_demo/) — verifier debugging walkthrough used by
  `--gdb-wait`.
- [`selftests/`](selftests/) — historical selftests reproduction scripts
  and reference artifacts; the legacy root wrappers `run_bpf_uml.sh`,
  `bpf_failslab_test.sh`, and `init_failslab` forward there.

If you have an existing checkout with build state under
`uml-veristat/.build/`, move it once with `mv uml-veristat/.build .build`
to keep the cached bpf-next and LLVM trees, then remove
`.build/pahole-build` and `.build/pahole-install` (pahole bakes absolute
library paths) and run `./build.sh` once — it rebuilds pahole and
refreshes the installed `selftests` symlink, which points into `.build`.
