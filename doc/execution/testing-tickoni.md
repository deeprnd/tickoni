# Tickoni Testing

This document summarizes the justfile-oriented test layers for the current
Tickoni repository.

<p align="center">
  <!-- badge:build:start -->
  <img alt="Build" src="https://img.shields.io/badge/build-passing-brightgreen?style=flat-square" />
  <!-- badge:build:end -->

  <!-- badge:quality:start -->
  <img alt="Quality" src="https://img.shields.io/badge/quality-passing-brightgreen?style=flat-square" />
  <!-- badge:quality:end -->

  <!-- badge:security:start -->
  <img alt="Security" src="https://img.shields.io/badge/security-failing-red?style=flat-square" />
  <!-- badge:security:end -->
</p>

<p align="center">
  <!-- badge:unit:start -->
  <img alt="Unit Tests" src="https://img.shields.io/badge/unit%20tests-passing-brightgreen?style=flat-square" />
  <!-- badge:unit:end -->

  <!-- badge:integration:start -->
  <img alt="Integration Tests" src="https://img.shields.io/badge/integration%20tests-passing-brightgreen?style=flat-square" />
  <!-- badge:integration:end -->

  <!-- badge:system:start -->
  <img alt="System Tests" src="https://img.shields.io/badge/system%20tests-passing-brightgreen?style=flat-square" />
  <!-- badge:system:end -->

  <!-- badge:e2e:start -->
  <img alt="E2E Tests" src="https://img.shields.io/badge/e2e%20tests-unknown-lightgrey?style=flat-square" />
  <!-- badge:e2e:end -->
</p>

<p align="center">
  <!-- badge:cov-fd:start -->
  <img alt="Engine Coverage" src="https://img.shields.io/badge/engine%20coverage-unknown-lightgrey?style=flat-square" />
  <!-- badge:cov-fd:end -->

  <!-- badge:cov-tk:start -->
  <img alt="Tests Coverage" src="https://img.shields.io/badge/tests%20coverage-failing-red?style=flat-square" />
  <!-- badge:cov-tk:end -->
</p>

The [Testing Firedancer](../testing.md) page is the Firedancer-style test
guide. This file is intentionally separate for now so the current `justfile`
command matrix can be documented without merging those two views.

Both component E2E recipes currently return `@true`, so the E2E badge must
remain `unknown` when their aggregate exits successfully. A failing aggregate
may still show a failure. Use the named integration, system, or CI lane results
for the coverage they actually provide.

## Test-Driven Development

Tickoni development should follow test-driven development. After planning a
change and before implementing it, write the narrowest test that captures the
new behavior, regression, or invariant. The implementation is complete only
when that test passes in the correct lane and the relevant broader validation
still passes.

Do not rely on custom throwaway verification scripts as the only proof for new
behavior. If a one-off script or ad hoc command is needed to prove a feature,
that is a signal that a unit, integration, e2e, system, quality, or security
test is missing. Add the test to the correct scope below and wire it through
the existing `justfile`, `build.zig`, or Make-backed command path as
appropriate.

## Test Layers

The repository currently has:

- Harness unit tests for Tickoni-owned supervisor, topology, queue, sandbox,
  synthetic order event spine, audit, case, disp, schema, model, adapter, and
  evidence module behavior
- Qt harness tests for the Qt terminal CMake build tree
- **CLI unit and integration tests** — fixture-backed, no llama.cpp or
  live tiles required. Verifies `tickoni --version` and `tickoni doctor`
  contracts via `test-unit-cli` and `test-integration-cli`.
- Tickoni integration tests for schema pipeline fixture contracts and
  tile-boundary scenario coverage (tkcase, tkdisp, tkagnt, replay, audit)
- explicit Tickoni system tests for live `tkmodl` compatibility against a local
  `llama.cpp` server and downloaded GGUF model
- Firedancer-derived C unit tests through the upstream unit-test Make target
- Firedancer-derived e2e/integration-test through CI (locally, `test-e2e-fd` is a no-op)
- Cross-platform conformance comparison via
  `contrib/tool/readme/compare_build_artifact_conformance.py` (ignores platform-specific fields)
- Aggregate gates that compose build, quality, security, and test checks

## Idle Park/Wake Tests

The park/wake plan
([`plans/stem-idle-park-wake.md`](plans/stem-idle-park-wake.md), Task 2) adds
these tests to the existing lanes; the lanes and recipes do not change.

- `test-unit-tk` (all six targets):
  - `test-wake` (`src/tickoni/test/unit/test_wake.c`), two threads on one
    shared mapping with the shared flags: a wake-up reaches a parked waiter; a
    `seq` that has already changed returns at once (and counts as a ring); the
    timeout returns; on Windows a signal sent before the wait is not lost.
  - `test-stem-park` (`src/tickoni/test/unit/test_stem_park.c`): `fd_stem.c`
    compiles with the park path on and none of the optional stem callbacks
    defined.
  - `topo_build`: every tile has exactly one wake object under its props key;
    every producer of a tile's input links uses that tile's wake object
    writable.
- `test-integration-tk-infra-process` (`test_stem_heartbeat.zig`, with
  `stem_liveness.zig`):
  - an idle topology parks (the park and timeout counters advance); every
    heartbeat stays fresh and no tile is stale; a tile stopped with SIGSTOP is
    still classified stale.
  - Cross-process wake-up: an external `link.Producer` publishes into a parked
    tile; the tile's `rung_cnt` advances and the fragment is consumed.
  - HALT of a fully parked topology completes within 1 s with a 3 s park
    timeout, so a HALT the supervisor does not ring would outlast the stop
    grace.
  - Lost wake-up stress test: a 1 s park timeout (the test-build hook
    `ProcessConfig.park_timeout_ns`, carried to each tile in its `LaunchSpec`
    like the liveness faults) and a stale threshold above it; 1,000 single
    fragments at random 0–30 ms gaps, each audited within 100 ms of its
    publish, so a lost wake-up (about 1 s) is unmistakable.
