# Plan: Retire Prototype-Stage Naming And Clarify The Event Spine

## Recommendation

M2 closed the prototype stage, with V2.10 the last epic closing on this
branch. Stage labels must no longer describe the current runtime or justify
missing behavior. The runnable topology name also makes a synthetic payment
fixture sound like the owner of the runtime spine. Correct current naming
after checking callers. Retain the payment event type, payment policy rules,
payment capabilities, and payment product language. A multi-domain event
contract is separate design work, not a rename.

This plan proposes changes; it does not authorize a wire, policy, capability,
roadmap, or product-positioning migration. It also does not declare any stub
acceptable merely because it was introduced in an earlier milestone. Those
changes need the decisions and evidence listed below before implementation.

## Current Facts And Limits

- The reusable tiles are `tkings`, `tknorm`, `tkdedu`, `tkcase`, `tkpoly`, and
  `tkaudt`. Their ownership is defined in
  [tile-topology.md](../../knowledge/tile-topology.md).
- The runnable `paymentPipeline()` and `paymentPipelineProcess()`
  topologies have nine tiles. They omit `tkcase` and `tkdisp`; `tkrepl` is
  present but unlinked in the process topology. Do not describe that topology
  as the full case, dispatch, or replay path.
- `TK_EVENT_KIND_PAYMENT = 1` has a `TkEventPayment` body with
  `amount_cents`, `account_id`, `currency`, and `malformed`. `tknorm` validates
  the payment kind, and `tkpoly` evaluates its amount against a
  currency-specific limit. This is a payment-shaped test event, not a
  domain-neutral financial event.
- The event kind and wire version participate in the case capsule hash;
  normalized event hashes feed audit records. A field-size assertion alone
  cannot prove old and new runs or artifacts are compatible.
- Payments remain a planned product domain. The strategy names payment
  workflows and users; [capabilities.md](../../strategy/capabilities.md)
  deliberately uses names such as `payment_retry.propose`.
- Roadmap sources disagree: the
  [milestone index](../../strategy/roadmap/milestones/README.md) calls M6 the
  payment sandbox and M8 guarded money movement, while the current
  [M6](../../strategy/roadmap/milestones/m6.md) file describes crypto, the
  [M8](../../strategy/roadmap/milestones/m8.md) file describes payments, and
  [M11](../../strategy/roadmap/milestones/m11.md) also describes money
  movement. Do not infer a payment removal decision from this mismatch.

## Scope Classification

Classify each use of `payment` by what it means before changing it. This
table replaces a repository-wide text substitution.

| Class | Examples | Proposed treatment |
| --- | --- | --- |
| Runnable topology label | `paymentPipeline()`, `paymentPipelineProcess()`, `payment_pipeline_status`, supervisor entrypoint names | Candidate for `eventSpine` naming if the call-site inventory shows the name describes topology rather than event semantics. Choose exact names before editing. |
| Workspace identity | `tkpay0` in topology and minimal test topologies | Keep initially. Check run-directory, workspace, diagnostic, and cross-process consumers before considering a separate workspace-name migration. |
| Synthetic payment event and rules | `TK_EVENT_KIND_PAYMENT`, `TkEventPayment`, `body.payment`, `RawPayment`, `tkpoly_payment_helper`, currency limits, payment-specific logs | Keep. These names describe the existing payload and policy behavior. |
| Payment proposal contracts | `PaymentDriftCondition`, `PaymentRail`, `payment_retry.propose`, payment cards and JSON fields | Keep. Retry windows, beneficiaries, rails, and payment costs are domain facts, not generic investing facts. |
| Product and roadmap language | Payment users, payment operations, roadmap milestones, capability examples | Keep pending product-owner resolution of the roadmap conflict. Correct only statements about the topology that are factually wrong. |
| Historical plans and records | Completed stories, old fixture names, audit/replay artifact identifiers | Preserve evidence and identifiers. Correct statements that still claim an obsolete stage justifies an incomplete current contract; annotate old conclusions rather than silently rewriting audit history. |

The inventory must include `src/app/tickoni/main.zig`,
`src/app/tickoni/supervisor.zig`, `src/app/tickoni/topologies.zig`,
`src/tickoni/runtime/**`, `src/tickoni/test/**`, the C ABI shims,
`doc/execution/tile-delivery-status.md`, and current development and testing
docs. Search by symbol and by literal; do not assume the table is exhaustive.

## Obsolete Stage Label And Stub Inventory

The current search finds the obsolete stage label in 45 Tickoni-owned files
outside the retained Firedancer trees. This is a work inventory, not a claim
that the underlying behavior is complete. Re-run a case-insensitive search
across the repository before and after the cleanup; include spelling with a
space or hyphen as well as the compact spelling.

