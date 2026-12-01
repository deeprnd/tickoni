# Release identity and deployment manifest story — plan

**Status:** implemented on 2026-12-01 (uncommitted on
`story/process-fn-removal` at `09775eaf6`); the macOS and Windows lanes are
still to run. M1–M5 were accepted as recommended on 2026-12-01, when the owner
asked for the plan to be implemented. The Implementation Record at the end
lists what landed, one deviation from the design, and what the work turned
up.
**Blocks:** D5 (environment) of `capability-envelope-story.md`, which takes
the environment from the manifest this story adds.

## Why

Two problems, one fix:

1. **Release identity is not real.** The 2026 decision record
   (`doc/knowledge/version-identity.md`) and the build disagree, and the audit
   header's identity fields are never filled.
2. **The environment has no controlled source.** The capability envelope needs
   it, but no event, request or configuration carries one.

Industry practice ties the two together: one immutable release is promoted
through every environment, and the environment comes from versioned,
change-controlled deployment configuration. Both identities are recorded on
every audit record.

## Owner decisions already made (2026-12-01)

| Question | Decision |
|---|---|
| Where the environment comes from | A versioned deployment manifest, not the build version and not a free-form flag or variable. |
| Should the same inputs produce a different audit chain under a different release or manifest? | Yes. `version`, `release_digest` and `manifest_id` stay covered by the record hash. Platform fields stay excluded (MNT-02). |
| Story order | This story first, then the capability envelope story. |

## Current state

Checked against a build of `story/process-fn-removal` on 2026-12-01
(`tickoni --version` prints `Tickoni 0.1.0-dev`, `Build ID: dev-unknown`,
`Git: unknown`).

| Decision record says | What happens |
|---|---|
| Version from `git describe --tags` | `-Dversion` defaults to the literal `"0.1.0"` (`build-lib/mod/modules.zig`), and the pre-release defaults to `"dev"`, so every build is `0.1.0-dev`. The repo's latest tag is `v0.1.3`, 2,801 commits back. |
| `BUILD_GIT_SHA` from `git rev-parse HEAD` | Hardcoded `"unknown"` |
| `BUILD_ID`, a deterministic hash of the source state | Hardcoded `"dev-unknown"` |
| Strict SemVer 2.0.0 validation | A non-numeric or overflowing component silently becomes `0` (fails open) |
| `AUDIT_SCHEMA_VERSION` from the C header, "single source of truth" | A literal `2` restated in `modules.zig` |
| Audit records carry `version`, `release_digest`, `manifest_id` | Zero on every record tkaudt writes |
| A demo manifest loader and preflight (`src/tickoni/demo/`) | Never built. Its tier fields were retired by platform parity (`platform-tiers.md`). |

## Industry practice this follows

- **Build once, promote the same artifact.** The release that passed staging is
  byte-for-byte the release that runs in production. The binary therefore
  holds no environment, and change-management controls (SOX IT general
  controls) can tie each deployment to one approved release.
- **Release identity from version control.** Use a SemVer 2.0.0 version from a
  release tag, plus the exact source commit. Release builds come only from a
  clean tree at a tag; anything else says it is a development build in its
  version string.
- **Provenance outside the artifact.** A binary cannot embed its own hash. The
  per-platform artifact SHA-256 digests, and the commit they were built from,
  belong in the release's provenance attestation (SLSA). The binary carries
  the commit.
- **Reproducible identity.** No timestamps or host names in identity fields, so
  two builds of the same commit report the same identity.
- **Configuration as code, under change control.** Deployment configuration is
  a versioned file, reviewed like code. The running system records which
  configuration it ran under (by content digest), and refuses to start
  without valid configuration.

## Design

### A. Release identity (build)