- `test-integration-tk-infra-tile` (`test_tile_metric.zig`):
  - an idle metric tile parks: its counters advance and its heartbeat stays
    fresh;
  - an HTTP request to the parked tile is answered within one park timeout
    plus a 90 ms margin;
  - under sparse traffic, its observer count on the ingest link matches the
    fragments published, with no overrun on any of its links.
- `test-perf-tk` (`src/tickoni/test/perf/test_idle_park_baseline.zig`), on the
  event spine process topology (no payment topology exists):
  - idle cost: 10 s idle, with per-tile CPU time (from `tk_os_stats`) and
    wake-ups per second (from the wake counters);
  - first-event latency through the event spine, both after 1 s idle and with
    events at fixed 10 ms gaps;
  - saturated throughput, for decision D3's regression budget.

## Test Commands

CI uses the platform-qualified forms of these recipes. The bare forms below
are local host dispatchers only.

Tickoni-owned Zig:

- `just test-unit-tk` — Tickoni harness unit tests (unified `zig build test-unit-tk` compiles + runs)
- `just test-unit-cli` — CLI unit tests (`tickoni --version` and `tickoni doctor` contracts)
- `just test-integration-tk` — Tickoni integration tests (Zig `zig build integration-test`)
- `just test-integration-tk-infra` — the infra lane: runs `test-integration-tk-infra-tile`,
  then `test-integration-tk-infra-process`, one after the other
- `just test-integration-tk-infra-tile` — one test file per tile (`test_tile_*.zig`)
- `just test-integration-tk-infra-process` — supervisor, topology, link, heartbeat and
  model-HTTP files (everything in the infra lane that is not a `test_tile_*.zig` file).
  The process topology tests exercise `eventSpineProcess()` with a synthetic
  order fixture; they do not prove case dispatch or a replay verdict in
  that ten-tile topology.
  `test_process_wksp_exclusive_create.zig` checks that a workspace name another
  process holds cannot be created again, on every OS. It spawns `tk-wksp-probe`, a
  test-only executable built under `-Dtest` and installed next to `tickoni-supervisor`.
  The Windows side of that rule lives in `src/util/shmem/fd_shmem_windows.c`, part of
  the prebuilt Firedancer libraries: after changing it, run `just build-fd` before the
  lane, because `zig build` does not rebuild them.
- `just test-integration-tk-domain` — investment policy, trades, replay
- `just test-integration-cli` — CLI integration tests (spawn the `tickoni` binary)
- `just test-system-tk` — System tests with live llama.cpp server

Qt terminal:

- `just test-qt` — Qt CMake build and smoke test
- `just test-qt-linux-x86` — Qt build + smoke on Linux x86

Firedancer-derived C:

- `just test-unit-fd` — Firedancer unit tests (Make-backed, huge-page aware)
- `just test-e2e-fd` — **no-op placeholder** (`@true`). The Firedancer integration-test target is exercised through CI directly; this recipe has not been wired locally.

Aggregates:

- `just test-unit-all` — unit lane across all codebases (unit + CLI + infra + FD); badge-wrapped through `contrib/tool/readme/run-badged-command.py`
- `just test-integration-all` — integration lane (integration-tk + CLI integration)
- `just test-e2e-all` — e2e lane (currently all no-op placeholders)
- `just test-system-all` — system lane (requires llama.cpp)
- `just test-all` — unit + integration + coverage + system + e2e
- `just test-cov-tk` — Tickoni harness coverage
- `just test-cov-fd` — Firedancer coverage (no-op locally; CI coverage is pre-existing and requires LLVM toolchain)
- `just test-cov-all` — both coverage lanes
- `just tests-all` — build + quality + security + tests (full handoff gate, aggregator-of-aggregators only)

Current placeholder test recipes:

- `just test-integration-fd` — no-op (`@true`). Firedancer does not have a
  separate repo-facing intermediate integration layer.
- `just test-e2e-tk` — no-op (`@true`). Tickoni e2e is currently folded into
  `test-integration-cli`; that lane does not substitute for an E2E check.
  E2E-tk is waiting for third-party system integrations to be available locally.
- `just test-system-fd` — no-op (`@true`). Firedancer system testing uses
  `test-e2e-fd` (also a no-op locally; CI exercises Firedancer integration-test directly).
- `just test-e2e-fd` — no-op (`@true`). CI exercises Firedancer's
  `integration-test` target directly through the
  build stage rather than this local recipe. The local recipe provides no test
  evidence.

Placeholder commands return `@true` in the `justfile`, following the repo
tooling rule that no-op component variants live in the `justfile` and not in
shell scripts. Do not remove or rename them without explicit instruction.

## Current Test Command Matrix

This table documents every test recipe in the `justfile` with its scope,
platform coverage, and current active/placeholder status. It is the single
reference for which commands exist and which are stubbed.