| Surface | Files found | Required review |
| --- | --- | --- |
| Build and runtime source | `build-lib/lanes/cov.zig`; `src/app/tickoni/tile_registry.zig`, `tile_registry_test.zig`; `src/tickoni/runtime/topo_build.zig`, `topology_spec.zig`; `src/tickoni/test/integration/test_process_pipeline.zig` | Replace obsolete comments, test names, and the registry test count symbol with topology or test-role names. Verify no count or ordering assertion changes. |
| Current architecture and operations | `doc/knowledge/architecture.md`, `auth-tiles.md`, `tile-orchestration.md`, `tile-topology.md`, `workspace-management.md`; `doc/execution/development.md`, `security.md`, `testing-tickoni.md`, `quality.md`, `sample-supervisor-config.toml`, `contribution/tickoni.md`; `doc/strategy/README.md` | State current behavior and current requirements. Reassess claims that policy only needs partial outcomes, authentication rotation is unnecessary, or a sandbox setting is safe merely because of an old stage. Do not enable Linux-only sandbox features contrary to platform-tier policy; document the actual portable control instead. |
| Current plans and strategy templates | `doc/execution/plans/v3.19.md`; `doc/strategy/templates/story-template.md` | Remove the obsolete release-stage framing. Reassess the terminal stub and deferred case navigation against their current story acceptance criteria. |
| Roadmap and backlog history | `doc/strategy/roadmap/epics/v0.0.md`, `v1.11.md`, `v4.32.md`; `doc/strategy/roadmap/backlog/proposals/build-tooling-consolidation.md`, `mac-win-runtime-support.md`, `youtube-research-monitor.md` | Keep historical sequence and decisions intelligible while replacing obsolete wording. Recheck any deferred requirement against the current milestone, not its original stage. |
| Audit records | `doc/execution/audits/stories/V2.10.S2`, `S3`, `S4`, `S6`–`S15` audit/quality files; `V2.21.S7-telemetry-audit.md`; `V2.22.S4`, `S6`, `S7` telemetry audits | Preserve the evidence and original audit scope. Add explicit superseding findings where an old stage was used to reduce severity or accept a gap; do not silently relabel an old PASS as current proof. |

Priority findings from that inventory:

1. `doc/knowledge/architecture.md` says the old stage only needed a subset of
   policy outcomes. Compare the current `tkpoly` contract with
   [capabilities.md](../../strategy/capabilities.md) and M2 completion
   criteria. Missing current outcomes are a product gap, not a wording fix.
2. `doc/knowledge/auth-tiles.md` links the absence of keyswitches to the old
   stage. Determine credential and rotation requirements per tile. Preserve
   the intentional exclusion of Solana validator keyswitch semantics; do not
   infer that all Tickoni tiles must acquire keyswitches.
3. `doc/execution/sample-supervisor-config.toml` describes disabled
   seccomp/Landlock as an old-stage default. The supported retail platforms
   intentionally use portable isolation. Replace the stage rationale with
   the actual platform policy and verify the configured controls.
4. `doc/execution/audits/stories/V2.22.S4-telemetry-audit.md` explicitly
   accepted split logging and missing Windows-specific tags for the old
   stage. Reassess both findings against current telemetry requirements and
   record a new disposition; the historical acceptance does not carry forward.
5. `doc/execution/security.md` documents CodeQL, seccomp, and proof recipes
   that are no-ops; `doc/execution/testing-tickoni.md` also documents no-op
   test recipes. A no-op cannot count as passing evidence. For each recipe,
   state whether the check is applicable, replace it with a real check when
   required, or exclude it transparently from the claimed release gate.

For every remaining stub, placeholder, or no-op, record its owning contract,
whether it is on a supported path, the observed behavior, the required
behavior, the test that proves the gap, and its remediation story. A feature
that is deliberately outside the current product scope needs an explicit
scope decision and a fail-closed boundary; it is not justified by age.

## Decisions Required Before Broader Work

1. **Product scope:** Reconcile the milestone index with M6, M8, and M11.
   Decide which document owns the payment timeline. This plan does not choose
   that timeline or remove payment users from positioning.
2. **Topology contract:** Confirm the proposed name for the runnable topology
   and whether any callers outside this repository use its Zig API, CLI
   output, workspace name, or metrics. A source-only rename may be small; a
   workspace or observable-output rename has a separate compatibility cost.
3. **Current-stage completeness:** Resolve the priority findings above
   against M2's completion signal and the closing V2.10 evidence. Do not
   claim a security, test, or policy gate passes when its recipe is a no-op.
4. **Multi-domain event design, if requested later:** Define supported event
   kinds and each kind's canonical facts, validation, idempotency scope,
   source identity, hash encoding, and policy capability mapping. Specify
   unknown-kind behavior. Keep domain rules in their owning tiles. A generic
   type containing payment fields is not an acceptable design.
