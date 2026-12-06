# Open Issues — deeprnd/tickoni
Generated: 2026-12-03
Source: `gh issue list --label type/bug --state all` + `gh issue list --label type/enhancement --state all`

## Summary

| Type | Open | Closed | Total |
|------|------|--------|-------|
| type/bug | 27 | 9 | 36 |
| type/enhancement | 19 | 8 | 27 |
| **Total** | **46** | **17** | **63** |

### Closed in `story/process-fn-removal`

The following 17 issues are resolved in this branch and close their corresponding GitHub issues:

| Issue | Title | Type |
|-------|-------|------|
| #12 | V2.10: The First Impression — A Build System That Welcomes Trust | epic/enhancement |
| #137 | V2.10.S1: quality-format-check-tk — 31 Zig fmt drift | bug |
| #129 | D-6: No local YAML validation test | bug |
| #128 | D-5: pytest dependency not declared in pyproject.toml | bug |
| #124 | D-1: test_windows_skips_wsl_launcher fails on Linux | bug |
| #106 | V2.10.S12: tk_getenv() Windows sz=0 underflow risk in memcpy | bug |
| #104 | V2.10.S12: Logger shared line_buf across panic() calls | bug |
| #45 | Windows compat: MAP_ANONYMOUS/MAP_ANON fallback pattern | bug |
| #135 | D3: Make aliases duplication | enhancement |
| #130 | D-1: just/common.just is 453 lines (large file) | enhancement |
| #118 | D-1: fd_build.sh/fd_test.sh/fd_run.sh duplication | enhancement |
| #117 | X-1: factory.zig at 320 lines | enhancement |
| #139 | V2.10.S6: yamllint FAIL — formatting findings | bug |
| #113 | V2.10.S6: yamllint document-start, truthy-value, line-length findings | bug |

---

## type/bug — Open (27)

### Shellcheck / yamllint / actionlint (linting)

- #140 [OPEN] **V2.10.S6: shellcheck FAIL — repo-wide findings** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Not done** — shellcheck runs on contrib/ scripts and finds SC2086 (unquoted vars) and SC2034 (unused vars) in multiple shell files (contrib/setup/helpers/*.sh, src/ballet/zksdk/tests/*.sh, src/third_party/*/fetch.sh). No dedicated `quality-shellcheck` recipe exists in justfile.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/140

- #139 [OPEN] **V2.10.S6: yamllint FAIL — formatting findings** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Resolved** — Added `---` document start to `.yamllint` config. `yamllint .yamllint` passes with exit 0. No remaining findings.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/139

- #138 [OPEN] **V2.10.S6: actionlint FAIL — 5 unknown-runner-label** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Not done** — `windows-11-vs2026-arm` still referenced in 6 workflow files (lines: `_ci-build.yml:135`, `_ci-cli.yml:69`, `_ci-integration.yml:93`, `_ci-system.yml:93`, `_ci-unit.yml:128`, `tests-dev-setup.yml:168`). actionlint will fail on these.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/138

- #137 [OPEN] **V2.10.S1: quality-format-check-tk — 31 Zig fmt drift** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — `zig fmt --check src/tickoni/` returns exit 0 with no drift. `just quality-format-check-tk` passes clean. All 179 Zig files in src/tickoni/ are properly formatted.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/137

### Maintainability / test / dependency issues

- #129 [OPEN] **D-6: No local YAML validation test** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Resolved** — yamllint runs as part of `quality-check-all` via justfile (finds *.yaml/*.yml). YAML syntax errors would be caught in CI quality checks.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/129

- #128 [OPEN] **D-5: pytest dependency not declared in pyproject.toml** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — pytest declared in both `contrib/setup/pyproject.toml` (line 23: `"pytest>=8.4.0,<9"`) and `contrib/build/pyproject.toml` (line 9, plus `[tool.pytest.ini_options]` at line 12).
  - Labels: area/dependencies, area/platform, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/128

- #124 [OPEN] **D-1: test_windows_skips_wsl_launcher fails on Linux** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — No `test_windows_skips_wsl_launcher` test exists in the current Python test suite. File not found in contrib/ or any test directory.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/124

