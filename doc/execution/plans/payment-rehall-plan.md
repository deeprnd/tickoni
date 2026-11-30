# Plan: Clarify Phase 0 Event Spine Naming

## Recommendation

The Phase 0 topology name makes a synthetic payment fixture sound like the
owner of the runtime spine. Make a narrow naming correction for that topology
after checking its callers. Retain the payment event type, payment policy
rules, payment capabilities, and payment product language. A multi-domain
event contract is separate design work, not a rename.

This plan proposes changes; it does not authorize a wire, policy, capability,
roadmap, or product-positioning migration. Those changes need the decisions
listed below before implementation.

## Current Facts And Limits

- The reusable tiles are `tkings`, `tknorm`, `tkdedu`, `tkcase`, `tkpoly`, and
  `tkaudt`. Their ownership is defined in
  [tile-topology.md](../../knowledge/tile-topology.md).
- The runnable Phase 0 `paymentPipeline()` and `paymentPipelineProcess()`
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
| Phase 0 topology label | `paymentPipeline()`, `paymentPipelineProcess()`, `payment_pipeline_status`, supervisor entrypoint names | Candidate for `phase0EventSpine` naming if the call-site inventory shows the name describes topology rather than event semantics. Choose exact names before editing. |
| Workspace identity | `tkpay0` in topology and minimal test topologies | Keep initially. Check run-directory, workspace, diagnostic, and cross-process consumers before considering a separate workspace-name migration. |
| Synthetic payment event and rules | `TK_EVENT_KIND_PAYMENT`, `TkEventPayment`, `body.payment`, `RawPayment`, `tkpoly_payment_helper`, currency limits, payment-specific logs | Keep. These names describe the existing payload and policy behavior. |
| Payment proposal contracts | `PaymentDriftCondition`, `PaymentRail`, `payment_retry.propose`, payment cards and JSON fields | Keep. Retry windows, beneficiaries, rails, and payment costs are domain facts, not generic investing facts. |
| Product and roadmap language | Payment users, payment operations, roadmap milestones, capability examples | Keep pending product-owner resolution of the roadmap conflict. Correct only statements about the topology that are factually wrong. |
| Historical plans and records | Completed stories, old fixture names, audit/replay artifact identifiers | Preserve history. Add a note or link if a reader needs the new topology name. |

The inventory must include `src/app/tickoni/main.zig`,
`src/app/tickoni/supervisor.zig`, `src/app/tickoni/topologies.zig`,
`src/tickoni/runtime/**`, `src/tickoni/test/**`, the C ABI shims,
`doc/execution/tile-delivery-status.md`, and current development and testing
docs. Search by symbol and by literal; do not assume the table is exhaustive.

## Decisions Required Before Broader Work

1. **Product scope:** Reconcile the milestone index with M6, M8, and M11.
   Decide which document owns the payment timeline. This plan does not choose
   that timeline or remove payment users from positioning.
2. **Topology contract:** Confirm the proposed name for the Phase 0 topology
   and whether any callers outside this repository use its Zig API, CLI
   output, workspace name, or metrics. A source-only rename may be small; a
   workspace or observable-output rename has a separate compatibility cost.
3. **Multi-domain event design, if requested later:** Define supported event
   kinds and each kind's canonical facts, validation, idempotency scope,
   source identity, hash encoding, and policy capability mapping. Specify
   unknown-kind behavior. Keep domain rules in their owning tiles. A generic
   type containing payment fields is not an acceptable design.
4. **Compatibility, if wire semantics change later:** Identify persisted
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
rename if the caller inventory shows a contract or semantic change.

1. **Record baseline and inventory** -> verify: list every topology-name,
   workspace-name, CLI-output, metric, and document consumer; record the
   existing fixture's normalized hashes, dedupe decisions, policy outcomes,
   audit-chain hashes, and replay verdict through the existing test lanes.
2. **Choose the topology label** -> verify: the chosen name describes the
   current nine-tile Phase 0 topology without claiming all financial event
   kinds are supported. `phase0EventSpine` is a candidate, not a decided API
   name. Keep the payment event and workspace identifiers intact.
3. **Rename only topology-related symbols and references** -> verify: the
   supervisor, CLI, topology tests, process integration tests, and factual
   architecture/development/testing descriptions use the same name. Do not
   unify the separate investment topology or change tile/link shape.
4. **Run regression gates** -> verify: the baseline financial outputs and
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
- The Phase 0 topology's actual tile and link graph is documented accurately.
- Workspace names, persisted artifact identifiers, and payment-domain product
  contracts remain stable unless a separately reviewed migration approves
  their change.
- The roadmap conflict is recorded and routed to its owner; this plan does
  not silently settle it.

## Risk Register

| Risk | Control |
| --- | --- |
| Generic name hides payment-specific validation or policy | Keep the event and policy names; choose a topology name that says only what the topology does. |
| Source rename changes a caller-visible contract | Inventory Zig/CLI/metric/document consumers before editing; stop and specify compatibility if one exists. |
| Workspace rename breaks process startup or diagnostics | Leave `tkpay0` unchanged in this pass. |
| Audit or replay evidence changes unnoticed | Compare existing deterministic outputs before and after; treat any difference as a failed acceptance criterion. |
| Roadmap language is rewritten from conflicting evidence | Require product-owner resolution before changing strategy or capability language. |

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
