# Plan: Remove All `phase0` References

Milestone 2 closed Phase 0. V2.10 is the last epic on this branch. No references to "this is ok to do nothing/stub, cause it's phase 0" should remain.

**50 references across 46 files.** 1 file is upstream (`src/flamenco/`) — skip it.

## Scope: 45 files to touch

---

### A. Code (6 files)

| File | Count | Change |
|---|---|---|
| `src/app/tickoni/tile_registry.zig` | 1 | `phase0` → `baseline` (comment) |
| `src/app/tickoni/tile_registry_test.zig` | 20 | `phase0_tile_cnt` → `baseline_tile_cnt`; test names: "Phase 0 tiles" → "baseline tiles", "Phase 0 chain" → "baseline chain" |
| `src/tickoni/runtime/topo_build.zig` | 2 | comments + test name: `phase0` → `baseline` |
| `src/tickoni/runtime/topology_spec.zig` | 1 | test name: `phase0` → `baseline` |
| `src/tickoni/test/integration/test_process_pipeline.zig` | 1 | comment: `Phase 0 pipeline` → `baseline pipeline` |
| `build-lib/lanes/cov.zig` | 1 | comment: clarify "formerly Phase 0" → "formerly runtime baseline" |

### B. Documentation (17 files)

| File | Count | Change |
|---|---|---|
| `doc/knowledge/architecture.md` | 10+ | "Phase 0 Runtime Spike" → "V1.0 Baseline Runtime"; "Phase 0 pipeline/links/tiles" → "V1.0"; audit record `reason: phase0_non_mutating_runtime_event` → remove (not a valid reason for current code); "Phase 0 replay" → "baseline replay"; example names `phase0-payment-001` → `baseline-payment-001` |
| `doc/knowledge/auth-tiles.md` | 5 | "Phase 0: No Keyswitches" section → "Baseline: No Keyswitches"; remove "Phase 0" column from comparison table (or rename to "Current") |
| `doc/knowledge/tile-orchestration.md` | 2 | "Phase 0 tiles" → "baseline tiles"; "Phase 0 tiles that need no runtime" → "baseline tiles" |
| `doc/knowledge/tile-topology.md` | 1 | comment: "Phase 0 payment topology" → "V1.0 payment topology" |
| `doc/knowledge/workspace-management.md` | 5 | code example label; "Phase 0 uses 3 workspaces" → "V1.0 uses 3"; table cell; "Phase 0 supervisor" → "V1.0 supervisor" |
| `doc/execution/development.md` | 4 | "Phase 0 Tickoni topology" → "V1.0 Tickoni topology"; "Phase 0 payment pipeline" → "V1.0 payment pipeline" |
| `doc/execution/security.md` | 2 | "Phase 0" → "V1.0 baseline" |
| `doc/execution/quality.md` | 1 | "Phase 0 metric" → "V1.0 metric" |
| `doc/execution/contribution/tickoni.md` | 1 | "Phase 0" → "V1.0" |
| `doc/execution/plans/v3.19.md` | 22 | **Title**: "TKNI Phase 0 — UX Plan" → "Terminal Investment UX Plan"; all 21 inline refs to "Phase 0" (this is a UX plan, not runtime Phase 0) |
| `doc/execution/sample-supervisor-config.toml` | 3 | comments: "Phase 0 tiles" → "baseline tiles"; "Phase 0 default" → "baseline default"; "Phase 0 tile's process-mode" → "baseline tile's process-mode" |
| `doc/strategy/README.md` | 1 | "Phase 0 financial event spike" → "V1.0 financial event spike" |
| `doc/strategy/roadmap/epics/v0.0.md` | 1 | Story description: "static Phase 0 topology" → "static baseline topology" |
| `doc/strategy/roadmap/epics/v1.11.md` | 2 | "Phase 0 payment pipeline" → "baseline payment pipeline" (x2) |
| `doc/strategy/roadmap/epics/v4.32.md` | 1 | "(phase 0: file-based" → "(V1.0: file-based" |
| `doc/strategy/templates/story-template.md` | 1 | "Phase 0 snapshot pattern" → "baseline snapshot pattern" |

### C. Audit Stories (18 files)

These are historical audit records. The references are likely in the `reason: phase0_non_mutating_runtime_event` field or similar audit narrative. Update:
- `phase0_non_mutating_runtime_event` → remove entirely (not a valid reason for any current code)
- Any "Phase 0" narrative → "baseline" or "V1.0"

### D. Upstream (skip)

| File | Reason |
|---|---|
| `src/flamenco/stakes/fd_new_votes.c` | Upstream Firedancer code, voting phase references, not Tickoni |

---

## Execution Order

1. **Code first** (6 files) — rename `phase0_tile_cnt`, update test names, update comments.
2. **Key docs** (architecture.md, auth-tiles.md, workspace-management.md) — remove the "stub for Phase 0" escape hatch.
3. **Supporting docs** (tile-orchestration, tile-topology, development, security, quality, contribution) — rename references.
4. **V3.19 UX plan** — rename title and all references (this is a UX document, not runtime Phase 0).
5. **Strategy/roadmap epics** (v0.0, v1.11, v4.32, README, story-template) — rename references.
6. **Audit stories** (18 files) — remove `phase0_non_mutating_runtime_event` reason codes.
7. **Config sample** (sample-supervisor-config.toml) — rename comments.

Total: ~50 changes across 45 files.
