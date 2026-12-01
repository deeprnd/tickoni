# Plan: Retire Obsolete Stage Language And Reassess Deferred Controls

**Status (2026-12-01): Complete for this cleanup and reassessment plan.** The
Tickoni-owned terminology inventory is closed, and each former stage-based
exception has a current requirement, verification boundary, and disposition
below. This status does not close the separately owned capability, telemetry,
replay, security-tooling, or terminal stories, or certify a release gate.

## Goal

M2 closed the initial runtime phase, and V2.10 is the last epic closing on this
branch. Current Tickoni documentation and code must describe the supported
runtime without using an old stage as a reason to accept a stub, no-op,
partial policy, or weaker control. A wording cleanup alone does not close a
functional gap.

The requested end state is no obsolete stage label in Tickoni-owned source,
build files, configuration, or documentation. This plan and its filename are
part of that end state. The similarly spelled voting-iterator phase in
`src/flamenco/stakes/fd_new_votes.c` is unrelated upstream code and is out of
scope.

## Inventory And Boundaries

A case-insensitive repository search before this revision found 205 matching
lines in 47 visible files: 46 Tickoni-owned files, including this plan, and
the one upstream file above. These are matching lines, not a count of distinct
references. Re-run the search before editing; do not rely on these snapshot
counts as a completion check.

| Group | Files | Review required |
| --- | --- | --- |
| Code and build (6) | `build-lib/lanes/cov.zig`; `src/app/tickoni/tile_registry.zig`, `tile_registry_test.zig`; `src/tickoni/runtime/topo_build.zig`, `topology_spec.zig`; `src/tickoni/test/integration/test_process_pipeline.zig` | Rename a test-only count symbol and descriptions to the actual registry/topology role. Do not change entry order, link shape, or assertions to make a label disappear. |
| Current architecture and operations (12) | `doc/knowledge/architecture.md`, `auth-tiles.md`, `tile-orchestration.md`, `tile-topology.md`, `workspace-management.md`; `doc/execution/development.md`, `security.md`, `testing-tickoni.md`, `quality.md`, `contribution/tickoni.md`, `sample-supervisor-config.toml`; `doc/strategy/README.md` | Compare every current-behavior statement with code and its owning requirement. Replace stage qualifiers with precise topology or capability descriptions only after checking the claim. |
| Other plans (2) | This plan; `doc/execution/plans/v3.19.md` | Preserve each plan's intended scope. Review terminal UX deferrals against their own story criteria; do not conflate an old UX stage with the runtime milestone. |
| Roadmap and templates (7) | `doc/strategy/roadmap/epics/v0.0.md`, `v1.11.md`, `v4.32.md`; `doc/strategy/roadmap/backlog/proposals/build-tooling-consolidation.md`, `mac-win-runtime-support.md`, `youtube-research-monitor.md`; `doc/strategy/templates/story-template.md` | Preserve historical chronology. Reassess any still-open deferral against current milestones. Avoid relabeling historical work as a different epic. |
| Story audits (19) | Matching files under `doc/execution/audits/stories/`: V2.10 S2, S3, S4, S6–S15; V2.21 S7; V2.22 S4, S6, S7 | Preserve original evidence and scope. Where an old stage reduced severity or justified a gap, add a dated superseding disposition based on current requirements. Do not silently turn a historical PASS into current proof. |

Search terms include the compact spelling and variants with a space or
hyphen. The inventory above is complete for the initial scan, but the final
scan must catch newly introduced matches too. The upstream exclusion is by
path and meaning, not a blanket exception for Tickoni code.

## Findings That Need More Than A Rename

1. **Policy scope:** `doc/knowledge/architecture.md` says the earlier stage
   only needed selected policy outcomes. Compare the current `tkpoly`
   implementation with [capabilities.md](../../strategy/capabilities.md)
   and M2 acceptance. If a required outcome is absent, give it an owning
   story and a test. Replace the architecture example's old stage-based
   `reason` value with a valid, action-specific reason; retain the reason
   field and do not invent a runtime reason code.
2. **Runtime credentials:** `doc/knowledge/auth-tiles.md` links the lack of
   keyswitches to the old stage. Decide credential and rotation requirements
   per tile. The absence of Solana validator keyswitches may be correct;
   enabling them everywhere would also be an unsupported architecture change.
3. **Portable isolation:** `doc/execution/sample-supervisor-config.toml`
   describes disabled seccomp/Landlock as a stage default. Check
   [platform-tiers.md](../../knowledge/platform-tiers.md) and current
   process-isolation controls before changing the explanation. Do not turn on
   Linux-only mechanisms for the retail runtime to satisfy a wording goal.