5. **Compatibility, if wire semantics change later:** Identify persisted
   event, capsule, audit, JSON, test-fixture, and external consumers. State
   the wire-version and event-kind migration rule, whether old artifacts
   remain readable or require an explicit conversion, and how old and new
   replay results are compared. Do not reuse an existing kind value with a
   different meaning.

The repository's [AGENTS.md](../../../AGENTS.md) requires guidance before
changing topology semantics, event normalization or hashes, policy scope,
capability names, audit/replay behavior, or public contracts.

## Narrow Implementation Sequence

Each step has a check that makes the result reviewable. Stop the narrow
rename if the caller inventory shows a contract or semantic change. Treat a
stub or no-op found in current behavior as an explicit gap with an owner,
test, and disposition; a historical stage label is not a disposition.

1. **Record baseline and inventory** -> verify: list every topology-name,
   workspace-name, CLI-output, metric, and document consumer; record the
   existing fixture's normalized hashes, dedupe decisions, policy outcomes,
   audit-chain hashes, and replay verdict through the existing test lanes.
2. **Choose the topology label** -> verify: the chosen name describes the
   current nine-tile topology without claiming all financial event
   kinds are supported. `eventSpine` is a candidate, not a decided API
   name. Keep the payment event and workspace identifiers intact.
3. **Rename only topology-related symbols and references** -> verify: the
   supervisor, CLI, topology tests, process integration tests, and factual
   architecture/development/testing descriptions use the same name. Do not
   unify the separate investment topology or change tile/link shape.
4. **Retire obsolete stage language** -> verify: current source, build,
   architecture, security, development, testing, strategy, and template text
   describes the actual supported runtime. Historical plans and audits retain
   their evidence with an explicit superseding note where prior acceptance
   relied on stage status. No old-stage rationale remains for a stub, no-op,
   missing outcome, or weaker control.
5. **Run regression gates** -> verify: the baseline financial outputs and
   audit/replay results are identical; topology validation, process startup,
   shutdown, and workspace lifecycle tests pass. Run the narrow unit and
   infrastructure process integration lanes from
   [testing-tickoni.md](../testing-tickoni.md), then relevant cross-platform
   CI for the rename. Add a permanent test in the appropriate lane if a
   contract lacks coverage; do not rely on a throwaway verification script.

## Acceptance Criteria

- A reader can distinguish the reusable event-spine infrastructure from the
  synthetic payment event that currently exercises it.
- No event kind, wire version, payload field, normalized hash, dedupe result,
  policy outcome, capability name, audit record, capsule hash, or replay
  verdict changes as a result of the narrow naming work.
- The runnable topology's actual tile and link graph is documented accurately.
- Workspace names, persisted artifact identifiers, and payment-domain product
  contracts remain stable unless a separately reviewed migration approves
  their change.
- The roadmap conflict is recorded and routed to its owner; this plan does
  not silently settle it.
- The obsolete stage label has no remaining occurrences in Tickoni-owned
  source or documentation. Any identifier found to be part of a persisted
  external artifact is handled by an explicit compatibility migration before
  the zero-occurrence gate is claimed.
- Every current stub or no-op has a contract-backed disposition. No passing
  security or test claim relies on an empty recipe.

## Risk Register

| Risk | Control |
| --- | --- |
| Generic name hides payment-specific validation or policy | Keep the event and policy names; choose a topology name that says only what the topology does. |
| Source rename changes a caller-visible contract | Inventory Zig/CLI/metric/document consumers before editing; stop and specify compatibility if one exists. |
| Workspace rename breaks process startup or diagnostics | Leave `tkpay0` unchanged in this pass. |
| Audit or replay evidence changes unnoticed | Compare existing deterministic outputs before and after; treat any difference as a failed acceptance criterion. |
| Roadmap language is rewritten from conflicting evidence | Require product-owner resolution before changing strategy or capability language. |
| Old-stage wording hides unfinished current behavior | Reassess each cited stub or reduced-severity finding against M2 and V2.10 acceptance criteria; require a passing test or an explicit scope decision. |
| Bulk edits distort historical audits | Preserve original evidence and add a dated superseding finding when the old conclusion no longer supports current readiness. |

## Reference Guidance

- [ISO 20022 business model](https://www.iso20022.org/iso20022-repository/business-model)
  distinguishes shared financial concepts from payments, securities, and
  other business domains. This is a modeling reference, not a requirement to
  adopt ISO 20022 messages.
- [Protocol Buffers schema-evolution guidance](https://protobuf.dev/programming-guides/proto3/)
  illustrates why serialized names and enum values can be compatibility
  surfaces. Tickoni's C wire type has its own rules; verify those directly.
- [NIST Secure Software Development Framework](https://csrc.nist.gov/pubs/sp/800/218/final)
  supports explicit security requirements and verification gates for risky
  changes. Apply the repository's own test layers and invariants here.