| Field | Source | Example |
|---|---|---|
| `version` | The release tag, as SemVer 2.0.0 | `0.1.3` |
| `version` (dev build) | The next patch after the last tag, a `dev.<commits>` pre-release, and the commit as build metadata (M3) | `0.1.4-dev.2801+g09775eaf6` |
| `commit` | `git rev-parse HEAD`, full | `09775eaf6…` (40 hex) |
| `dirty` | Uncommitted changes at build time | dev only: `+g09775eaf6.dirty` |
| `build_kind` | `-Drelease=true` gives `release`; otherwise `dev` | `release` |

Rules (all fail closed, at configure time):

- **Release builds** (`-Drelease=true`) require HEAD to be exactly at a `v*` tag
  and a clean tree. Otherwise the build fails.
- **No `.git` directory** (a source archive): the build requires `-Dversion` and
  `-Dcommit` together, and validates both: strict SemVer, and 40 or 64
  lowercase hex characters. With `.git` present, an override that disagrees
  with git fails the build.
- **Malformed input** fails the build. Nothing defaults to `0`.
- **`AUDIT_SCHEMA_VERSION`** is no longer restated: a unit test asserts that the
  build option equals the C header's constant, and the literal goes.
- **`BUILD_ID`** becomes deterministic: the target triple, the optimize mode and
  the first 12 hex characters of the commit, so it can be logged and printed.
  No timestamp. It is not in the audit header, because it differs by platform.

One source of truth: `build-lib` computes the identity once. It feeds the Zig
`version` module through build options, and the C tiles through one generated
header (`tk_release.h`, written by `b.addConfigHeader`). Nothing restates it.

### B. Deployment manifest (runtime)

A JSON file (M1), loaded once by the supervisor:

```json
{
  "manifest_schema": 1,
  "environment": "staging",
  "release": "09775eaf6…"
}
```

| Field | Rule |
|---|---|
| `manifest_schema` | Integer; only `1` is accepted. |
| `environment` | `"development"`, `"staging"` or `"production"`: the `Environment` enum the capability envelope uses. |
| `release` | The full commit this deployment approves. Required for staging and production (M2); the supervisor refuses to start when it differs from the binary's `commit`. |

Loading (all fail closed, before any workspace or tile exists):

- **Source:** `tickoni-supervisor start-process <run-dir> --manifest <path>` (M4).
  No default path and no environment-variable fallback; missing means refused.
- **Bounded read:** at most 16 KiB.
- **Strict parse:** unknown keys, duplicate keys, wrong types, unknown enum
  values and a missing required key are each refused, and each is named in the
  error.
- **`manifest_id`:** the SHA-256 of the exact file bytes, as 64 lowercase hex
  characters. It exactly fills `AuditHeader.manifest_id[64]`, so the codecs'
  read-to-NUL must accept a full field (a test checks it).
- **Children never read the file.** The environment and `manifest_id` travel
  like the event count: through `TopologySpec` into `RunParams` and the
  `tickoni` member of `fd_topo_tile_t`'s per-kind union, whose size and field
  offsets must not change (`_Static_assert`). Reading the file only once rules
  out a time-of-check/time-of-use gap between processes.

This replaces the demo manifest of the 2026 decision record, which was never
built and whose tier fields platform parity retired.

### C. Audit header

On every record tkaudt writes:

| Field | Value | In the record hash |
|---|---|---|
| `version` | the release `version` | yes |
| `release_digest` | the source `commit` | yes |
| `manifest_id` | the manifest digest | yes |
| `platform_tier` | host platform (MNT-02) | no |
| `isolation_tier` | empty (MNT-02) | no |

`release_digest` holds the source commit, not an artifact digest. Artifacts
differ by platform, and the chain must be identical on every platform for the
same commit and inputs. The release's provenance maps that commit to each
artifact's SHA-256.

Consequences:

- Replaying the same inputs under another release or manifest gives a
  different chain, which is the decision.
- **Test oracles must not track the build.** The Zig investment fixture chain
  (`test/fixtures/investment`) models records with fixed test identity
  constants. Otherwise the committed fixture would change on every commit.