4. **Telemetry:** `doc/execution/audits/stories/V2.22.S4-telemetry-audit.md`
   accepted split logging and missing Windows-specific tags because of the
   old stage. Reassess those findings against current telemetry requirements
   and record a new severity and test-backed disposition.
5. **No-op gates:** `doc/execution/security.md` documents CodeQL, seccomp,
   and proof recipes that are no-ops; `doc/execution/testing-tickoni.md`
   documents no-op test recipes. A no-op is not passing evidence. For each
   recipe, state whether the check is applicable to the current product,
   replace it with a real check when required, or exclude it transparently
   from the claimed release gate. Test doubles used at a defined test-layer
   boundary are not production stubs.
6. **Terminal UX:** `doc/execution/plans/v3.19.md` describes a terminal stub
   and defers case navigation by an old stage boundary. Check the current
   terminal code and the relevant story acceptance criteria before keeping
   or removing either deferral.

For each material gap, record: owning requirement, supported path, observed
behavior, required behavior, severity, owner/story, test, and disposition.
Valid dispositions are implemented and verified; explicitly out of current
scope with a fail-closed boundary; or open and blocking the relevant claim.
The age of a stub is not a disposition.

## Editing Rules

- Use concrete names such as `paymentPipelineProcess()`, the specific tile
  set, or "synthetic payment fixture" where they describe current behavior.
  "Baseline" is not a substitute for checking what the code does.
- Do not replace every old-stage reference with `V1.0`. Version and epic
  labels have their own history and cannot be inferred from a search match.
- Keep payment event, capability, policy, audit, and replay semantics intact.
  Any behavior or contract change needs its own approved design and tests, as
  required by [AGENTS.md](../../../AGENTS.md).
- Historical Markdown audits may receive a clearly labeled superseding note
  and corrected terminology, while preserving the original finding's date,
  evidence, and scope. Git history retains the original wording. Do not edit
  append-only runtime audit records or persisted capsule identifiers for a
  terminology cleanup.
- The example reason token occurs in the architecture document, not in the
  story audits found by the initial scan. Do not search-and-delete it from
  files where it does not exist.

## Execution Order And Verification

1. **Freeze the inventory and requirements** -> verify: record search
   results by file, classify current statements versus history, and link each
   gap to its owning requirement in M2, V2.10, capability, security, or
   telemetry documentation. Confirm the current code path before rewriting a
   statement of behavior.
2. **Write tests for functional gaps** -> verify: use the appropriate unit,
   tile integration, process integration, system, or security lane in
   [testing-tickoni.md](../testing-tickoni.md). A missing or no-op gate does
   not become green by renaming it.
3. **Resolve required behavior** -> verify: implement only approved changes
   to owning tiles or controls, or record an explicit out-of-scope decision
   and fail-closed boundary. Stop for guidance before changing topology,
   policy, schema, audit, replay, or public contracts.
4. **Update current docs and code names** -> verify: the architecture,
   security, testing, sample config, build comments, registry tests, and
   operator docs describe the verified current behavior. Run
   `just test-unit-tk`, the relevant `just test-integration-tk-infra-process`
   tests, and `git diff --check` for changed code and docs.
5. **Update historical plans and audits** -> verify: chronology and original
   evidence remain clear; old stage-based acceptance receives a superseding
   conclusion rather than a silent rewrite. Include all three backlog
   proposals and all 19 matching audit files in this pass.
6. **Close the label inventory** -> verify: a case-insensitive search of
   tracked Tickoni-owned files finds no obsolete label in contents or paths.
   Rename this plan to a stage-neutral filename and remove its
   literal search examples as part of closure. The sole permitted repository
   match is the unrelated upstream iterator comment identified above.

## Completion Criteria

- No Tickoni-owned file path or content retains the obsolete stage label.
- Current docs describe actual supported behavior; historical records keep
  their evidence and a clear superseding disposition where needed.
- No policy, security, telemetry, test, or UX gap is accepted solely because
  it belonged to an earlier stage.
- No no-op recipe is presented as proof of a passing release gate.
- Any code rename leaves topology validation, deterministic event hashes,
  policy decisions, audit hashes, and replay verdicts unchanged. Any genuine
  behavior change has its own approved requirements and failing-then-passing
  test.

## Closeout And Remaining Delivery Work (2026-12-01)

The terminology inventory was closed in Tickoni-owned source, configuration,
and documentation. The code changes rename comments, test names, and one
test-local count constant; they do not alter runtime behavior. Historical
story audits retain their dates and evidence, with a terminology note and a
specific superseding disposition for the telemetry finding that had relied on
the retired stage. The previous wording remains in Git history.