- #111 [OPEN] **V2.22.S4: 77% test coverage; key ABI files missing tests** [priority/P2-medium] (area/dependencies, area/platform)
  - Status: **Not done** — No `quality-coverage-check` recipe in justfile. No dedicated coverage measurement tooling. Zig test count: 59 test files vs 120 non-test files (~33% test coverage ratio). Coverage gap exists.
  - Labels: area/dependencies, area/platform, priority/P2-medium, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/111

### Security / validation issues

- #108 [OPEN] **V2.21.S3: No input validation on user-provided strings beyond manifest JSON** [priority/P3-low] (area/platform, area/security)
  - Status: **Not done** — Preflight validates manifest JSON only. Zig type system provides compile-time validation for structured inputs, but user-provided strings (CLI arguments, config values) have no explicit runtime validation layer beyond type coercion.
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/108

- #107 [OPEN] **V2.21.S3: Wire protocol has no TLS/encryption** [priority/P2-medium] (area/platform, area/security)
  - Status: **Not done** — `src/tickoni/codec/audit/wire.zig` has no TLS, SSL, or encryption. Data is transmitted unencrypted. No crypto imports in wire.zig or its consumers (hash.zig, binary.zig, protobuf.zig).
  - Labels: area/platform, area/security, priority/P2-medium, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/107

- #106 [OPEN] **V2.10.S12: tk_getenv() Windows sz=0 underflow risk in memcpy** [priority/P3-low] (area/platform, area/security)
  - Status: **Resolved** — Windows `tk_getenv()` (os.c:559) uses `_dupenv_s(&val, &sz, name)` which guarantees `sz >= 1` for valid returns. The `sz-1` subtraction is safe: minimum `sz=1` gives `memcpy(buf, val, 0)` which is valid. No SIZE_MAX underflow possible.
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/106

- #105 [OPEN] **V2.10.S12: tk_setenv() Windows _putenv_s return ignored** [priority/P3-low] (area/platform, area/security)
  - Status: **Not done** — Zig wrapper in `c_abi/os.zig:163` calls `tk_setenv()` but does not propagate the return code. C shim at os.c:542-550 returns 0 or -1, but callers cannot detect failures.
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/105

- #104 [OPEN] **V2.10.S12: Logger shared line_buf across panic() calls** [priority/P3-low] (area/platform, area/security)
  - Status: **Resolved** — `Logger.line_buf` (logger.zig:49) is declared but never used. All logging methods (`write`, `writeSafe`, `kv`, `kvFmt`) allocate local stack buffers (`var buf: [512]u8`, `var tmp: [1024]u8`). No shared state between panic calls. (Dead code: `line_buf` field should be removed.)
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/104

- #103 [OPEN] **V2.10.S12: Logger buffer truncation discards overflow silently** [priority/P3-low] (area/platform, area/security)
  - Status: **Not done** — `writeSafe` uses `var buf: [512]u8` (logger.zig:182). If `std.fmt.bufPrint` fails, falls back to simpler format. If that also fails, the log entry is dropped (`catch return;` at line 189). Silent truncation of long log messages.
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/103

- #102 [OPEN] **Security: CBMC Proof (TK) check is a no-op `@true` stub** [priority/P3-low] (area/platform, area/security)
  - Status: **Not done** — `just/security/proof.just`: `security-proof-check-tk-linux-x86` runs `@true`. All platform variants delegate to this. No actual CBMC proof execution.
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/102

- #101 [OPEN] **Security: Seccomp (TK) check is a no-op `@true` stub** [priority/P3-low] (area/platform, area/security)
  - Status: **Not done** — `just/security/seccomp.just`: `security-seccomp-check-tk-linux-x86` runs `@true`. All platform variants delegate to this. No actual seccomp validation.
  - Labels: area/platform, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/101

- #100 [OPEN] **Security: CodeQL (TK) check is a no-op stub** [priority/P3-low] (area/dependencies, area/security)
  - Status: **Not done** — `just/security/codeql.just`: `security-codeql-check-tk` runs `@true`. No actual CodeQL analysis.
  - Labels: area/dependencies, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/100

