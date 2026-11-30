# SEC-20: Post-Initialization Allocation Guard (Linux, test builds)

Status: implemented (2026-11-27). See "Results".

## Goal

Close SEC-20 with one test-build guard that kills a tile child on any
post-initialization backing allocation, reallocation, or deallocation. The
guard covers C/C++ (libc heap), Zig allocators, and direct page mappings. It
runs under the whole existing integration and system suite, and one new test
proves each detection path fires.

## Background

SEC-20 (V2.10.S14 security audit): "no test detects post-initialization
allocation … Needs a design for test-build allocator instrumentation in tile
children (C `malloc` interposition plus a guarded Zig allocator)."
`security.md` (Verification And Enforcement) requires detection of
post-init backing allocation, reallocation, or deallocation, covering
dependency (C/C++) calls, across normal, saturation, malformed-input, and
error/recovery paths.

Scope: Linux (glibc, dynamically linked, the default target). macOS and
Windows are out of scope.

## Allocation boundary

Upstream `fd_topo_run_tile` (Linux, `src/disco/topo/fd_topo_run.c`) runs the
whole init sequence and the run loop with no hook in between:

```
tile_main.zig stemRun()             ← launch spec, topo_build, boot, config handoff
  └─ runTileSimple()                ← tile_run.c tk_topo_run_tile_simple()
       └─ fd_topo_run_tile()
            ├─ fd_topo_join_tile_workspaces
            ├─ privileged_init
            ├─ sandbox / uid switch
            ├─ fd_topo_fill_tile, fd_metrics_register
            ├─ unprivileged_init
            │    ▲── ARM ───   (start of run_tile->run)
            ├─ run_tile->run         ← steady state: no allocation
            │    ▼── DISARM ── (run returned: quiesced shutdown)
            └─ return / process exit (crash-only; no cleanup)
```

The guard therefore cannot be armed from `stemRun()` before `runTileSimple`
(that is before init). It is armed by a trampoline around `run_tile->run`.
Cleanup at quiesced shutdown is allowed (`security.md`), so the guard is
disarmed when `run` returns.

## Design

One process-wide atomic `armed` flag, owned by the C guard. Three layers read
it:

| Layer | Catches | Mechanism |
|-------|---------|-----------|
| libc heap | C, Firedancer C, C++ (`operator new`/`delete` → `malloc`/`free` in Zig's bundled libc++), libc-internal allocation, Zig `c_allocator` | Executable-defined `malloc`, `calloc`, `realloc`, `free`, `posix_memalign`, `aligned_alloc`, `memalign`, forwarding to glibc's exported `__libc_malloc`/`__libc_calloc`/`__libc_realloc`/`__libc_free`/`__libc_memalign` |
| page mappings | Zig `page_allocator` and everything backed by it (`SafeAllocator` = Debug/ReleaseSafe `init.gpa`, `SmpAllocator`, arenas), direct C `mmap` | Executable-defined `mmap`, `mmap64`, `munmap`, `mremap`, forwarding through `syscall(2)`. With `link_libc`, `std.posix.mmap`/`munmap`/`mremap` call these libc symbols, and glibc exports them weak |
| Zig allocator | Zig allocations served from already-mapped pages (no new `mmap`): any use of the allocator `stemRun` receives | Test-build `GuardedAllocator` wrapping `init.gpa` in `stemRun`; its `alloc`/`resize`/`remap`/`free` abort when armed |

When armed, any call writes one fixed line to fd 2 with `write(2)`
(`tk_alloc_guard: post-init <fn>`) and calls `abort()`. Nothing allocates on
that path. `free(NULL)` is allowed. glibc's own internal `mmap` calls (inside
`malloc`) do not go through the exported symbol; they are already covered by
the heap layer.

Aborting on the first violation reports through the supervisor's existing
crash classification (`CrashReason.signal`), so no new metric or diagnostic
slot is needed (that would be a telemetry-schema decision, as with SEC-21).

### Guard (test-build only C file)

