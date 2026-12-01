# Development

This document covers local setup, repo-facing commands, and the main Tickoni
development workflow.

All developer tooling entrypoints live in the `justfile`. Do not add Tickoni
developer tooling targets to `config/everything.mk` or upstream Firedancer
Makefiles.

## Prerequisites

Core requirements:

- Windows, macOS or Linux, on x86_64 or ARM64. Tickoni is on par on all of
  them (see [`platform-tiers.md`](../knowledge/platform-tiers.md)); on Windows,
  Windows 10 2004+ (x86_64) or Windows 11 (ARM64). Upstream Firedancer C unit
  tests (`test-unit-fd`) run on Linux x86 only.
- `just` (install manually — it is the sole documented manual prerequisite)
- Python 3
- clang or MSVC for Windows builds (MinGW-w64 for MSYS2)

Install platform-specific tooling with one command:

```bash
just setup-all
```

On Linux, this installs both GCC and Clang by default; pass `gcc` or `clang`
to install only one compiler. On macOS and Windows it installs the platform's
canonical compiler toolchain. On Linux it also installs Zig, make, gitleaks,
actionlint, yamllint, and shellcheck; all platforms install pre-commit, buf,
and their Firedancer system dependencies.
After `just setup-all` the
rest of the `justfile` works without any further configuration.

Use `just setup-zig-force` to reinstall the configured Zig version. It checks
dependencies normally and forces only Zig, even when Zig is already on PATH.
The underlying `--skip-idempotency` flag applies to tools in explicitly
requested categories; dependencies keep their normal installation checks.
On Windows, forced setup replaces an existing portable Zig distribution in
place so existing terminals keep working with their current PATH. Setup verifies
the version of the compiler resolved through PATH before reporting success.

Useful local tools for full gates:

- `codeql`
- Clang for sanitizer builds
- CBMC/proof tooling used by Firedancer proof checks

Firedancer only supports x86-64 Linux. Other targets are not valid for the
Firedancer runtime because the code relies on x86-64 memory-ordering
assumptions.

### Windows Build Notes

The Tickoni-owned Zig runtime builds on Windows with the following conventions:

- Target: `--target x86_64-pc-windows-msvc` (MSVC) or
  `--target x86_64-pc-windows-gnu` (MinGW-w64)
- CRT compat header: `src/tickoni/util/fd_windows_compat.h` provides
  `stricmp`, `strnicmp`, `strdup`, `snprintf`, `vsnprintf` shim functions
  for MSVC environments
- Build scope: the same tile set, shared-memory topology and full tile runtime
  as on Linux and macOS; only portable Firedancer substrate is linked on every
  platform, and Linux-only substrate (seccomp, Landlock) is not used anywhere
- CI: Windows lanes run on `windows-2025` and `windows-11-arm` runners;
  demo conformance verifies deterministic fixture outputs match the other
  platforms
- Tick counter width: Windows is LLP64, so `long` is 32-bit and
  `fd_tickcount()` (`(long)rdtsc`) is a counter that wraps every ~1.4 s on
  x86. Tick arithmetic must use `fd_tick_t` (64-bit on every target; plain
  `long` on Linux/macOS) and `fd_tickcount_wide()`, both in
  `src/util/fd_util_base.h`; `fd_stem.c` does. Otherwise `now + reload` /
  `next - now` overflow, Debug-mode UBSan panics the stem tile
  (`tkaudt`, `metric`), and it exits with code 3. No sanitizer or
  `-fwrapv` flags are used to paper over this.
- Workspace lookup by address: `fd_shmem_join_query_by_addr` returns `ENOENT`
  on Windows, so `fd_wksp_containing()` always returns NULL there. Tile C code
  must resolve a link's workspace through the topology
  (`fd_topo_obj_wksp_base`, see `stk_derive_wksp` in
  `src/tickoni/c_abi/shim/stem_helpers.h`) instead; otherwise `tkaudt`
  rejects every fragment and its `audited` counter stays 0.

CI expectations:

- qualified `just build-tk-windows-*` recipes run the Windows build with MSVC
  and MinGW-w64 toolchains
- Demo conformance output is compared across all platforms; no platform is the
  reference
- No large-page or huge-page infrastructure on any platform — workspaces use
  normal pages everywhere, including the shared-memory topology

## Install

Install the repository-managed Git hooks:

```bash
git config core.hooksPath .githooks
chmod +x .githooks/commit-msg
```

This configures `core.hooksPath` to `.githooks` so the tracked `commit-msg`
hook silently strips `Co-Authored-By` trailers containing
`noreply@anthropic.com` (e.g. Claude Sonnet 5, Claude Opus, etc.) before a
commit is created. Human co-authors and non-anthropic AI trailers are left
unchanged.

## Build

Tickoni-owned Zig supervisor:

```bash
just build-tk
```

Firedancer C binary:

```bash
just build-fd
```

Firedancer dev validator:

```bash
just build-fd-dev
```

Combined default build:

```bash
just build-all
```

`build-all` badge-wraps `just build-tk && just build-fd` through
`contrib/tool/readme/run-badged-command.py`.

Qt terminal:

```bash
just setup-qt-linux-x86   # install Qt 6 first
just build-qt             # compile the Qt terminal
```

Before building the Qt terminal, install Qt 6 via the setup recipe for your
platform (`setup-qt-linux-x86`, `setup-qt-macos-arm`, etc.). The installer
needs credentials for unattended CI runs — see `.env.example` for the local
template, and set `QT_USERNAME` + `QT_TOKEN` as repository secrets for CI.

## Run

Print the configured Tickoni topology:

```bash
zig build run -- status
```

Run the synthetic-order event spine as isolated OS processes under a
reviewed deployment manifest:

```bash
zig build run -- start-process <run-dir> --manifest <path>
```

Run environment checks:

```bash
zig build run -- doctor
```

The supervisor currently supports:

- `status` — print topology tile names
- `start-process <run-dir> --manifest <path>` — run `eventSpineProcess()` as isolated OS processes over Tango shared memory; the ingress link needs an external producer
- `doctor` — run environment checks
- `--version` — print version information

## DevOps And Runtime Notes

Active Tickoni runtime:

- The active Tickoni workspace is `src/app/tickoni/` and `src/tickoni/`.
- `tickoni-supervisor` is the active Zig supervisor runtime for current
  Tickoni-owned work.
- Current local runtime entrypoints are `zig build run -- status`, `zig build run -- start-process`, and `zig build run -- doctor`.
- `zig build run-cli` runs the separate Tickoni CLI tool (`src/app/tickoni_cli/`).
- There is no active Tickoni Docker Compose runtime in this repository. The
  checked-in container files under `contrib/containers/` are development or
  packaging support, not the source of truth for local orchestration.

Repository command policy:

- Use `justfile` recipes as the repo-facing command surface.
- Do not add Tickoni developer tooling targets to upstream Firedancer
  Makefiles.
- Keep GitHub Actions commands aligned with the active `justfile` recipes.
- Avoid running broad aggregate recipes by default. Prefer the narrowest direct
  validation needed for the change, such as `just test-unit-tk` or
  `zig build test`, and leave `just test-all`, `just tests-all`,
  `just quality-check-all`, and `just security-check-all` to the developer
  unless they explicitly ask for full gates.

### CLI Tooling Guidance

- For new or refactored repository CLI tools, keep the public command surface
  in the `justfile` unless the tool is an actual runtime binary such as
  `tickoni-supervisor`.
- For Tickoni runtime commands, prefer explicit Zig CLI handling in
  `src/app/tickoni/` with clear `--help` or usage output and fail-closed input
  validation. Separate CLI utilities live in `src/app/tickoni_cli/` and are
  built via `zig build run-cli` or `just build-cli`.
- Keep CLI command names explicit about intent and aligned with existing
  `justfile` recipes, especially the `build-*`, `test-*`, `quality-*`, and
  `security-*` naming families.