### Unit Tests

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-unit-tk` | Tickoni harness (supervisor, topology, queue, sandbox, event spine, audit, case, disp, schema, model, adapter, evidence) | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-unit-tk-linux-arm` | Tickoni harness — Linux ARM | Linux ARM | Active |
| `test-unit-tk-linux-x86` | Tickoni harness — Linux x86 | Linux x86 | Active |
| `test-unit-tk-macos-arm` | Tickoni harness — macOS ARM | macOS ARM | Active |
| `test-unit-tk-macos-x86` | Tickoni harness — macOS x86 | macOS x86 | Active |
| `test-unit-tk-windows-arm` | Tickoni harness — Windows ARM | Windows ARM | Active |
| `test-unit-tk-windows-x86` | Tickoni harness — Windows x86 | Windows x86 | Active |
| `test-unit-cli` | CLI version/doctor contracts | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-unit-cli-linux-arm` | CLI — Linux ARM | Linux ARM | Active |
| `test-unit-cli-linux-x86` | CLI — Linux x86 | Linux x86 | Active |
| `test-unit-cli-macos-arm` | CLI — macOS ARM | macOS ARM | Active |
| `test-unit-cli-macos-x86` | CLI — macOS x86 | macOS x86 | Active |
| `test-unit-cli-windows-arm` | CLI — Windows ARM | Windows ARM | Active |
| `test-unit-cli-windows-x86` | CLI — Windows x86 | Windows x86 | Active |
| `test-unit-fd` | Firedancer C unit tests (Make-backed, huge-page aware) | Linux x86 (GCC) | Active |
| `test-unit-fd-linux-arm-gcc` | Firedancer C — Linux ARM GCC | Linux ARM | Active |
| `test-unit-fd-linux-arm-gcc-run` | Firedancer C — build+run Linux ARM | Linux ARM | Active |
| `test-unit-fd-linux-x86-clang` | Firedancer C — Linux x86 Clang | Linux x86 | Active |
| `test-unit-fd-linux-x86-clang-run` | Firedancer C — build+run Linux x86 Clang | Linux x86 | Active |
| `test-unit-fd-linux-x86-gcc` | Firedancer C — Linux x86 GCC | Linux x86 | Active |
| `test-unit-fd-linux-x86-gcc-run` | Firedancer C — build+run Linux x86 GCC | Linux x86 | Active |
| `test-unit-fd-macos-arm` | Firedancer C — macOS ARM | macOS ARM | Active |
| `test-unit-fd-macos-x86` | Firedancer C — macOS x86 | macOS x86 | Active |
| `test-unit-fd-windows-arm` | Firedancer C — Windows ARM | Windows ARM | Active |
| `test-unit-fd-windows-x86` | Firedancer C — Windows x86 | Windows x86 | Active |
| `test-unit-infra-all` | Python infra tests (build, setup, tooling) | All | Active |
| `test-unit-infra-build` | `contrib/build/tests/` — build orchestrator, make resolver, zig config | All | Active |
| `test-unit-infra-setup` | `contrib/setup/tests/` — asset resolution, ccache, checks, install, minisign, msvc, openssl, shell, zig | All | Active |
| `test-unit-infra-tooling` | `contrib/tool/tests/` — dynamic opts, justfile refs, llama server, qt installer, badge updater | All | Active |

### Integration Tests

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-integration-tk` | Tickoni integration (schema pipeline, tile-boundary scenarios, replay, audit) | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-integration-tk-linux-arm` | Tickoni integration — Linux ARM | Linux ARM | Active |
| `test-integration-tk-linux-x86` | Tickoni integration — Linux x86 | Linux x86 | Active |
| `test-integration-tk-macos-arm` | Tickoni integration — macOS ARM | macOS ARM | Active |
| `test-integration-tk-macos-x86` | Tickoni integration — macOS x86 | macOS x86 | Active |
| `test-integration-tk-windows-arm` | Tickoni integration — Windows ARM | Windows ARM | Active |
| `test-integration-tk-windows-x86` | Tickoni integration — Windows x86 | Windows x86 | Active |
| `test-integration-tk-infra` | Infra lane: `-tile`, then `-process`, sequentially (never concurrent: both spawn tile processes that share ports and workspaces) | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-integration-tk-infra-tile` | Per-tile files: metric, tkagnt, tkgate, tkaudt, tkdedu, tkdiag, tkings, tkmodl, tknorm, tkpoly | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-integration-tk-infra-process` | Process, topology, link-bound, minimal-setup, stem-heartbeat, allocation-guard and workspace exclusive-create files, plus the mock-server and model-HTTP series | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-integration-tk-domain` | Domain lane: investment policy, allowed/blocked trades, replay | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-integration-cli` | CLI integration (spawn tickoni binary) | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-integration-cli-linux-arm` | CLI integration — Linux ARM | Linux ARM | Active |
| `test-integration-cli-linux-x86` | CLI integration — Linux x86 | Linux x86 | Active |
| `test-integration-cli-macos-arm` | CLI integration — macOS ARM | macOS ARM | Active |
| `test-integration-cli-macos-x86` | CLI integration — macOS x86 | macOS x86 | Active |
| `test-integration-cli-windows-arm` | CLI integration — Windows ARM | Windows ARM | Active |
| `test-integration-cli-windows-x86` | CLI integration — Windows x86 | Windows x86 | Active |
| `test-integration-fd` | Firedancer integration | All | **Placeholder** (`@true`) |

### E2E Tests

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-e2e-tk` | Tickoni e2e (waiting for 3rd-party system integrations) | All | **Placeholder** (`@true`) |
| `test-e2e-fd` | Firedancer e2e/integration-test | All | **Placeholder** (`@true`) |

### System Tests

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-system-tk` | System tests with live llama.cpp server | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-system-tk-linux-arm` | System — Linux ARM | Linux ARM | Active |
| `test-system-tk-linux-x86` | System — Linux x86 | Linux x86 | Active |
| `test-system-tk-macos-arm` | System — macOS ARM | macOS ARM | Active |
| `test-system-tk-macos-x86` | System — macOS x86 | macOS x86 | Active |
| `test-system-tk-windows-arm` | System — Windows ARM | Windows ARM | Active |
| `test-system-tk-windows-x86` | System — Windows x86 | Windows x86 | Active |
| `test-system-fd` | Firedancer system | All | **Placeholder** (`@true`) |

### Performance Tests

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-perf-tk` | Tickoni performance tests | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-perf-tk-linux-arm` | Perf — Linux ARM | Linux ARM | Active |
| `test-perf-tk-linux-x86` | Perf — Linux x86 | Linux x86 | Active |
| `test-perf-tk-macos-arm` | Perf — macOS ARM | macOS ARM | Active |
| `test-perf-tk-macos-x86` | Perf — macOS x86 | macOS x86 | Active |
| `test-perf-tk-windows-arm` | Perf — Windows ARM | Windows ARM | Active |
| `test-perf-tk-windows-x86` | Perf — Windows x86 | Windows x86 | Active |
| `test-perf-fd` | Firedancer performance | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-perf-qt` | Qt performance | All | Active |
| `test-perf-all` | All performance lanes | All | Active |