`src/tickoni/test/alloc_guard/tk_alloc_guard.c`, linked into
`tickoni-supervisor` only when `-Dtest=true` and the target OS is Linux.
Exports `tk_alloc_guard_arm()`, `tk_alloc_guard_disarm()`,
`tk_alloc_guard_armed()`, and `tk_alloc_guard_self_test(mode)`.

Only tile children arm the guard. The supervisor parent links the same code
but never arms it.

### Arming hook (`tile_run.c`, all builds, inert by default)

`tk_topo_run_tile_simple` copies the selected `fd_topo_run_tile_t` to a local.
If hooks have been registered, it swaps `.run` for a trampoline:
`arm(); orig_run(topo, tile); disarm();`. A new
`tk_tile_run_set_alloc_hooks(arm, disarm)` registers the hooks. With no hooks
registered (production), the descriptor is passed through unchanged.

This follows the existing test-fault pattern (`tk_cnc_liveness_fault_set`):
C code is always compiled, and only Zig test-build code turns it on.

### Registration and Zig guard (`tile_main.zig`, `src/app/tickoni/alloc_guard.zig`)

At the top of `stemRun`, in test builds on Linux, replace `allocator` with
`GuardedAllocator{ .child = allocator }.allocator()`. Next to the existing
`setLivenessFaults` call:

```zig
if (rt.test_build.enabled and builtin.os.tag == .linux)
    c_abi.alloc_guard.install(spec.alloc_guard_self_test);
```

`install` registers the arm/disarm hooks. When the self-test mode is non-zero,
the arm hook arms the guard and then performs exactly one violation of that
mode (see below). The `extern` declarations sit behind the comptime
test-build gate, so production builds never reference the guard symbols.

### Negative-test knob (`LaunchSpec`)

Add a test-only `alloc_guard_self_test: u8` field (0 = off, 1 = libc
`malloc`, 2 = `mmap`, 3 = Zig allocator; `AllocGuardSelfTest` enum, stored as
`u8` and rejected on read if unknown; launch-spec version 4). It is plumbed
the same way as the stuck hook: `alloc_guard_self_test_tile_idx` plus
`alloc_guard_self_test` in `ProcessPipelineConfig` select one tile.

## Tests

1. **Existing suite as the positive test.** `just test-integration-tk` and
   the system lane run every tile (tkings…tkrepl) under the guard on the paths
   they already exercise: normal runs; malformed and invalid input (14
   integration files); saturation, overrun and backpressure
   (`test_link_bounds`, tkdedu, tkpoly, tkdiag, metric); and HALT, crash and
   restart (21 files). Passing means no tile allocated, reallocated, or freed
   in steady state on any of those paths.
2. **New negative test**
   `src/tickoni/test/integration/test_process_alloc_guard.zig`: for each
   self-test mode (libc, mmap, Zig), start a minimal topology with that mode
   set on one tile. Assert that tile is `crashed` with `CrashReason.signal`
   and the others are not. This proves each layer and the arming boundary in a
   real tile child. It mirrors `test_process_topology.zig` "a self-exiting
   tile is reported crashed via exit_code". Register it in
   `build-lib/lanes/integration.zig`. Check the lane's run-series cap.
3. Extend the `launch_spec.zig` round-trip unit test with the new field.

## If the existing suite trips the guard

That is a real finding, not noise. Typical causes are a libc call that
allocates lazily on first use (for example timezone loading, stdio buffers),
a thread created after init (stack `mmap`), or a stem callback that allocates.
Stop and report the tile, call site and path. Do not silence the guard. Each
fix (pre-warm in init, or remove the allocation) gets its own decision.

## Files changed