- The integration tests compare tkaudt chains only within one build, never
  against committed hashes. A sweep confirms that before Step 5 lands.

### D. CLI

- **`tickoni --version` and `tickoni-supervisor --version`:** version, full commit,
  build kind, a dirty marker, build id, OS, architecture and compilers. They
  keep the `Key: Value` shape.
- **`tickoni doctor`:** warns on a dev or dirty build, as the decision record's
  "unsupported direct source builds" check intended.
- **`start-process`:** logs the release identity, the environment and the
  manifest digest at start.

## Owner decisions (accepted as recommended, 2026-12-01)

| # | Question | Recommendation |
|---|---|---|
| M1 | Manifest format: JSON, or TOML like the policy examples in `capabilities.md` | JSON. Zig's standard library parses it strictly with no new dependency, and the 2026 record already chose it. |
| M2 | Must staging and production manifests pin the release commit? | Yes, and the supervisor refuses a mismatch. Development may omit it. |
| M3 | Dev version scheme | `<next patch>-dev.<commits since tag>+g<short commit>[.dirty]`. This is valid SemVer, sorts after the last release, and names the commit. |
| M4 | How the manifest path is given | A required `--manifest <path>` on `start-process`; no default location, no variable. |
| M5 | The replay test rewrites the committed `fixture_audit_allowed_2000.jsonl` on every lane run (a known side effect). | Make the test compare only, and add a `just` recipe that regenerates the fixture on purpose. With release identity in the hash, a silent rewrite would hide drift. |

## Implementation steps

Order per `AGENTS.md`: docs, then tests, then code.

### Step 1: Docs → verify: review

- Rewrite `doc/knowledge/version-identity.md` as the current decision record:
  release identity, the dev scheme, the manifest, the audit header rules.
  Mark the demo manifest and the tier sections as superseded.
- Add the manifest to `platform-tiers.md`'s Audit section and to
  `retail-runtime-support.md`.
- Record M1–M5.

### Step 2: Release identity in the build → verify: build-script tests, unit lane

- Tests:
  - SemVer and commit validation: good and bad values, overflow, an empty
    pre-release;
  - the dev-version derivation from `git describe` output;
  - an override that disagrees with git is refused;
  - the schema-version parity check.

  The pure parts go in a `build-lib` helper module with its own tests (wired
  like `test-unit-infra-build`).
- Code: `build-lib/mod/modules.zig` computes the identity; `version.zig` drops
  its defaults; `tk_release.h` is generated.

### Step 3: CLI output → verify: CLI lanes

- Tests: `version.zig` "formatVersionInfo contains all required fields" with the
  new fields; `tickoni_cli` "version output format", "doctor --plain" and
  "doctor --json" (the dev-build warning).
- Code: `version.zig`, `doctor/`, the supervisor's `--version`.

### Step 4: Manifest loader → verify: unit lane

- Tests, in a new `src/tickoni/runtime/manifest.zig`, registered in the unit
  lane (mind `max_test_run_series`):
  - a valid file;
  - each refusal (size, syntax, unknown or duplicate key, wrong type, unknown
    environment, missing key, release pin missing or mismatched);
  - the digest equals a known SHA-256 of the test bytes.
- Code: the loader, the `Environment` enum (shared with the envelope story),
  `--manifest` parsing in `main.zig`, `ProcessConfig.manifest` (required, no
  default; tests pass a fixture manifest).

### Step 5: Into the tiles and the audit header → verify: both lanes

- Tests:
  - `topo_build.zig`: a child rebuilds the same layout, environment and
    manifest id from `TopologySpec`;
  - `test_tile_tkaudt.zig`: every record carries the binary's `version` and
    `commit` and the run's manifest digest; two runs with different manifests
    give different record hashes; the same manifest gives the same hashes;
  - `codec/audit` JSONL and protobuf round-trip with a full 64-character
    `manifest_id`.