### Coverage Tests

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-cov-tk` | Tickoni harness coverage | Linux x86, ARM; macOS x86, ARM; Windows x86, ARM | Active |
| `test-cov-tk-linux-arm` | Coverage — Linux ARM | Linux ARM | Active |
| `test-cov-tk-linux-x86` | Coverage — Linux x86 | Linux x86 | Active |
| `test-cov-tk-macos-arm` | Coverage — macOS ARM | macOS ARM | Active |
| `test-cov-tk-macos-x86` | Coverage — macOS x86 | macOS x86 | Active |
| `test-cov-tk-windows-arm` | Coverage — Windows ARM | Windows ARM | Active |
| `test-cov-tk-windows-x86` | Coverage — Windows x86 | Windows x86 | Active |
| `test-cov-fd` | Firedancer coverage | Linux x86-clang | **No-op** (LLVM required; CI coverage is pre-existing) |
| `test-cov-fd-linux-x86-clang` | Coverage — Linux x86 Clang | Linux x86 | **No-op** |

### Aggregates

| Recipe | Scope | Platforms | Status |
|--------|-------|-----------|--------|
| `test-unit-all` | All unit lanes (TK + CLI + infra + FD) | Linux x86 (GCC) | Active |
| `test-integration-all` | All integration lanes (integration-tk + CLI) | Linux x86 (GCC) | Active |
| `test-e2e-all` | All e2e lanes | All | **All placeholders** |
| `test-system-all` | All system lanes | Linux x86 (GCC) | Active |
| `test-perf-all` | All performance lanes | Linux x86 (GCC) | Active |
| `test-cov-all` | All coverage lanes | Linux x86 (GCC) | Active |
| `test-all` | Unit + integration + coverage + system + e2e | Linux x86 (GCC) | Active |

### CI-Specific Build Recipes (used by `_ci-build.yml`)

| Recipe | Purpose | Platforms |
|--------|---------|-----------|
| `build-test-unit-fd-linux-arm-gcc` | Build FD test executables only (no lib rebuild) | Linux ARM |
| `build-test-unit-fd-linux-x86-clang` | Build FD test executables only (no lib rebuild) | Linux x86 |
| `build-test-unit-fd-linux-x86-gcc` | Build FD test executables only (no lib rebuild) | Linux x86 |
| `build-test-unit-fd-macos-arm` | Build FD test executables only (no lib rebuild) | macOS ARM |
| `build-test-unit-fd-macos-x86` | Build FD test executables only (no lib rebuild) | macOS x86 |
| `build-test-unit-fd-windows-arm` | Build FD test executables only (no lib rebuild) | Windows ARM |
| `build-test-unit-fd-windows-x86` | Build FD test executables only (no lib rebuild) | Windows x86 |

### Placeholder Summary

These recipes intentionally return `@true` in the `justfile` to preserve
command shape stability. They are **not** dead code — they signal that a
test layer exists but is not yet implemented:

- `test-integration-fd` — Firedancer does not have a separate repo-facing
  intermediate integration layer; CI exercises `integration-test` directly.
- `test-e2e-tk` — Tickoni e2e is waiting for 3rd-party system integrations
  to be available locally.
- `test-e2e-fd` — Firedancer internals are e2e-tested through CI build stage,
  not via a local recipe.
- `test-system-fd` — Firedancer system testing uses `test-e2e-fd` (also a
  no-op locally).
- `test-cov-fd` / `test-cov-fd-linux-x86-clang` — Requires LLVM toolchain
  not installed on this host; CI coverage is pre-existing.

Do not remove these placeholders without explicit instruction. When a
change may affect behavior currently covered only by a Firedancer runtime
path, or before broad handoff on risky work, note whether any placeholder
lane is relevant.

## What `tests-all` Runs

`just tests-all` runs these commands in order (aggregator-of-aggregators only):

1. `just quality-check-all` — format + lint + proto + yaml + spell
2. `just build-all` — Firedancer + Tickoni + Qt
3. `just test-all` — unit + integration + coverage + system + e2e
4. `just security-check-all` — engine + CodeQL + gitleaks + seccomp + proof + sanitizer

`just test-all` runs these commands in order:

1. `just test-unit-all`
2. `just test-integration-all`
3. `just test-system-all`
4. `just test-e2e-all`
5. `just test-cov-all`

`just test-unit-all` is badge-wrapped through
`contrib/tool/readme/run-badged-command.py` so the README status badges reflect the
same aggregate commands developers use locally.

## CLI Unit and Integration Tests

The CLI test layer replaces the former "demo conformance suite". It tests the
`tickoni` binary directly (via `test-unit-cli`) and its integration behavior
(via `test-integration-cli`) without requiring llama.cpp, live tiles, or any
external tooling.

### What it verifies

1. **`tickoni --version` contract** — asserts the output starts with `Tickoni `
   and contains all required fields: Build (`release` or `dev`), Build ID,
   Commit (a full 40- or 64-hex commit id), OS, Policy Schema, Replay Schema,
   Compiler; and no tier or manifest line (`version-identity.md`).

2. **`tickoni doctor` contracts** — verifies both `--plain` and `--json` output.
   Plain output must contain `tickoni doctor — host report` and `OS: `, and no
   tier. JSON output must contain `os`, `arch`, `result`, and `checks` array,
   and no `platform_tier`. The `source_build` check reports the binary's own
   build: `pass` for a release build, `warn` for a dev or dirty one.

### Cross-platform CI

The `fixture-cli` CI job in `_ci-cli.yml` runs `test-integration-cli` on all
supported platforms (Linux x86/ARM, macOS x86/ARM, Windows x86/ARM) to verify
the binary runs correctly and the version/doctor contracts hold.

## Infrastructure (Python) Unit Tests

`just test-unit-infra-all` runs Python `pytest` suites across three contrib
subtrees, each testing build, setup, or tooling infrastructure rather than
application code:

- `just test-unit-infra-build` — `contrib/build/tests/`
  (`test_build_orchestrator.py`, `test_build_resolve_make.py`,
  `test_zig_build_configuration.py`)
- `just test-unit-infra-setup` — `contrib/setup/tests/`
  (`test_setup_asset_resolution.py`, `test_setup_ccache.py`, `test_setup_checks.py`,
  `test_setup_install_method.py`, `test_setup_minisign.py`, `test_setup_msvc.py`,
  `test_setup_openssl_build.py`, `test_setup_shell.py`, `test_setup_zig.py`)
- `just test-unit-infra-tooling` — `contrib/tool/tests/`
  (`test_dynamic_test_opts.py`, `test_justfile_script_refs.py`,
  `test_llama_server.py`, `test_qt_installer.py`, `test_badge_updater.py`)

These tests validate Python infrastructure that the build, CI, and developer
tooling depend on. They are included in `test-unit-all` via
`test-unit-infra-all` so they run alongside Zig unit tests and CLI tests.
The pytest cache and basetemp live under `just/build/pytest` and
`just/build/pytest-cache` to keep them out of source control.

## Test Selection Rules

Run the narrowest relevant set first, then broaden when risk is high. The
current test task source of truth is the repository root `justfile`; run these
commands from the repository root unless noted otherwise.

- Tickoni Zig supervisor, topology, tile lifecycle, queue wrapper, sandbox
  wrapper, synthetic order event spine, schema, model, adapter, or evidence
  change: `just test-unit-tk`
- Tickoni coverage-sensitive change: `just test-cov-tk`
- Firedancer-derived C infrastructure, tango, disco, waltz, util, or ballet
  change: `just test-unit-fd`
- Firedancer coverage-sensitive change: `just test-cov-fd`
- **CLI version/doctor contract, or tickoni binary change**: `just test-unit-cli` and `just test-integration-cli`
- Cross-boundary Tickoni/Firedancer unit-impacting change: `just test-unit-all`
- Qt terminal C++ or QML change: `just test-qt`
- Runtime topology, workspace setup, local process startup, Firedancer dev path,
  or e2e/system behavior change: `just test-e2e-fd`
- Live `tkmodl` HTTP compatibility, llama.cpp startup, GGUF model wiring, or
  local OpenAI-compatible server behavior change: `just test-system-tk`
  (requires `infra-ensure-llamacpp` first)
- **Windows-specific changes**: `just test-unit-tk-windows-x86` or
  `just test-unit-tk-windows-arm`
- Cross-cutting local runtime validation: `just test-all`
- Broad coverage validation: `just test-cov-all`
- Full repository validation with build, quality, security, and tests:
  `just tests-all`
- **Full handoff validation** (build + quality + security + all tests):
  `just tests-all`

Current placeholder test recipes are intentionally kept in the `justfile` so the
command shape remains stable while Tickoni-specific integration and e2e layers
are still being built:

- `just test-integration-fd`
- `just test-e2e-tk`
- `just test-system-fd`
- `just test-cov-fd`
- `just test-e2e-fd`

Do not remove, rename, or repurpose these placeholders as part of ordinary
focused changes unless the user explicitly asks for that migration. When a
change may affect behavior that is currently covered only by the Firedancer
runtime path, or before broad handoff on risky work, run:

- `just test-e2e-fd`

If you do not run a relevant check, say so explicitly in the handoff.

## Layer Boundaries And Mocking

The test layer is determined by where replacement happens.

**Unit tests** replace direct collaborators at the function, tile helper, or
module boundary. A unit test may use a deterministic allocator, fixed order
pipeline configuration, synthetic input event, fake clock value, direct queue
instance, or in-process supervisor state so the behavior under test stays one
small unit of code. Unit tests should not prove Firedancer process startup,
per-OS process control, real shared-memory workspace behavior, full Make
integration-test targets, or live external tool compatibility.

**Tile-level integration tests** connect 2–3 real tiles and stub the rest.
For example, a tkpoly test runs `tkcase stub → tkpoly → tkaudt stub`: tkcase
generates synthetic input, tkpoly processes it, tkaudt validates the output.
The tested tile's internals are real; adjacent tiles are replaced at their
boundary with stubs that provide deterministic inputs and capture outputs.
These tests do not need the full spine topology — they verify one tile's
logic against its neighbors. This is the default for tests under
`test-unit-tk` and `test-integration-tk` that exercise schema, policy, audit,
replay, and individual tile behavior.

**Integration tests** (non-tile) keep Tickoni internals real and replace whole
outside tools at the harness boundary. Runtime topology, tile wiring, bounded
queue behavior, event normalization, deduplication, policy evaluation, audit
hashing, replay comparison, serialization, and C ABI wrappers should run
through production-like paths. The harness may substitute external systems
with deterministic local fixtures: a temporary filesystem store instead of a
durable deployment store, a localhost HTTP/RPC stub instead of a future
payment processor or model gateway, or a test shared-memory/workspace harness
instead of an operator-managed host setup. This is the same kind of
replacement as using a compatible test engine for an external database: the
outside tool is substituted, but the application path that talks to it
remains real.

**System tests** connect all tiles together per the product spec spine.
`tkings → tknorm → tkdedu → tkcase → tkpoly → tkaudt → tkdisp → tkagnt`
with real Firedancer processes, shared memory, and (where applicable) live
external tools like llama.cpp. These verify startup, command contracts,
runtime wiring, persistence, and local tool compatibility. They do not claim
production scalability, high availability, or managed-service parity: a local
process topology is not a production supervised deployment, and local
normal-page allocation is not an operator-tuned host fleet. Integration and
system tests are the same on Windows, macOS and Linux, x86_64 and ARM64, and
must not carry OS guards or platform skips (see
[`platform-tiers.md`](../knowledge/platform-tiers.md)).

The boundary between tile-level integration and full-system is simple:
tile-level uses stubs for adjacent tiles; system uses real tile processes.
Tile-level tests run under `test-unit-tk` or `test-integration-tk`. System
tests run under `test-system-tk`.

**Qt terminal** is a CMake build tree (`src/tickoni/terminal/`) with no
Firedancer, Zig, or Tickoni runtime dependency. Qt tests are build-and-smoke:
they compile with Clang, run the binary to verify it launches and renders
correctly, and apply clang-format and lint checks in quality gates. The Qt
terminal does not call model/adapter/execution backends, so it does not need
fixture substitution or mock servers.

Firedancer does not map cleanly onto the three-layer application-test split
used by many service repos. Its C tests are mostly:

- unit tests for libraries and individual tiles, often with adjacent tile/link
  behavior mocked or injected directly into the tile under test
- app-level `integration-test` binaries that bring up the Firedancer dev
  runtime path and full local topology pieces

There is not a normal "2 or 3 real tiles only" integration layer for
Firedancer-side work. A tile test such as `test_verify_tile` builds a mock
topology and injects mock inputs into the `verify` tile. A tile test such as
`test_repair_tile` overrides adjacent stem publication/sign behavior so the
repair tile lifecycle can be tested without real tile infrastructure. The
`test_firedancer_dev` integration test is the opposite end of the spectrum: it
initializes Firedancer config/topology and forks the configure, workspace, dev,
and ready command paths.

Tickoni Zig tests, by contrast, have an explicit tile-level integration layer:
2–3 real tiles with stubs for the rest. This sits between Firedancer C unit
tests and Firedancer integration-test binaries.

Practical rule of thumb:

- unit: mock or fix the direct collaborator function, module, tile helper, or
  runtime input
- tile-level integration: connect 2–3 real tiles, stub the rest (e.g.
  `tkcase stub → tkpoly → tkaudt stub`)
- integration: substitute the external tool through the shared harness while
  keeping Tickoni internals real
- system: run all tiles together per the product spec spine with real
  Firedancer processes
- CLI unit/integration: run the `tickoni` binary against fixture data
  (deterministic, cross-platform comparable)

## Harness Unit Tests

`just test-unit-tk` runs:

```bash
ZIG_GLOBAL_CACHE_DIR=.zig-global-cache zig build -Dtest=true -Dfd-lib-dir={{fd_tickoni_lib}} test-unit-tk
```

This is a single command: Zig's `addRunArtifact` compiles all test binaries
and runs them sequentially in one `zig build` invocation. The old two-step
pattern (`zig build test` then `run-tests`) was replaced with the unified
compile+run model that Zig natively supports — matching what Rust (`cargo
test`), Go (`go test`), Python (`pytest`), and most modern ecosystems do.

The `test` step (compile-only) is still available for CI use cases that need
to build test binaries without running them. `test-unit-tk` is the
compile+run entry point that developers use locally.

On Windows and macOS, `just test-unit-tk` delegates to platform-specific
recipes (`test-unit-tk-windows-x86`, `test-unit-tk-macos-arm`, etc.) which
use the same Zig `build.zig` graph. Firedancer library dependencies are
expected to be built separately (`just build-fd-{platform}`) or available
via pre-built CI artifacts.

The boundary for this lane is the directory: every Tickoni-owned test root that
is not under `src/tickoni/test/integration/` or `src/tickoni/test/system/` runs
here. In practice that means the runtime, C ABI, and tile modules' own inline
`test` blocks, all schema modules under `src/tickoni/schema/`, the supervisor
binary, and everything under `src/tickoni/test/fixtures/` and
`src/tickoni/test/mocks/` — fixture-contract tests and mock self-tests run
here, even where they substitute an external system, because that substitution
happens outside `src/tickoni/test/integration/`.

The current Zig test graph is defined in [build.zig](../../build.zig); consult
it for the exact current set of test roots rather than treating any list here
as authoritative.

## Engine Unit Tests

`just test-unit-fd` delegates to platform-qualified recipes. The FD unit-test
lane uses a two-tier recipe pattern:

| Recipe tier | Purpose |
|-------------|---------|
| `build-test-unit-fd-{platform}` | Builds test executables only (via `make unit-test`). Does **not** rebuild Firedancer libraries. |
| `test-unit-fd-{platform}` | Builds test executables, then runs them (via `contrib/test/run_unit_tests.sh`). |

Platform-qualified commands:

- `just test-unit-fd-linux-x86-gcc`
- `just test-unit-fd-linux-x86-clang`
- `just test-unit-fd-linux-arm-gcc`
- `just test-unit-fd-macos-x86`
- `just test-unit-fd-macos-arm`
- `just test-unit-fd-windows-x86`
- `just test-unit-fd-windows-arm`

On Linux, the build recipe computes resource-safe test options via
`dynamic_test_opts.py` (memory-driven `TEST_OPTS` and `LDFLAGS_EXE`), raises
memlock limits, and allocates gigantic pages when possible. It then runs
`make unit-test` with the appropriate compiler (`gcc-12`, `clang-18`, or
`gcc-14`) and the `tickoni_fd` machine profile. The run recipe invokes
`contrib/test/run_unit_tests.sh` with `--page-sz normal` fallback when needed.

On macOS and Windows, the build recipe runs `make unit-test` with the default
compiler and the run recipe uses `--page-sz normal --page-cnt 131072`.

All Firedancer builds use the `tickoni_fd` machine profile, which scopes the
build to only the 5 libraries Tickoni reuses (`fd_tango`, `fd_util`,
`fd_ballet`, `fd_disco`, `fd_waltz`). This excludes Solana validator tiles,
RPC schemas, and unrelated Firedancer source.

For local development without pre-built libraries,
use `just test-unit-fd-{platform}` to build + run in one step, or
`just build-fd-{platform}` first then `just test-unit-fd-{platform}`.

The bare dispatcher `just test-unit-fd` routes to the host platform's GCC recipe.

This is the preferred repo-facing Firedancer unit-test command. Do not invoke
raw compiler commands for Firedancer tests.

## Qt Test

`just test-qt` builds the Qt terminal CMake project and runs the resulting binary
to verify it launches without crash or QML error. On Linux x86 the command is

```bash
cmake -S src/tickoni/terminal -B build/qt --fresh -DCMAKE_BUILD_TYPE=Release && \
cmake --build build/qt --parallel $(nproc) && \
./build/qt/tickoni-terminal --platform offscreen
```

On non-Linux platforms, `just test-qt` delegates to the platform-specific recipe
(e.g. `test-qt-macos-x86`). The Qt test does not require llama.cpp, live tiles,
or the Firedancer/Zig build — it only needs `cmake`, a C++17 compiler, and Qt 6
with the Quick component installed.

The boundary for this lane is the directory: every file under
`src/tickoni/terminal/` (`CMakeLists.txt`, `app/main.cpp`,
`qml/Tickoni/Main.qml`) runs here. Qt tests are build-and-smoke — there are no
unit tests for Qt terminal code yet. The primary verification is compilation
success and a clean launch with `--platform offscreen`.

Qt quality checks (clang-format and lint) run in the quality gate
`_ci-quality.yml` and are documented in [Qt Quality](./ci.md#qt-quality).
Qt security (sanitizer check) runs in the deep security stage
`_ci-security-deep.yml` with `check: sanitize-qt` and is documented in
[Qt Security](./ci.md#qt-security).

## Engine E2E

`just test-e2e-fd` is currently a no-op placeholder (`@true`). CI exercises
Firedancer's `integration-test` target directly through the build stage rather
than this local recipe.

## Integration Layer

`just test-integration-fd` is a placeholder (`@true`). Firedancer does not have
a separate repo-facing intermediate integration layer between tile/unit tests
and full-topology `integration-test` binaries.

`just test-integration-tk` runs the Zig integration lane. On macOS and Windows,
platform-specific recipes exist (`test-integration-tk-macos-x86`, etc.);
Firedancer library dependencies are expected to be built separately
(`just build-fd-{platform}`) or available via pre-built CI artifacts.
The recipe enables debug logging and appends Firedancer and Tickoni structured
Zig messages to `build/logs/<test-id>-<tile-id>-<kind-id>-<pid>.log` for tile
processes, `build/logs/<test-id>-test-<pid>.log` for the test executable, and
`build/logs/<test-id>-wksp-probe-<pid>.log` for the workspace probe. The test ID
is a shortened test name, case index, and stable hash. Files accumulate across
runs. Structured messages also remain on stderr; raw test output and panic
traces remain on stderr only. The runner exits with status 1 on the first
failed case and prints `log prefix: build/logs/<test-id>-` last. Substitute
that ID in `ls build/logs/TEST_ID-*.log` to find every process file for the
case.

A test that opens a tile's log file must name it by the PID the supervisor
recorded at spawn (`ChildRecord.numeric_pid` in `sup.process_state`, read before
`stopProcess` frees it), not by `processDiagnosticPid(h.pid)` called later. On
Windows the child id is a process handle, and reaping a tile closes it: a tile
that exits on its own before teardown (a source tile such as `tkings` that has
drained its feed) is reaped by the next health poll, after which the handle
resolves to PID 0 and the derived path does not exist. POSIX ids are plain PIDs
and stay valid after the reap, so the mistake passes on Linux and macOS and
fails on Windows only when the reap wins the race, which slower CI runners make
likely.

The boundary for this lane is the directory: every test root under
`src/tickoni/test/integration/` runs here, and nothing outside that directory
does. Tickoni internals run through production-like paths (tile wiring,
replay, audit, decision cards, transport wiring); model and adapter backends
are substituted with fixture or local mock-server backends so no network calls
leave the process. Fixture-contract tests and mock-server self-tests live
elsewhere in the test tree and so run under `just test-unit-tk` instead, even
where they substitute external systems the same way integration tests do —
the directory, not the mocking style, decides the lane.

On Linux (glibc), macOS, and Windows, every tile child that a `-Dtest=true`
`tickoni-supervisor` spawns, in this lane and in the system lane, runs under
the SEC-20 post-initialization allocation guard
(`src/app/tickoni/alloc_guard.zig`,
`src/tickoni/test/alloc_guard/tk_alloc_guard.c`). From the end of tile
initialization until the run loop returns, any libc heap call (C, Firedancer
C, C++, libc itself), page mapping (`mmap`/`munmap`/`mremap`, which every Zig
page-backed allocator reaches), or use of the Zig allocator handed to the tile
aborts that tile, and the test that spawned it fails with the tile reported
crashed by the platform's abort status. The guard writes
`tk_alloc_guard: post-init <call>` to the tile's stderr (visible with
`--verbose`). `test_process_alloc_guard.zig` proves each of the three layers
fires.

`just test-integration-all` composes this lane with the current Tickoni
integration wiring so the aggregate command shape stays stable as coverage
grows.

## Explicit System Lane

`just test-system-tk` runs `python contrib/test/orchestrator.py system-test`,
which executes the full end-to-end flow: start llama.cpp server, run
`zig build system-test`, and clean up (server shutdown).

Run `just infra-ensure-llamacpp` first to download the server into
`build/llama.cpp` and the GGUF model into `build/models`.

Test infrastructure is managed by
`contrib/test/orchestrator.py`:

```bash
python3 contrib/test/orchestrator.py llm-server-start   # start server, wait for health
python3 contrib/test/orchestrator.py llm-server-stop    # kill server by PID
python3 contrib/test/orchestrator.py system-test        # full lifecycle: start → zig-test → stop
```

To override default paths:

```bash
export TK_LLAMA_CPP_DIR=~/custom/llama.cpp
export TK_HF_MODEL_DIR=~/custom/models
export TK_HF_MODEL_FILE=my-model.gguf
```

On Windows, `just test-system-tk` delegates to
`just test-system-tk-windows-x86` or `just test-system-tk-windows-arm`, which
build FD libs for the target platform and then call
`contrib/test/orchestrator.py system-test` (full e2e flow, CPU-only).

The boundary for this lane is also the directory: every test root under
`src/tickoni/test/system/` runs here, and nothing outside that directory does.
Not every root in this directory needs the live server itself — a deterministic,
fixture-backed proof can live here too if it belongs conceptually with the
other system-level demo proofs — but all of them run together under this one
lane because of where they live, not because of what each one mocks.

It is intentionally not part of `just test-integration-all` or `just test-all`.
The live model server, downloaded GGUF asset, and localhost HTTP surface make
this a system/smoke compatibility check rather than the default integration
lane.

## Quality And Security Gates

Preferred validation commands in order:

- `just quality-format-check-tk` validates `zig fmt --check` for the
  Tickoni-owned Zig source trees.
- `just quality-format-check-fd` validates trailing whitespace for changed
  non-Tickoni-owned paths, including Firedancer-derived C, docs, and scripts.
- `just quality-format-check-all` runs both formatting lanes.
- If formatting fails, prefer `just quality-format-fix-tk`,
  `just quality-format-fix-fd`, or `just quality-format-fix-all`, then only
  apply targeted manual formatting if automatic fixing still leaves failures.
- `just quality-lint-check-tk` runs Tickoni-owned lint checks.
- `just quality-lint-check-fd` runs Firedancer-derived lint checks and
  `shellcheck` when that tool is installed.
- `just quality-lint-check-all` runs both lint lanes.
- `just quality-yaml-check-all` runs `yamllint` with a relaxed profile
  across the entire repository (all `.yaml`/`.yml` files). The config is in
  `.yamllint`. It excludes `opt/`, `node_modules/`, `.zig-global-cache/`,
  `build/`, `target/`, and `zig-out/`. Initially scoped to `.github/`, it was
  later expanded to the full repo.
- `just quality-spell-check-all` runs `cspell lint --no-progress` across
  the repository. The domain dictionary and ignored paths are configured in
  `.cspell.json`. It checks markdown, yaml, bash, python, and json files while
  excluding compiled/source trees under `src/`, `config/`, `.github/`, and
  build artefact directories.
- `just quality-check-all` runs the main repository quality bundle:
  format-check all lanes, lint-check all lanes, proto-check, yaml-check,
  and spell-check.
- `just security-gitleaks-check-all` scans the current Tickoni and
  Firedancer-owned source scopes for secret leaks.
- `just security-codeql-check-all` runs the configured CodeQL recipe variants.
  Some current variants are no-op placeholders while local setup is blocked or
  not yet wired.
- `just security-seccomp-check-all` runs the configured seccomp recipe variants.
  Current placeholder components are documented in [Security](./security.md).
- `just security-proof-check-all` runs proof-related checks for the lanes that
  currently expose them.
- `just security-sanitize-check-all` runs sanitizer-oriented checks: Firedancer
  unit tests built and run with Clang ASan+UBSan, and the Tickoni C unit tests
  built and run with Clang ASan+UBSan (`zig build -Dtest=true
  -Dfd-asan-lib-dir=build/clang-asan-ubsan/lib test-unit-tk-c-asan`, Linux;
  the C tests are listed once, in `build-lib/lanes/c_unit_tests.zig`, for this
  step and `test-unit-tk`). The Tickoni Zig unit lane is not rerun here: Zig's
  runtime safety checks are already on in the Debug build `test-unit-tk` runs,
  and CI runs the sanitizer stage only after the test stages pass.
- `just security-check-all` runs the full repository security bundle:
  engine, CodeQL, gitleaks, seccomp, proof, and sanitizer checks.
- `just test-unit-tk` runs Tickoni Zig harness unit tests.
- `just test-unit-fd` runs Firedancer-derived C unit tests through the
  repository wrapper that manages huge-page setup and normal-page fallback.
- `just test-unit-all` runs all unit lanes (TK, CLI, infra, FD).
- `just test-integration-all` runs the integration lanes (integration-tk + CLI integration).
- `just test-e2e-fd` is a no-op placeholder locally (see Engine E2E section).
- `just test-e2e-all` runs e2e placeholders.
- `just test-cov-tk` runs Tickoni harness coverage.
- `just test-cov-fd` runs Firedancer-derived C coverage (no-op locally; requires
  LLVM toolchain not installed on host).
- `just test-cov-all` runs both coverage lanes.
- `just test-all` runs the broad test bundle: unit, integration, coverage, system, e2e.
- `just tests-all` runs the full local handoff gate (aggregator-of-aggregators):
  quality, build, tests, and security.

For broad changes, use:

- `just test-all`

For full handoff validation when build, quality, security, and runtime risk are
all in scope, use:

- `just tests-all`

If you skip a relevant gate because it is too expensive, needs unavailable
local tools, or requires host privileges such as huge-page or memlock setup,
call that out explicitly in the handoff.

## Related Docs

- [Development](./development.md)
- [Security](./security.md)
- [Observability](./observability.md)