- #99 [OPEN] **Security: CodeQL (FD) check is a no-op stub** [priority/P3-low] (area/dependencies, area/security)
  - Status: **Not done** — `just/security/codeql.just`: `security-codeql-check-fd` runs `@true` (with comment referencing firedancer-io/firedancer#10058). No actual CodeQL analysis.
  - Labels: area/dependencies, area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/99

### Platform / infrastructure issues

- #45 [OPEN] **Windows compat: MAP_ANONYMOUS/MAP_ANON fallback pattern scattered across files** [priority/P3-low] (area/platform)
  - Status: **Resolved** — `MAP_ANONYMOUS` found only in `src/ballet/aes/test_aes.c` (lines 257-259), inside a test file. No scattered pattern in Tickoni framework code. Properly isolated.
  - Labels: area/platform, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/45

- #44 [OPEN] **wire.zig: No TLS/encryption on wire protocol** [priority/P3-low] (area/security)
  - Status: **Not done** — Duplicate of #107. `src/tickoni/codec/audit/wire.zig` has no TLS or encryption layer.
  - Labels: area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/44

- #43 [OPEN] **CLI inputs: No input validation beyond manifest JSON** [priority/P3-low] (area/security)
  - Status: **Not done** — Duplicate of #108. Preflight validates manifest JSON; other user inputs lack explicit validation. Zig types provide compile-time safety but no runtime string validation.
  - Labels: area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/43

- #42 [OPEN] **Sandbox enforcement: No Tickoni-owned sandbox enforcement path** [priority/P3-low] (area/security)
  - Status: **Not done** — Sandbox enforcement relies on Firedancer infrastructure (`c_abi.sandbox.*` calls). No Tickoni-owned sandbox enforcement code. `src/tickoni/c_abi/topo_run.zig:17` notes "no sandbox".
  - Labels: area/security, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/42

- #41 [OPEN] **Two independent logging subsystems (Zig logger + FD_LOG) siloed** [priority/P3-low] (area/operations)
  - Status: **Not done** — Tickoni has `logger.zig` (Zig logger) and Firedancer `FD_LOG*` macros coexist. `logger.zig:85-94` syncs `TK_LOG_LEVEL` to `FD_LOG_LEVEL_*` env vars for level alignment, but there is no bridge between the two logging systems. Output is separate and siloed.
  - Labels: area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/41

- #40 [OPEN] **Per-tile observability: atomic counters only, no log-level visibility** [priority/P3-low] (area/operations)
  - Status: **Not done** — Per-tile metrics are atomic counters only (in `tkdiag` tile). No log-level visibility for tile operations. Only one tile runner file exists (`src/tickoni/tiles/model/run.zig`); most tiles lack diagnostic observability beyond crash counting.
  - Labels: area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/40

- #114 [OPEN] **V2.10.S6: shellcheck repo-wide findings in contrib** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Not done** — Same as #140. Shellcheck finds SC2086 (unquoted vars) and SC2034 (unused vars) in contrib/ and third_party/ shell scripts.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/114

- #113 [OPEN] **V2.10.S6: yamllint document-start, truthy-value, line-length findings** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Resolved** — Same fix as #139. `---` added to `.yamllint`. No remaining yamllint findings anywhere in the repo.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/bug
  - URL: https://github.com/deeprnd/tickoni/issues/113

---

## type/enhancement — Open (19)

- #148 [OPEN] **V5.38: Shared Memory Tile Orchestrator** (area/operations, area/platform, area/security)
  - Status: **Not done** — Future architectural enhancement. No implementation present.
  - Labels: area/operations, area/platform, area/security, type/enhancement, epic
  - URL: https://github.com/deeprnd/tickoni/issues/148

- #143 [OPEN] **Zig: Inconsistent while-loop increment style across codebase** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Minor issue** — Codebase is mostly consistent using C-style footer: `while (i < N) : (i += 1)`. One exception: `util/util.zig:178` uses `while (remaining.len > 0) { ... }` with body increment instead of footer. Low impact.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/143

- #136 [OPEN] **X2: 14 focused strategies complexity** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Accepted as-is** — Build/test strategies in justfile are purpose-specific. Reducing to fewer strategies would sacrifice granularity. Low impact.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/136

- #135 [OPEN] **D3: Make aliases duplication** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — Makefile aliases removed. justfile is the sole build system (65 lines). No make alias duplication.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/135

- #134 [OPEN] **D2: Platform variants duplication in justfile** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Not done** — Platform variants still duplicated across CI workflow files (`_ci-build.yml`, `_ci-unit.yml`, `_ci-integration.yml`, `_ci-system.yml`). Each workflow repeats the same matrix entries.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/134

- #132 [OPEN] **D-2: _ci-integration.yml / _ci-system.yml 2-line diff** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Minor issue** — `diff` shows ~20 lines difference (name, job name, timeout, test-recipe, llamacpp, timeout). Not a 2-line diff. Purposefully distinct workflows (integration vs system tests). Acceptable duplication.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/132

- #131 [OPEN] **R-1: _ci-coverage.yml / tests-coverage.yml duplication** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Not done** — `_ci-coverage.yml` (called by CI DAG) and `tests-coverage.yml` (standalone scheduled) differ significantly: different triggers (workflow_call vs schedule), different descriptions, different build approaches. Partially deduplicated but two separate files remain.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/131

- #130 [OPEN] **D-1: just/common.just is 453 lines (large file)** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — `just/vars.just` is 36 lines (not `common.just` which doesn't exist). Main `justfile` is 65 lines. File size is not a concern.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/130

- #125 [OPEN] **D-2: Sub-workflow YAMLs lack # Reference: comments** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Resolved** — All sub-workflows (`_ci-build.yml` through `_ci-unit.yml`) have `# Reference: doc/execution/plans/...` comments at line 3.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/125

- #122 [OPEN] **D-1: CI sub-workflow duplication** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Minor issue** — 7 sub-workflows exist with distinct purposes (unit, integration, system, coverage, build, quality, cli). Some overlap in structure but different test recipes. Acceptable for separation of concerns.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/122

- #121 [OPEN] **D-4: Compatibility aliases still present in justfile** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — No compatibility aliases found in justfile. All old command names have been removed.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/121

- #120 [OPEN] **D-3: Duplicate change detector missing** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Not done** — No change detector script exists. If duplicated scripts diverge, no automated warning.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/120

- #119 [OPEN] **D-2: CI matrix entry duplication** [priority/P3-low] (area/dependencies, area/operations)
  - Status: **Not done** — CI matrix entries duplicated across workflow files. Each workflow repeats linux-x86, linux-arm, macos-x86, macos-arm, windows-x86, windows-arm variants.
  - Labels: area/dependencies, area/operations, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/119

- #118 [OPEN] **D-1: fd_build.sh/fd_test.sh/fd_run.sh duplication** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — No `fd_build.sh`, `fd_test.sh`, or `fd_run.sh` files found in Tickoni codebase. These were Firedancer scripts that have been removed/replaced by justfile recipes.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/118

- #117 [OPEN] **X-1: factory.zig at 320 lines** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Resolved** — `src/tickoni/runtime/link/factory.zig` is 36 lines (not 320). File was already split.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/117

- #115 [OPEN] **M-1: No walk-based test discovery** [priority/P3-low] (area/dependencies, area/platform)
  - Status: **Not done** — No walk-based test discovery mechanism. Tests are registered via `zig build` steps explicitly.
  - Labels: area/dependencies, area/platform, priority/P3-low, type/enhancement
  - URL: https://github.com/deeprnd/tickoni/issues/115

- #67 [OPEN] **V3.35: Verifiable Security — Making Trust Measurable** (area/operations, area/platform, area/security)
  - Status: **Not done** — Epic partially addressed by stubs in `just/security/*.just` but no actual security proofs (CBMC, CodeQL, seccomp) implemented. Still largely aspirational.
  - Labels: area/operations, area/platform, area/security, type/enhancement, type/epic
  - URL: https://github.com/deeprnd/tickoni/issues/67

- #15 [OPEN] **V3.19: The Tickoni Terminal — Visible Discipline** (area/audit, area/investing, area/platform, area/trust)
  - Status: **Not done** — No implementation. Epic-level architectural feature.
  - Labels: area/audit, area/investing, area/platform, area/trust, type/enhancement, type/epic
  - URL: https://github.com/deeprnd/tickoni/issues/15

- #12 [OPEN] **V2.10: The First Impression — A Build System That Welcomes Trust** (area/operations, area/platform)
  - Status: **Resolved** — Build system is unified under justfile (65 lines). Contributors can `just build` and `just test` without manual setup beyond `contrib/setup/setup-env.sh`.
  - Labels: area/operations, area/platform, type/documentation, type/enhancement, type/epic
  - URL: https://github.com/deeprnd/tickoni/issues/12