- Code: `TopologySpec`, `RunParams`, the `tickoni` union member, and
  `tk_audit_stem.c` filling the three header fields.

### Step 6: Test oracles and the fixture (M5) → verify: both lanes, clean tree after a run

- Code: the Zig investment fixture uses fixed test identity constants; the
  replay test compares and no longer writes; a `just` recipe regenerates the
  fixture.
- Verify: `git status` is unchanged after both lanes.

### Step 7: Close out → verify: quality gate

- Code: the capability envelope plan's D5 points at the manifest's
  `environment`; the "Found while remediating" items of the V2.10.S14 audit
  that this covers are updated.

## Files to touch

| File | Change |
|---|---|
| `doc/knowledge/version-identity.md`, `platform-tiers.md`, `doc/execution/retail-runtime-support.md` | Current decision record; manifest; audit header rules |
| `build-lib/mod/modules.zig` (+ a tested helper module) | Release identity from git, validation, generated `tk_release.h` |
| `src/tickoni/version.zig`, `src/tickoni/doctor/*`, `src/app/tickoni_cli/main.zig`, `src/app/tickoni/main.zig` | Identity output; dev-build warning; `--manifest` |
| `src/tickoni/runtime/manifest.zig` (new) | Strict loader, digest, `Environment` |
| `src/app/tickoni/supervisor.zig`, `src/tickoni/runtime/{topology_spec,topo_build}.zig`, `src/disco/topo/fd_topo.h` | Carry environment and manifest id to tiles |
| `src/tickoni/c_abi/shim/tk_audit_stem.c` | Fill `version`, `release_digest`, `manifest_id` |
| `src/tickoni/test/fixtures/investment/*`, `test_investment_replay.zig`, `just` recipes | Fixed test identity; compare-only fixture test; regeneration recipe |
| Every `ProcessConfig` construction in tests (about 90 sites in 21 files) | Pass a test manifest |

## Verification

- [x] M1–M5 decided and recorded
- [x] `just build-tk`. A `-Drelease=true` build off a tag fails with
  `release identity: ReleaseNotAtTag`. The passing case (a clean checkout at a
  tag) is covered by `test-build-release` only: no tag on this branch builds
  this code.
- [x] `tickoni --version` shows the real version and commit
  (`0.1.4-dev.2801+g09775eaf6.dirty`, `Commit: 09775eaf60eb…`)
- [x] `just test-unit-tk`, `just test-unit-cli`, `just test-integration-cli`
- [x] `just test-integration-tk`: 29 binaries, 183 tests; `git status`
  unchanged afterwards (M5)
- [x] `zig build lint-check-tk`, `just quality-check-all`
- [ ] macOS and Windows lanes: the same commit and inputs give the same chain
  on every platform. Only Linux runs on this host.

## Implementation Record (2026-12-01)

**What landed, by step**

1. **Docs:** `version-identity.md` is rewritten as the current decision record,
   and `platform-tiers.md`, `retail-runtime-support.md` and
   `testing-tickoni.md` follow it.
2. **Release identity in the build:**
   - `build-lib/lib/release.zig` holds `resolve`, strict SemVer,
     `git describe` parsing, the dev scheme, the overrides and the release
     rules; `fromGit` runs git.
   - `modules.zig` computes the identity once and fails the build on any error.
   - `version.zig` has no defaults left.
   - *Tests:* `test-build-release` (8); `test-version` (4), including the
     schema-version parity check.
3. **CLI:**
   - `--version` prints `Build:` and the full `Commit:`; the `Manifest:` line
     is gone.
   - `doctor`'s `source_build` reads the binary's identity.
   - *Tests:* `checks.zig` "source_build passes a release build and warns on a
     dev or dirty build"; `tickoni_cli` "version output format".