- Extend existing `justfile` recipe conventions instead of introducing
  parallel naming patterns. If renaming a recipe, preserve a compatibility
  alias when practical.
- Keep shell scripts scoped to one explicit operation or selector. Compose
  multi-step workflows in named `justfile` recipes so the command surface
  remains visible, overridable, and easy to audit.
- Do not hide broad aggregate operations behind a single shell-script selector
  such as `all` when the repository can express the sequence through named
  `justfile` recipes.
- Use concise human-facing terminal output, while keeping structured diagnostic
  output machine-parseable where tools or CI need to consume it.
- Validate required CLI inputs and environment preconditions up front, then
  fail fast with clear actionable error messages.

Configuration and runtime environment:

- Tickoni does not currently have a checked-in runtime `.env.example` template.
- If a new required runtime environment variable is added, production code must
  fail closed when it is missing or malformed.
- When adding a required runtime environment variable, update all of the
  following in the same change when they exist:
  - the owning Zig config or startup code,
  - the relevant `.env.example` template,
  - checked-in local `.env.*` files used for repo-local runtime or E2E flows,
  - affected READMEs and docs,
  - affected GitHub Actions workflow or action environment,
  - affected test harness config layers.

CI and retained Firedancer workflows:

CI automation lives in GitHub Actions under `.github/workflows`. Tickoni-owned
workflows target the active Zig harness and `justfile` recipes. Upstream
Firedancer workflows are retained but skipped via `vars.SKIP_FIREDANCER_CI`.
See [CI](./ci.md) for workflow details and contributor constraints.

Infrastructure safety:

- Repository-managed infrastructure should be treated as high-risk.
- Do not add new cloud mutation flows without explicit user guidance.
- Any script or `just` recipe that can create, update, replace, delete,
  destroy, or otherwise mutate cloud resources must default to dry-run
  behavior.
- Use the reverse opt-in flag `IS_NOT_DRY_RUN=true` for infrastructure changes
  that actually mutate remote resources. Leaving the flag unset, empty, or set
  to any other value must remain dry run.
- When practical, provide separate dry-run and commit command paths, and make
  the committing path visibly set `IS_NOT_DRY_RUN=true`.

Useful current commands:

- `just build-tk` builds the Tickoni Zig supervisor.
- `just build-fd` builds the Firedancer C binary.
- `just test-unit-tk` runs Tickoni Zig unit tests.
- `just quality-format-check-tk` checks Tickoni Zig formatting.
- `just quality-format-fix-tk` formats Tickoni Zig source.
- `just quality-lint-check-tk` runs Tickoni-owned lint checks.
- `just security-gitleaks-check-tk` scans Tickoni-owned source for secrets.
- `just security-sanitize-check-tk` runs the Tickoni sanitizer check path.

## Test

Main test entrypoints:

- `just test-unit-tk`
- `just test-unit-fd`
- `just test-unit-all`
- `just test-integration-all`
- `just test-e2e-all`
- `just test-all`
- `just tests-all`

For the detailed test command matrix, see
[Tickoni Testing](../execution/testing-tickoni.md). The existing
[Testing Tickoni](../testing.md) page remains the Firedancer-style testing guide
and has not been merged with the justfile-oriented guide.

## Quality

Formatting:

- `just quality-format-check-fd`
- `just quality-format-fix-fd`
- `just quality-format-check-tk`
- `just quality-format-fix-tk`
- `just quality-format-check-all`
- `just quality-format-fix-all`

Lint:

- `just quality-lint-check-fd`
- `just quality-lint-check-tk`
- `just quality-lint-check-all`

YAML lint:

- `just quality-yaml-check-linux` — `yamllint` with relaxed profile across
  the repo (`.yamllint` config)

Spell check:

- `just quality-spell-check-linux` — `cspell` with domain dictionary
  (`.cspell.json`)

Aggregate:

- `just quality-check-all`

The Firedancer-side quality script scopes checks to changed, tracked, cached,
and untracked files outside `src/app/tickoni` and `src/tickoni`. The Tickoni
format path runs `zig fmt` on the Zig-owned source trees.