| Requirement, owner, supported path | Observed versus required behavior | Severity for an unsupported claim | Verification and disposition |
| --- | --- | --- | --- |
| Finance-native outcomes — [capability contract](../../strategy/capabilities.md), `tkpoly` and owning capability stories; synthetic payment path | The schema has `allow`, `deny`, `require_approval`, `require_more_evidence`, and `escalate`. The payment limit path uses applicable decisions and denies unknown event kinds. It does not enforce every future financial capability. | High if full capability enforcement is claimed. | `test_tkpoly_during_frag.c` covers restrictive-verdict preservation and unknown-kind denial; `just test-unit-tk` passed. Current path is verified; broader capability delivery stays with its own stories, with no full-coverage claim here. |
| Credential rotation — [auth tiles](../../knowledge/auth-tiles.md), `tkmodl`/`tkadpt`/`tkexec` owners; current topology | `topob.c` passes zero for validator keyswitch flags. No approved runtime credential-rotation path is provided by that mechanism. A credential-bearing integration needs a scoped, audited design before activation. | High if live credentials are introduced without such a design. | Source review confirms zero flags; no credential-rotation test or claim is made. Validator keyswitches are out of scope for the current topology; the governed model, adapter, and execution boundaries remain the required paths. |
| Portable isolation — [platform support](../../knowledge/platform-tiers.md), supervisor owner; retail process topology | Tile processes and Tango links are used. Retail support excludes seccomp and Landlock on all six OS/architecture combinations. | No retail seccomp gap; high if process isolation is claimed without a process test. | `just test-integration-tk-infra-process` passed with loopback access. The Tickoni seccomp recipe is unchanged and supplies no isolation evidence. Issue #101 is reclassified in [audit debt](audit-debt-tracking.md) as inapplicable to retail. |
| Telemetry — [telemetry](../telemetry.md), [observability](../observability.md), telemetry owner; runtime tile signals | Zig and C use separate loggers, with `TK_LOG_LEVEL` synchronizing Firedancer log levels. Current contracts require bounded signals and platform parity, not a single backend or Windows-only tags. | Medium for a claim that every OS emits equivalent tile signals. | The stage-based acceptance is superseded in `V2.22.S4-telemetry-audit.md`. Linux process tests passed, but all-platform signal equivalence is not established by this audit; that claim remains blocked until the telemetry owner verifies it in the platform integration matrix. |
| Tooling evidence — [security](../security.md), [testing](../testing-tickoni.md), security/test owners; local aggregates | CodeQL, Tickoni proof, local E2E, and Firedancer local coverage still have `@true` recipes. The Tickoni seccomp recipe is also a no-op but does not represent a retail requirement. Successful aggregates cannot prove those checks ran. | High for an unqualified release-gate claim. | The recipes remain unchanged. The E2E badge stays `unknown` after a successful no-op aggregate; `just test-e2e-all` and `just test-unit-infra-tooling` verified that behavior. Security docs explicitly limit the aggregate badge's meaning. Open tooling items remain in [audit debt](audit-debt-tracking.md) (#99–#102); local E2E and FD coverage remain unverified. |
| Process replay — [architecture](../../knowledge/architecture.md), replay owner; payment process topology | `tkrepl` is unlinked in this topology. A separately wired case workflow exercises replay comparison; the payment process run cannot prove a replay verdict. | High if payment process replay is claimed. | Process integration tests verify the supported process path, not an end-to-end replay verdict. The architecture excludes that claim until the replay owner wires and tests it in its own story. |
| Terminal workflow — [V3.19 plan](v3.19.md), V3.19.S2; QML entry point | QML is a placeholder. S2 requires case count and `/case N`; a multi-case sidebar is outside S2. | Blocking for V3.19 acceptance, not for this terminology cleanup. | Source review and [S2 acceptance criteria](../../strategy/roadmap/stories/v3.19-s2.md) establish the boundary. The plan describes proposed work; the terminal implementation and its tests remain with V3.19. |

The no-op recipes remain visible in aggregate command paths. A successful
aggregate exit is only evidence for checks that actually ran. The open items
above block broader release-gate and feature-completion claims; they are not
accepted on the basis of an earlier stage.

Verification for the terminology-only code edits: `just test-unit-tk` passed;
`XDG_RUNTIME_DIR=/tmp just test-integration-tk-infra-process` passed with
loopback socket access for the metric tile; `git diff --check` passed. The
Tickoni-owned content and working-tree path search for the retired label
returned no matches. The unrelated upstream voting-iterator comment remains.
For the badge correction, `just test-unit-infra-tooling` passed (27 tests), and
`XDG_RUNTIME_DIR=/tmp just test-e2e-all` left the E2E badge `unknown` while its
component recipes remained unchanged.