4. **Manifest:**
   - `runtime/manifest.zig` (strict, bounded, SHA-256 id).
   - The `Environment` enum, defined once in C (`shim/tk_environment.h`) and
     read through `c_abi.environment`.
   - `start-process --manifest <path>`, and a required
     `ProcessConfig.manifest`: about 90 test sites pass `rt.manifest.testing`.
   - *Tests:* `test-runtime-manifest` (6), `test-cabi-environment` (1), and
     `main.zig` "start-process finds --manifest".
5. **Into the tiles and the header:**
   - `runtime/run_identity.zig` holds the run's environment, version, commit
     and manifest id. `TopologySpec` v7 carries it, `RunParams.identity` is
     required, and `fd_topo_tile_t.tickoni` and `tk_tile_config_t` gain the
     four fields.
   - `tk_tile_configure_tickoni` copies them, and tkaudt writes `version`,
     `release_digest` and `manifest_id` on every record.
   - `tile_main` refuses a spec from another build.
   - *Tests:* `test-run-identity` (5); `topology_spec.zig` "carries the run
     identity … refuses a corrupt environment"; `topo_build.zig` "a child
     rebuilds the same layout from TopologySpec alone" (now with the
     identity); `test_tile_tkaudt.zig` "every record names this release and
     the run's manifest, and the chain depends on both"; `jsonl.zig` "the
     release identity is hashed, and a full 64-character manifest id survives
     JSONL".
6. **Fixtures (M5):**
   - The replay test compares the committed JSONL byte for byte.
   - `rt.test_build.gen_fixtures` (`-Dtk-gen-fixtures=true`, which
     `just gen-audit-fixtures` now passes) is the only way it rewrites it.
   - The Zig investment chain already used fixed (empty) identity values, so
     it needed no change.
7. **Close-out:** the capability envelope plan's D5 reads the environment from
   `tile->tickoni.environment`.

**Deviation from the design**

Section A planned a generated C header (`tk_release.h`) for the C tiles.
Instead, the identity reaches them at run time:

- The supervisor writes the binary's identity (`runtime/release.zig`, from
  the same computed value as `version.zig`) into `TopologySpec`.
- Each child checks the spec against its own identity, then configures its
  tiles from the spec.

This keeps one source of truth without a second build artifact for every way
a shim is compiled (including `lint-check-tk`'s direct `zig cc` calls). It
also adds the release check, which a compiled-in header could not have
done: a child refuses a spec from another build.

**Found while implementing**

- **The schema version was wrong.** `--version` printed `Policy Schema: 2`
  and `Replay Schema: 2` while `audit_schema.h` says `AUDIT_SCHEMA_VERSION 3`:
  `modules.zig` restated the old value. Fixed (3), and now guarded by the
  parity test.
- **`gen-audit-fixtures` did nothing it claimed.** It set an environment
  variable `TK_GEN_FIXTURES=1` that no code read, and the `TK_GEN_FIXTURES`
  build option was never read either: the replay test rewrote the fixture
  unconditionally. Fixed under M5.
- **The binary (protobuf) audit codec does not compile.**
  `codec/audit/protobuf.zig` refers to `AuditHeader.capability_envelope_id_le`,
  which no longer exists, and `std.mem.zeroes` cannot zero `wire.Payload`.
  Nothing references `formatBinary` or `parseBinary`, so the rot was
  invisible until this story's round-trip test called them. The planned
  protobuf round trip is therefore limited to JSONL. Repairing or deleting
  the binary codec is an owner decision; it is not done here.
- **`std.json` accepts a quoted number for an integer field.** The manifest
  loader reads its values as raw JSON and checks the token types itself, so
  `"manifest_schema":"1"` and `"environment":1` are refused.
- **The old source-build check ran in the wrong place.** `doctor`'s
  `checkSourceBuild` ran `git describe` in the current directory, so it
  described the directory, not the binary. It now reads the binary's
  identity.
