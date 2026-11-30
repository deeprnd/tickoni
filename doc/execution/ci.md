# CI

## Command surface

CI performs repository setup, dependency installation, builds, quality checks,
security checks, tests, coverage, conformance export, and resource preparation
only through platform/compiler-qualified `just` recipes. Bare dispatchers remain
available for local convenience, but are not CI interfaces. Composite actions
are thin GitHub orchestration wrappers; their executable steps invoke `just`
recipes rather than scripts, installers, Zig, Make, or package managers.

The benchmark and book workflows were retired and are not part of the retained
CI surface.

This document describes the GitHub Actions CI workflows for Tickoni.

---

## Contents

- [Overview](#overview)
- [Workflow Summary](#workflow-summary)
- [Change Classification](#change-classification)
- [Build](#build)
- [Quality](#quality)
- [Qt Quality](#qt-quality)
- [Security](#security)
- [Qt Security](#qt-security)
- [Tests / Unit](#tests--unit)
- [Tests / Integration](#tests--integration)
- [Tests / System](#tests--system)
- [Tests / Fixture CLI](#tests--fixture-cli)
- [Optional Workflows](#optional-workflows)
- [Zig Toolchain Policy](#zig-toolchain-policy)
- [Centralized Firedancer Lib Machinery](#centralized-firedancer-lib-machinery)

---

## Overview

All fourteen Tickoni CI workflows (`ci.yml` plus ten sub-workflow YAML files) trigger on pull requests targeting `main` and are also dispatchable manually via `workflow_dispatch`. Every workflow uses GitHub-hosted runners only — no self-hosted infrastructure is required.

This CI surface is intentionally **not** a coexist-with-upstream layout. Tickoni replaces the broad upstream Firedancer workflow set with a consolidated S8 pipeline: a single `ci.yml` orchestrator that delegates to ten sub-workflow files (`_ci-build.yml`, `_ci-unit.yml`, `_ci-integration.yml`, `_ci-system.yml`, `_ci-cli.yml`, `_ci-quality.yml`, `_ci-security-secrets.yml`, `_ci-security-deep.yml`, `_ci-coverage.yml`, `_ci-build-artifacts-compare.yml`), plus two standalone workflows (`tests-dev-setup.yml`, `tests-coverage.yml`) and one badge-update workflow (`badge-update.yml`). The consolidation eliminates per-workflow setup duplication and enforces a cascading gate model. macOS support was added alongside this intentional shrink/re-shape of the upstream CI surface.

The retained workflows run only their checked-in triggers; retired benchmark and
book workflows are not part of the CI surface.

### Qt Flow

In addition to the Firedancer/Zig CI surface, Tickoni runs a parallel Qt quality and security lane for the Qt terminal scaffold (`src/tickoni/terminal/`). Qt quality is a matrix job inside `_ci-quality.yml` (currently off by default — `skip: true` — until Qt6 is available on CI runners). Qt security runs as a `sanitize-qt` sub-check in the deep security stage (`_ci-security-deep.yml`), which installs Qt6 via apt and runs Clang ASan/UBSan on the CMake build. The Qt sanitize-qt check runs in parallel with the five deep security sub-checks (sanitize-fd, sanitize-tk, seccomp, proof, engine) and is included in the `ci-required` aggregation gate.

### Dispatch Tree

```mermaid
flowchart TD
    A["ci.yml (orchestrator)"] --> B["plan — change classifier"]
    A --> Q["quality (_ci-quality.yml)"]
    A --> S["security-secrets (_ci-security-secrets.yml)"]
    B --> Q
    B --> S
    Q --> Bld["build (_ci-build.yml)"]
    S --> Bld
    Bld --> BAC["build-artifacts-compare (_ci-build-artifacts-compare.yml)"]
    Bld --> PB["project-build (aggregated)"]
    BAC --> PB
    PB --> U["unit (_ci-unit.yml)"]
    U --> I["integration (_ci-integration.yml)"]
    U --> Sys["system (_ci-system.yml)"]
    U --> FC["fixture-cli (_ci-cli.yml)"]
    U --> Cov["coverage (_ci-coverage.yml)"]
    I --> FT["project-tests (aggregated)"]
    Sys --> FT
    FC --> FT
    FT --> SD["security-deep (5 parallel)"]
    SD --> SD1["_ci-security-deep.yml check=sanitize-fd"]
    SD --> SD1b["_ci-security-deep.yml check=sanitize-tk"]
    SD --> SD2["_ci-security-deep.yml check=seccomp"]
    SD --> SD3["_ci-security-deep.yml check=proof"]
    SD --> SD4["_ci-security-deep.yml check=engine"]
    SD --> SD5["_ci-security-deep.yml check=sanitize-qt"]
    SD1 --> PS["project-security (aggregated)"]
    SD2 --> PS
    SD3 --> PS
    SD4 --> PS
    SD5 --> PS
    PS --> R["ci-required (aggregator)"]
    Q --> R
    S --> R
    PB --> R
    FT --> R
```

---

## Workflow Summary

| Workflow                  | Runner(s)                           | Jobs                                                         | Timeout |
| ------------------------- | ----------------------------------- | ------------------------------------------------------------ | ------- |
| `ci.yml`                  | `ubuntu-24.04`, `ubuntu-24.04-arm`, `windows-2025-vs2026`, `windows-11-vs2026-arm`, `ubuntu-latest` | Orchestrator + ~20 jobs (plan, quality, security-secrets, build, build-artifacts-compare, unit, integration, system, fixture-cli, coverage, project-tests, security-deep×5, project-security, ci-required) | 20–60 m |
| `_ci-build.yml`           | `ubuntu-24.04`, `ubuntu-24.04-arm`, `windows-2025-vs2026`, `windows-11-vs2026-arm` | Engine Build (GCC, Clang, ARM, Windows x86, Windows ARM) + Harness Build | 20–45 m |
| `_ci-unit.yml`            | `ubuntu-24.04`                      | Harness Unit Tests                                           | 20 m    |
| `_ci-integration.yml`     | `ubuntu-24.04`                      | Harness Integration Tests                                    | 20 m    |
| `_ci-system.yml`          | `ubuntu-latest`                     | LLM System Tests                                             | 60–90 m |
| `_ci-cli.yml`             | `ubuntu-24.04`, `windows-2025-vs2026`, `windows-11-vs2026-arm` | Deterministic Fixture CLI Conformance                          | 20 m    |
| `_ci-quality.yml`         | `ubuntu-24.04`                      | Format Check, Lint Check, Proto Check, YAML Check, Spell Check | 20–30 m |
| `_ci-security-secrets.yml`| `ubuntu-24.04`                      | Gitleaks                                                     | 20–30 m |
| `_ci-security-deep.yml`   | `ubuntu-24.04`                      | Sanitizers, SecComp, Proof, Engine, sanitize-qt                | 20–45 m |
| `_ci-coverage.yml`        | `ubuntu-24.04`                      | Coverage collection (kcov, coverage report)                   | 20–45 m |
| `_ci-build-artifacts-compare.yml` | `ubuntu-24.04`           | Cross-platform build artifact comparison                     | 20 m    |
| `tests-dev-setup.yml`     | `ubuntu-24.04`                      | Full dev lifecycle validation (setup → build → test)         | 45–60 m |
| `tests-coverage.yml`      | `ubuntu-24.04`                      | Standalone coverage lifecycle (weekly + manual)               | 20–45 m |

---

## Change Classification

The orchestrator `ci.yml` uses a `plan` job that classifies PR changes via the
`plan-ci` composite action (`.github/actions/plan-ci`). The plan step emits
boolean outputs (`core`, `docs`, `book`, `benchmark`) that gate downstream job
invocations. When `core` is `false` (docs-only PR), only the `plan` job runs
and the `ci-required` gate validates that all other jobs were skipped as
expected. Manual `workflow_dispatch` runs bypass change classification and
proceed unconditionally.

Path filtering is applied at the orchestrator level — sub-workflows are only
invoked via `workflow_call` when the `plan` job determines relevant files changed.

---

## Planned Windows Lanes

The Windows build CI contract is defined in the `win-support` finding plans.

Planned first-pass native Windows jobs:

| Workflow | Job | Runner | Entrypoint |
| --- | --- | --- | --- |
| `_ci-build.yml` | `Engine Build / Windows 2025` | `windows-2025-vs2026` | `just build-fd-windows-x86` |
| `_ci-build.yml` | `Engine Build / Windows 11 ARM` | `windows-11-vs2026-arm` | `just build-fd-windows-arm` |
| `_ci-build.yml` | `Harness Build / Windows 2025` | `windows-2025-vs2026` | `just build-tk-windows-x86` |
| `_ci-build.yml` | `Harness Build / Windows 11 ARM` | `windows-11-vs2026-arm` | `just build-tk-windows-arm` |

These are native Windows runner lanes only. WSL, container, or VM fallback lanes are not the official support path. As a product platform, Windows is on par with Linux and macOS, including replay and the full tile runtime (see [`platform-tiers.md`](../knowledge/platform-tiers.md)). The sanitizer and Firedancer seccomp checks are Linux CI tooling over upstream code, not Tickoni product features; Linux-only product features are postponed to a future server-only version.

---

## Zig Toolchain Policy

Tickoni now uses one repo-owned Zig entry point depending on context:

```

CI uses `contrib/setup/helpers/install-zig.py`, which downloads an official prebuilt Zig release archive for the host platform and installs it into a persistent prefix. This is the only Zig installation path for both CI and local developer machines.

Policy rules:

1. Do not use `mlugg/setup-zig`, `winget install zig`, or other third-party Zig installers in Tickoni CI.
2. All GitHub-hosted OS families (Windows, macOS, Linux) must call the same repo-owned CI installer script: `contrib/setup/helpers/install-zig.py`.
3. The upstream source of truth is the official Zig documentation and the official Zig download index.
4. Windows ARM must use the official GNU Zig release archive, not a Winget-managed Zig package.

Local developer machines use `contrib/setup/helpers/install-zig.py` (same as CI), not `install-zig-bootstrap.py` which was removed.

CI usage is centralized in the `just setup-*` recipes (e.g. `just setup-linux-x86-gcc`), which invoke `contrib/setup/orchestrator.py` for tool installation. The orchestrator reads `contrib/setup/tool-versions.json` to resolve the full dependency graph and installs tools via the appropriate platform-native method.

---

## Centralized Firedancer Lib Machinery

All Firedancer build recipes, CI workflows, quality checks, and security checks draw their source-dir and library definitions from two coordinated files:

```
contrib/build/build-config.json   # lib names, source sets, excludes, platform compilers
contrib/build/orchestrator.py     # build logic (replaces fd-build-lib.sh + fd-build-windows.sh)
```

`build-config.json` defines:

| Key | Description |
|-----|-------------|
| `source_sets.libs` | Core source dirs (`src/tango`, `src/util`, `src/ballet`, `src/disco`, `src/waltz`, `src/third_party/cjson`, `src/third_party/s2n-bignum`, `src/third_party/picohttpparser`, `src/third_party/zstd`) |
| `source_sets.test` | Core plus test-only deps (`picohttpparser`, `blst`, `lz4`, `zstd`, `nanopb`) |
| `source_sets.cov` | Full set for coverage collection |
| `libs.core` | Base lib list (`libfd_tango.a` … `libfd_waltz.a`, `libfd_zstd.a`) |
| `libs.test` | Extra libs for tests (`libfd_blst.a`, `libfd_zstd.a`, `libfd_lz4.a`) |
| `excludes` | `grep -vE` pattern for non-linked subdirs (`disco/quic/|disco/gui/|ballet/zksdk/|ballet/zstd/|waltz/quic/`) |
| `platforms` | Per-platform compiler mappings (gcc/clang versions per OS + arch) |

The Python orchestrator (`contrib/build/orchestrator.py`) reads `build-config.json` and provides:

- `build-fd` — unified Firedancer lib builder accepting `BUILDDIR`, `CC`, `TARGETS`, `SRCS` args
- `build-tk` — Tickoni Zig supervisor builder
- `build` — default entry point for both

**To add a new lib dependency**, edit `contrib/build/build-config.json` (add the source dir to `source_sets.libs` or `source_sets.test` and its `.a` name to `libs.core` or `libs.test`). All justfile recipes, CI workflows, and `contrib/build/orchestrator.py` pick up the change automatically.

---

## Build

The S8 consolidated pipeline delegates engine and harness builds to a single workflow:

**File:** `_ci-build.yml` (called by `ci.yml`)

### Engine Build

Compiles the Firedancer engine (scoped to the 5 harness libraries). Five parallel build jobs run on Linux x86, Linux ARM, macOS x86, macOS ARM, and Windows x86/ARM:

| Job                      | Runner             | Compiler        | Command              |
| ------------------------ | ------------------ | --------------- | -------------------- |
| Engine Build / GCC       | `ubuntu-24.04`     | GCC 12          | `just build-fd-linux-x86-gcc`  |
| Engine Build / Clang     | `ubuntu-24.04`     | Clang 18        | `just build-fd-linux-x86-clang`|
| Engine Build / ARM       | `ubuntu-24.04-arm` | GCC 14          | `just build-fd-linux-arm-gcc`  |
| Engine Build / macOS x86   | `macos-15`         | Clang           | `just build-fd-macos-x86`  |
| Engine Build / macOS ARM   | `macos-15-arm`     | Clang           | `just build-fd-macos-arm`  |
| Engine Build / Windows x86 | `windows-2025-vs2026` | Clang        | `just build-fd-windows-x86` |
| Engine Build / Windows ARM | `windows-11-vs2026-arm` | Clang     | `just build-fd-windows-arm` |

The engine builds use the `tickoni_fd` machine profile, which scopes the Firedancer build to only the 5 libraries Tickoni reuses (`fd_tango`, `fd_util`, `fd_ballet`, `fd_disco`, `fd_waltz`). This replaces the previous full-tree build and significantly reduces compile time.

The ARM job uses the `ubuntu-24.04-arm` GitHub-hosted runner to catch architecture-specific issues without a self-hosted machine.

### Harness Build

Compiles the Tickoni Zig harness (`just build-tk-linux-x86` or platform-specific variant). Runs on `ubuntu-24.04`, `windows-2025-vs2026`, and `windows-11-vs2026-arm`.

The Windows build CI contract is documented in the branch history and CI workflows.

---

## Quality

**File:** `_ci-quality.yml` (called by `ci.yml`)

Static quality checks run as a matrix so they report independently and do not fail-fast:

| Job           | Command                        | What it checks                              |
| ------------- | ------------------------------ | ------------------------------------------- |
| Format Check  | `just quality-format-check-all`| `zig fmt`, C formatting, whitespace rules   |
| Lint Check    | `just quality-lint-check-all`  | include guards, shellcheck, pre-commit hooks|
| Proto Check   | `just quality-proto-check-all` | Proto regeneration + `buf lint` + drift check |
| YAML Check    | `just quality-yaml-check-linux` | YAML lint across repo (`yamllint`, relaxed profile) |
| Spell Check   | `just quality-spell-check-linux` | Cross-file spell check (`cspell`, domain dictionary in `.cspell.json`) |

Each job runs on `ubuntu-24.04` and is wrapped in a matrix so that one failure does not block the others. The `plan` job output gates quality runs — when `core` is `false`, quality jobs are skipped.

The Proto Check matrix entry installs `buf` via the GitHub Actions cache, then runs `just quality-proto-check-all` which:
1. Regenerates protobuf from JSON schemas via `gen_events.py --skip-check`
2. Runs `buf lint src/disco/events/schema`
3. Checks for uncommitted generated files (fails if `src/disco/events/generated/` or `events.proto` is dirty)

---

## Qt Quality

**File:** `_ci-quality.yml` (called by `ci.yml`)

Qt quality checks run as a matrix job alongside the Firedancer/Zig quality checks. The Qt quality gate validates clang-format compliance and lint rules for the Qt terminal source tree under `src/tickoni/terminal/`.

| Job | Command | What it checks |
| --- | --- | --- |
| Qt Quality Check | `just quality-format-check-qt && just quality-lint-check-qt` | `clang-format` check, Qt C++ lint (style, include guards) |

The Qt quality job runs on `ubuntu-24.04` and is currently **off by default** (`skip: true`). The Qt terminal CMakeLists.txt requires Qt 6 (`find_package(Qt6 REQUIRED COMPONENTS Quick)`). To enable the Qt quality job, remove the `skip: true` flag from the Qt Quality Check matrix entry in `_ci-quality.yml` and ensure Qt6 packages are installed in the `setup-quality-linux-x86` recipe.

**justfile commands:**
- `quality-format-check-qt` — runs `clang-format --dry-run --Werror` on all `.cpp` and `.qml` files under `src/tickoni/terminal/`
- `quality-lint-check-qt` — checks Qt C++ source for style rules and include guards
- `quality-format-fix-qt` — runs `clang-format -i` on the same files

---

## Qt Security

**File:** `_ci-security-deep.yml` (called by `ci.yml`)

Qt security runs as a separate deep security sub-check alongside the five Firedancer/Zig deep checks (sanitize-fd, sanitize-tk, seccomp, proof, engine). The `sanitize-qt` check installs Qt6 via apt and runs Clang ASan/UBSan on the CMake build.

| Job | Compiler | Command | What it checks |
| --- | --- | --- | --- |
| sanitize-qt | Clang | `just security-sanitize-check-qt` | Clang ASan/UBSan on Qt terminal C++ source |
| gitleaks-check-qt | — | `just security-gitleaks-check-qt` | Secret scanning on Qt terminal source tree |
| seccomp-check-qt | — | N/A | N/A — Qt not in financial event path |
| proof-check-qt | — | N/A | N/A — no CBMC for Qt |
| codeql-check-qt | — | N/A | N/A — no CodeQL for Qt |

The `sanitize-qt` check runs in `_ci-security-deep.yml` with `check: sanitize-qt`. It installs Qt6 via apt, then runs `just setup-qt-linux-x86` followed by `just security-sanitize-check-qt`, which builds the CMake project with Clang sanitizer flags and runs the resulting binary against fixture data.

The Qt deep security check is included in the `ci-required` aggregation gate in `ci.yml` alongside the other four deep checks.

---

## Security

Security checks are split across two sub-workflows for independent timeout and isolation:

**File:** `_ci-security-secrets.yml` (called by `ci.yml`)

| Job        | Compiler | Command                           | What it checks                          |
| ---------- | -------- | --------------------------------- | --------------------------------------- |
| Gitleaks   | GCC      | `just security-gitleaks-check-all`| Secret scanning via gitleaks            |

**File:** `_ci-security-deep.yml` (called by `ci.yml`)

| Job        | Compiler | Command                           | What it checks                          |
| ---------- | -------- | --------------------------------- | --------------------------------------- |
| sanitize-fd | Clang 18 | `just security-sanitize-check-fd` | Firedancer unit tests built and run with ASan/UBSan |
| sanitize-tk | GCC + Zig, Clang 18 | `just security-sanitize-check-tk` | Tickoni Zig unit tests in ReleaseSafe; Tickoni C unit tests built and run with ASan/UBSan |
| SecComp    | GCC      | `just security-seccomp-check-fd`  | Seccomp policy generation + drift check |

`ci.yml` calls `_ci-security-deep.yml` once per check (`check: sanitize-fd`, `sanitize-tk`, `sanitize-qt`, `seccomp`, `proof`, `engine`), and `project-security` requires every one of them. The workflow rejects any other `check` value, so a renamed or mistyped check fails instead of matching no step and passing. The sanitize jobs install Clang 18 with its sanitizer runtime (`libclang-rt-18-dev`) through `just setup-build-linux-x86-gcc`.

---

## Tests / Unit

**File:** `_ci-unit.yml` (called by `ci.yml`)

Covers the Tickoni Zig harness unit tests and Firedancer-derived C unit tests.
Path filter is scoped to Tickoni sources so these jobs do not re-run on pure
Firedancer C changes.

### Tickoni unit tests: unified compile+run

The TK unit-test lane now uses Zig's native `addRunArtifact` — a single
`just test-unit-tk-linux-x86` call compiles all test binaries and runs them
sequentially. This replaces the old two-step pattern (`zig build test` then
`zig build run-tests` via a bash runner). It matches the pattern used by
Rust (`cargo test`), Go (`go test`), and most modern ecosystems: one
command, one mental model.

The compile-only `zig build test` step is preserved for CI cases that need
to build test binaries without executing them.

### Firedancer unit tests: two-tier pattern (unchanged)

FD unit-test recipes follow a two-tier pattern:

| Tier | Recipe | Purpose |
|------|--------|---------|
| Build | `build-test-unit-fd-{platform}` | Compiles test executables only via `make unit-test`. |
| Run | `test-unit-fd-{platform}` | Builds test executables, then runs them. |

CI matrix entries use the base recipe via the `fd-test-recipe` field, which
executes both build and run in a single step.

### CI matrix

The workflow runs a matrix of platform/compiler combinations:

| Job | Runner | FD recipe | TK recipe |
| --- | --- | --- | --- |
| Linux x86_64 (GCC) | `ubuntu-24.04` | `test-unit-fd-linux-x86-gcc` | `test-unit-tk-linux-x86` |
| Linux x86_64 (Clang) | `ubuntu-24.04` | `test-unit-fd-linux-x86-clang` | `test-unit-tk-linux-x86` |
| Linux ARM | `ubuntu-24.04-arm` | `test-unit-fd-linux-arm-gcc` | `test-unit-tk-linux-arm` |
| macOS 15 (x86_64) | `macos-15-intel` | `test-unit-fd-macos-x86` | `test-unit-tk-macos-x86` |
| macOS 15 (ARM) | `macos-15` | `test-unit-fd-macos-arm` | `test-unit-tk-macos-arm` |
| macOS 26 (x86_64) | `macos-26-intel` | `test-unit-fd-macos-x86` | `test-unit-tk-macos-x86` |
| macOS 26 (ARM) | `macos-26` | `test-unit-fd-macos-arm` | `test-unit-tk-macos-arm` |
| Windows x86_64 | `windows-2025-vs2026` | `test-unit-fd-windows-x86` | `test-unit-tk-windows-x86` |
| Windows ARM | `windows-11-vs2026-arm` | `test-unit-fd-windows-arm` | `test-unit-tk-windows-arm` |

### Workflow steps

1. Checkout source and install `just` and Zig.
2. Download build artifacts from the Build stage.
3. Install pytest via `just test-setup-install-{platform}`.
4. Run Python unit tests via `just test-setup-run-{platform}`.
5. Configure hugepages and memory limits (Linux only).
6. Run Firedancer unit tests via `just ${{ matrix.fd-test-recipe }}` (builds test executables, then runs them via two-tier pattern).
7. Run Tickoni unit tests via `just ${{ matrix.test-recipe }}` (single `zig build test-unit-tk` invocation compiles + runs all tests).

| Job | Command | Output artifact |
| --- | --- | --- |
| Harness Unit Tests | `just test-unit-tk-linux-x86` | — |
| Engine Unit Tests | `just test-unit-fd-linux-x86-gcc` (per matrix entry) | — |

---

## Tests / Integration

**File:** `_ci-integration.yml` (called by `ci.yml`)

Covers the Tickoni integration test lane.

| Job                       | Command                    | Output artifact                               |
| ------------------------- | -------------------------- | --------------------------------------------- |
| Harness Integration Tests | `just test-integration-tk-linux-x86` | —                                             |

---

## Tests / System

**File:** `_ci-system.yml` (called by `ci.yml`)

Contains long-running system tests that require additional infrastructure or model assets.

| Job              | Runner          | Command              | Timeout | Status                     |
| ---------------- | --------------- | -------------------- | ------- | -------------------------- |
| LLM System Tests | `ubuntu-latest` | see steps below      | 90 m    | Active                     |

**LLM System Tests** — runs the explicit system live-model lane against a real local `llama.cpp` server. Steps in order:

1. Install `cmake`, `libopenblas-dev`, `libopenblas64-dev` via apt.
2. `just infra-ensure-llamacpp` — resolves `llama.cpp` from `TK_LLAMA_CPP_DIR` when set, otherwise defaults to `~/work/models/llama.cpp`. Downloads the pre-built binary archive from `https://github.com/ggml-org/llama.cpp/releases` for the current platform, verifies SHA256 checksum, extracts to the install directory, and verifies the server binary is present. OpenBLAS must be installed on the system as a separate dependency.
3. `just test-system-tk` — runs the full end-to-end flow: start server, run `zig build system-test`, stop server (`just infra-ensure-llamacpp` calls `contrib/setup/orchestrator.py llm-server` for setup, and `contrib/test/orchestrator.py` for server lifecycle).

The llama.cpp path and model path can be overridden with `TK_LLAMA_CPP_DIR`,
`TK_HF_MODEL_DIR`, and `TK_HF_MODEL_FILE` environment variables.

---

## Tests / Fixture CLI

**File:** `_ci-cli.yml` (called by `ci.yml`)

Deterministic fixture-backed CLI conformance suite — fixture-backed, no llama.cpp required. Runs on Linux, macOS, and Windows to produce cross-platform conformance artifacts.

---

## LLM System Tests: Secrets

The LLM System Tests job uses `HF_TOKEN` to authenticate with Hugging Face when downloading the model. Public models (e.g. unsloth repos) do not strictly require a token, but setting one avoids rate-limiting and allows access to gated models.

To configure it: **GitHub → Repository → Settings → Secrets and variables → Actions → New repository secret**, name `HF_TOKEN`, value: a Hugging Face access token with at least read scope.

The job passes the secret as `env: HF_TOKEN: ${{ secrets.HF_TOKEN }}`. If the secret is absent the `hf` CLI falls back to unauthenticated access; the job will still pass for public models but may hit rate limits on busy runners.

---

## Optional Workflows

There are no optional benchmark or book workflows in the retained CI surface.

## Deleted Upstream Workflows

The following upstream Firedancer workflows were removed from Tickoni intentionally. This is not a temporary compatibility hack and it does not preserve the upstream Firedancer workflow shape unchanged: Tickoni's CI model explicitly replaces or drops upstream jobs that are duplicated by the Tickoni-owned workflow set below, depend on Firedancer validator infrastructure, or require self-hosted/GCS/CodeQL-specific environments that Tickoni does not carry in its default PR surface.

| Deleted file | Reason |
|-------------|--------|
| `on_pull_request.yml`, `on_main_push.yml`, `on_nightly.yml` | Orchestration-only; replaced by ci.yml model |
| `tests.yml` | Reusable template; replaced by _ci-unit.yml + _ci-integration.yml |
| `backtest.yml`, `builds.yml` | FD-specific; replaced by _ci-build.yml |
| `coverage_report.yml`, `coverage_test_vectors.yml` | FD GCS coverage infrastructure |
| `trailing_whitespace.yml` | Duplicated in _ci-quality.yml |
| `proto_check.yml` | Proto check is a matrix job in _ci-quality.yml |
| `check_seccomp.yml` | SecComp check is a matrix job in _ci-security-deep.yml |
| `doxygen.yml` | Requires GCloud + rocky9 self-hosted runner |
| `codeql.yml` | Requires CodeQL runner group |
| `cbmc.yml` | Requires self-hosted X64 + CBMC toolchain |
| `test_firedancer_localnet.yml`, `test_firedancer_testnet.yml` | FD validator infra (512G runners, AGAVE, GCS) |

The following retained workflow files were added as Tickoni-specific additions:

| Retained file | Purpose |
|-------------|--------|
| `badge-update.yml` | Update CI badges on main merge |
| `tests-coverage.yml` | Full coverage lifecycle (dev-setup + coverage) |
| `_ci-build-artifacts-compare.yml` | Cross-platform build artifact comparison |