## Security

Security entrypoints:

- `just security-gitleaks-check-all`
- `just security-codeql-check-all`
- `just security-seccomp-check-all`
- `just security-proof-check-all`
- `just security-sanitize-check-all`
- `just security-check-all`

For scanner details and current no-op recipes, see [Security](./security.md).

## Memory And Huge Pages

Firedancer-side unit tests prefer gigantic pages. The helper recipes are:

- `just mem-init`
- `just mem-query`
- `just mem-reset`
- `just mem-fini`
- `just mem-alloc`
- `just mem-alloc-auto`
- `just mem-free`

`just test-unit-fd` also attempts to free previous gigantic pages, allocate an
automatic amount based on system RAM, raise the current shell's memlock limit,
and fall back to `TEST_OPTS="--page-sz normal"` when gigantic pages are not
available.

## Project Layout

Tickoni-owned areas:

- `build.zig`: Zig build graph
- `justfile`: repo-facing developer commands
- `src/app/tickoni/`: supervisor CLI and startup
- `src/tickoni/runtime/`: topology and tile runtime abstractions
- `src/tickoni/tiles/`: Tickoni tile logic, including the synthetic order fixture used by `eventSpineProcess()`
- `src/tickoni/c_abi/`: narrow C ABI declarations for selected runtime primitives
- `src/tickoni/codec/`: Tickoni-owned codec bindings and C codec implementations
- `src/app/tickoni_cli/`: separate Tickoni CLI utility
- `src/tickoni/test/fixtures/`: test fixtures and fixture data
- `doc/knowledge`: Tickoni architecture
- `doc/execution`: Build, security, testing, and observability
- `doc/strategy`: Product and roadmap docs

Firedancer-derived areas (compiled via `tickoni_fd` scope):

- `src/disco/`: metrics, diagnostics, verification, event handling
- `src/tango/`, `src/util/`, `src/ballet/`, `src/waltz/`: runtime substrate

Avoid Frankendancer-specific paths such as `fdctl`, `fddev`, and `discoh`
unless a task explicitly requires shared legacy behavior.

## Generated Code

After changing `src/disco/metrics/metrics.xml`, run:

```bash
make -C src/disco/metrics metrics
```

After changing `src/flamenco/features/feature_map.json`, run:

```bash
cd src/flamenco/features && make generate
```

After changing protosol proto definitions, run:

```bash
make -C src/flamenco/runtime/tests protobufs
```

Generated outputs are checked into the repository.

## Related Docs

- [Build](./build.md)
- [Build System](../build-system.md)
- [Architecture](../knowledge/architecture.md)
- [CI](./ci.md)
- [Security](./security.md)
- [Observability](./observability.md)

## Badge Automation

The README displays four dynamic badges (build, unit tests, security, harness coverage) that update automatically after every PR merge to main. The badge update mechanism consists of:

1. **Aggregated CI jobs** in `ci.yml` (`project-build`, `project-tests`, `project-security`, `coverage`) that produce single check-runs per concern for badge resolution.
2. **`badge-update.yml`** — a `workflow_run` trigger that fires after ci.yml completes, runs `badge_updater.py` to walk parent commits on main, resolve CI statuses, and rewrite README badges.
3. **`badge_updater.py`** — implements a parent-commit walk: starts at the merge SHA, queries GitHub's check-runs API for each parent, and finds the first SHA where all aggregated jobs report `success`. If none found within 50 parents, all badges show `unknown/lightgrey`.
4. **`tests-coverage.yml`** — standalone workflow that runs coverage on a schedule (weekly) or on demand. Produces `build/coverage/tk/coverage-summary.json` for the cov-tk percentage badge.

No `push` triggers exist in badge-update.yml, eliminating infinite commit loop risk. The badge-update commit never re-triggers the workflow.

`refresh-badges.py` (`contrib/tool/readme/refresh-badges.py`) is for **local experimentation only**. It updates badge markers in README.md (or any target document passed via `--doc`). The script's default target is README.md.