| File | Change |
|------|--------|
| `src/tickoni/test/alloc_guard/tk_alloc_guard.c` | New: glibc heap + mmap replacement, arm/disarm/armed/self-test |
| `src/tickoni/c_abi/shim/tile_run.c` | Optional arm/disarm trampoline around `run`; hook setter |
| `src/app/tickoni/alloc_guard.zig` | New: test-build-only `wrap()`, `install()` and `GuardedAllocator` (supervisor-only, next to its only caller) |
| `src/app/tickoni/tile_main.zig` | Wrap `allocator`; call `install` next to `setLivenessFaults` |
| `src/tickoni/runtime/launch_spec.zig` | `alloc_guard_self_test` field + round-trip test |
| `src/app/tickoni/supervisor.zig` | Per-tile `alloc_guard_self_test` config → launch spec |
| `build-lib/lib/helpers.zig` | Link the guard into `tickoni-supervisor` when `build_tests` and Linux (pass `build_tests` to `createSupervisorExe`) |
| `src/tickoni/test/integration/test_process_alloc_guard.zig` | New negative test |
| `build-lib/lanes/integration.zig` | Register the new test; `max_run_count` 27 → 28 |
| `doc/execution/audits/stories/V2.10.S14-security-audit.md` | SEC-20 → Fixed (Linux, test builds); finding text points at the guard |
| `doc/execution/security.md` | Verification And Enforcement: name the guard and where it runs; keep the non-Linux gap explicit |
| `doc/execution/testing-tickoni.md` | Integration lane runs under the allocation guard on Linux |

## Done when

1. `zig build -Dtest=true` (Linux) links the guard. A production build
   (`-Dtest=false`) does not: `nm tickoni-supervisor` shows no
   `tk_alloc_guard_*`.
2. The negative test passes for all three modes.
3. `just test-integration-tk` and the system lane pass under the guard. Grep
   the lane output for the new test name: lane steps are chained, so an early
   failure skips later files.
4. Docs above are updated and SEC-20 is marked Fixed for Linux.

## Results

- Test build links the guard; the production build does not (no
  `tk_alloc_guard_*` symbols and no `malloc`/`mmap` replacement; only
  `tile_run.c`'s inert hook statics).
- `test_process_alloc_guard.zig`: 3/3 pass; the guard reported
  `post-init malloc`, `post-init mmap` and `post-init zig alloc`.
- First run under the guard: the guard fired on no production path. Four
  integration files failed with every tile alive: `test_tile_tkpoly` (tkpoly
  never self-stopped), `test_tile_tkmodl` (same), `test_tile_tkagnt` and
  `test_minimal_setup` (one audit record short). Cause: `9ae625585` added an
  event-count gate to tknorm and tkdedu, so they exited on the last data event
  before forwarding tkings's `RUN_END`; downstream tiles never saw it. The
  failures were hidden because `f399f0c1c` broke the `-Dtest=true` build.
  Fixed here by removing both gates (the tiles stop on `RUN_END`, as tkpoly
  and the other stems do).
- After the fix, `just test-all` passes (unit, integration, system, coverage;
  e2e is a placeholder), with the guard armed in every tile child and firing
  only in `test_process_alloc_guard.zig`.

## Risks

| Risk | Mitigation |
|------|-----------|
| ASan also replaces malloc | No conflict today: ASan runs only on Firedancer's C unit tests (`sanitize-check-fd`, clang via make). Tickoni's own C (`src/tickoni/c_abi/shim/*.c`, `src/tickoni/test/unit/*.c`) is compiled by Zig without `-fsanitize=address` in every lane, and `sanitize-check-tk` is the plain Zig unit lane. That missing ASan coverage of Tickoni C is a separate gap. If an ASan-built supervisor is added later, do not link the guard into it |
| A static or musl target gives duplicate symbols | Guard is linked only for the default dynamic glibc Linux target |
| Existing suite finds real violations and blocks the step | Expected value of the step; report per "If the existing suite trips the guard" |
| Zig code using a global allocator other than `init.gpa` from pre-mapped pages | Caught only if it reaches `malloc` or `mmap`; review found no allocator reachable from stem callbacks (audit row 5) |

## Out of scope

- macOS and Windows.
- Counting violations in metrics instead of aborting.
- The supervisor parent process (not a tile; not armed).
- `brk`/`sbrk` (only glibc's heap uses them, and that path is already covered
  by the heap layer).
- There is no `ZIG_ALLOCATOR_DEBUG` env var; the `ZIG_*` env propagation from
  `f399f0c1c` is not used by this plan.
