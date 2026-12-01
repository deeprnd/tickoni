# Capability envelope story — `capability_envelope_id` debt resolved

**MNT-02 part** from `doc/execution/audits/stories/V2.10.S14-maintainability-audit.md`.
Tracked in `doc/execution/plans/audit-debt-tracking.md`.

## Problem

`AuditHeader.capability_envelope_id` (offset 104, 8-byte `uint64_t`) is always 0
in every spine audit record (policy_decision, normalization, deduplication, case
creation, replay). The audit-debt-tracking doc marks this as accepted debt: no
capability envelope exists as an object yet, so there is no id to record.

The field is part of the hash chain (SipHashed into `record_hash` in
`tkaudt_stem.c:494`), exported in JSONL and protobuf codecs, and included in
Zig hash comparison (`codec/audit/hash.zig:43`). An auditor sees it on every
record and assumes it identifies the capability envelope being evaluated — but
for spine records it is always zero while model and agent records carry a hash
value. The field has no consistent meaning across record types.

## Why it matters

1. **Capability envelopes are documented as a first-class concept** in `AGENTS.md`
   and `doc/strategy/capabilities.md`. The runtime has the wire fields
   (`policy_version` on `TkEventPayment`, `case_id` on `TkEvent`,
   `trace_id` for tracing) and the policy decision path (tkpoly), but there's
   no envelope struct, no envelope hash/id, and no place to derive one from.

2. **Inconsistent across record types.** Model and agent record builders stamp
   `capability_envelope_hash` from their wire messages (model at
   `tk_audit_stem.c:726`, agent at `tk_audit_stem.c:751`). The policy_decision
   builder has a comment saying it stays 0. Normalization, dedup, case, and
   replay builders inherit zero from the event.

3. **The policy_decision payload has no envelope id.**
   `PolicyDecisionPayload` (audit_schema.h:122) carries `rule_id`,
   `failed_scope_dim`, `source_event_hash`, `catalog_schema_version`,
   `taxonomy_id`, `taxonomy_version`, and `classification_code` — but no
   capability envelope reference. The policy decision is the spine record where
   the envelope *exists* (tkpoly evaluates it), so it is the natural place to
   create and record it.

4. **Test fixtures carry a non-zero value** (`capability_envelope_id: 2991709721419239403`)
   in `fixture_audit_allowed_2000.jsonl`, contradicting the comment that it stays 0.

## Design decisions

### Envelope struct — what it contains

A capability envelope is the set of financial scope dimensions tkpoly uses to
make its decision. It maps directly to `doc/strategy/capabilities.md` scope
dimensions and the current `PolicyDecisionPayload`.

```zig
/// Capability envelope — the scope tkpoly evaluates.
pub const CapabilityEnvelope = struct {
    actor_role: [TKMODL_ROLE_LEN]u8,        // agent/operator role
    workflow: [TKMODL_WORKFLOW_LEN]u8,      // workflow lane
    case_id: u64,                            // case or synthetic run id
    account: [32]u8,                         // account / beneficiary / wallet
    policy_version: [32]u8,                  // policy version string
    scope: CapabilityScope,                  // domain-specific scope union
};
```

`CapabilityScope` is a tagged union matching the capability domains:

```zig
pub const CapabilityScope = union(CapabilityScopeKind) {
    payment: CapabilityPaymentScope,
    trading: CapabilityTradingScope,
    ledger: CapabilityLedgerScope,
    fraud_risk: CapabilityFraudRiskScope,
    none: void,
};

pub const CapabilityPaymentScope = struct {
    rail: [16]u8,
    destination_type: [16]u8,
    destination_id: [64]u8,
    currency: [3]u8,
    amount_cents: i64,
    retry_count: u8,
    max_retry_count: u8,
};

pub const CapabilityTradingScope = struct {
    venue: [16]u8,
    asset_class: [16]u8,
    instrument: [32]u8,
    side: [4]u8,
    notional_cents: i64,
    order_type: [16]u8,
    market: [16]u8,
    sector: [32]u8,
};

pub const CapabilityLedgerScope = struct {
    book: [32]u8,
    legal_entity: [32]u8,
    adjustment_type: [32]u8,
    amount_cents: i64,
};

pub const CapabilityFraudRiskScope = struct {
    alert_type: [16]u8,
    risk_tier: u8,
    entity_type: [16]u8,
    entity_id: [64]u8,
    allowed_actions: [32]u8,
};
```

### Content-addressed id

The envelope id is a SipHash of the struct contents, not a UUID or DB sequence.
This makes it deterministic, replay-stable, and self-verifying. Any change to
scope dimensions produces a different id, which lets tkaudt detect policy
version drift on replay.

```zig
fn capabilityEnvelopeHash(env: CapabilityEnvelope) u64 {
    var hasher = std.hash.SipHash.init(0);
    hasher.update(&env.actor_role);
    hasher.update(&env.workflow);
    hasher.update(@as([*]u8, @ptrCast(@constCast(&env.case_id)))[0..8]);
    hasher.update(&env.account);
    hasher.update(&env.policy_version);
    hasher.update(@as([*]u8, @ptrCast(&env.scope))[0..@sizeOf(CapabilityScope)]);
    return hasher.final();
}
```

### Where it lives

1. **Defined in** `src/tickoni/schema/audit/audit.zig` (Zig canonical schema),
   with a C ABI mirror in `src/tickoni/c_abi/shim/audit_schema.h` (`CapabilityEnvelope`
   struct + `CapabilityScopeKind` enum).

2. **Computed by tkpoly** in `tkpoly_decide_payment()` and `tkpoly_decide_agent_request()`
   before returning the outcome. The envelope is built from the event's fields
   (`TkEventPayment` or `TkAgentRequestMsg`) plus the tile's policy version.
   The computed hash is stored in a new `TkEvent.capability_envelope_id` field
   and in the `PolicyDecisionPayload`.

3. **Carried on the TkEvent** — a new 8-byte field `uint64_t capability_envelope_id`
   on `TkEvent` (in `tk_event_wire.h`). It is stamped once by tkpoly and
   inherited by every downstream tile. tkcase copies it into case scope.
   tkaudt copies it into every audit record header.

4. **Recorded in every audit header** — the spine record builders
   (`tk_audit_build_policy_decision`, `tk_audit_build_normalization`,
   `tk_audit_build_deduplication`, `tk_audit_build_case_creation`,
   `tk_audit_build_replay_result`) read `event->capability_envelope_id`
   and stamp it into `event->header.capability_envelope_id`.

### Wire shape — minimal, no regressions

The new struct fields do not change the spine event order. `CapabilityEnvelope`
is ~200 bytes (C struct with fixed-size strings), but its hash is just 8 bytes
on the spine. The full envelope struct only lives in tkpoly's scratch space;
only the hash travels on links.

## Implementation steps

### Step 1: Define the structs → verify: compile

Add `CapabilityScopeKind` enum and `CapabilityEnvelope` / `CapabilityScope`
structs to `audit_schema.h` (C) and re-export in `audit.zig` (Zig).
Verify: `zig build` succeeds; `layoutsMatch` assertions pass.

### Step 2: Add `capability_envelope_id` on `TkEvent` → verify: compile

Add `uint64_t capability_envelope_id` to `TkEvent` in `tk_event_wire.h`.
This is the envelope hash that tkpoly stamps and every downstream tile inherits.
Verify: `zig build` succeeds; offsets of existing fields unchanged.

### Step 3: Compute the hash in tkpoly → verify: unit test

In `tkpoly_decide_payment()` and `tkpoly_decide_agent_request()`, after the
outcome is determined, build the `CapabilityEnvelope` from the event fields
and tile state, compute the hash, store it in `msg->capability_envelope_id`.
For policy_update, agent_request, and unknown events, compute an envelope
from whatever scope fields are available (role, workflow, kind-specific scope).
Verify: unit test `test_capability_envelope_hash` in
`src/tickoni/test/unit/test_capability_envelope.zig` — two events with
identical scope fields produce identical hashes; different fields produce
different hashes.

### Step 4: Stamp the envelope id on all spine audit records → verify: fixtures pass

Update `tk_audit_build_policy_decision()`, `tk_audit_build_normalization()`,
`tk_audit_build_deduplication()`, `tk_audit_build_case_creation()`,
`tk_audit_build_replay_result()` in `tk_audit_stem.c` to read
`event->capability_envelope_id` and stamp it into the header.
Verify: existing test fixtures pass; new fixtures with non-zero envelope ids
generated by Step 3.

### Step 5: Update `PolicyDecisionPayload` → verify: layout assertions

Add `uint64_t capability_envelope_id` to `PolicyDecisionPayload` in
`audit_schema.h`. This lets auditors see the envelope id in the decision
payload without having to cross-reference the header.
Verify: `_Static_assert` for struct size and offsets passes; Zig comptime
`layoutsMatch` assertions pass.

### Step 6: Update codec and hash comparison → verify: integration test

- `codec/audit/hash.zig` — the header hash comparison already includes
  `capability_envelope_id` (it's in `AuditHeader`), so no code change needed.
- `codec/audit/protobuf.zig` and `codec/audit/jsonl.zig` — no change needed;
  the codec reads from `Header` which already has the field.
- Verify: integration test `test_audit_chain_with_envelope` in
  `src/tickoni/test/integration/test_audit_chain_envelope.zig` — a payment
  event produces a policy_decision record whose `capability_envelope_id`
  matches the envelope hash, and the hash chain verifies end-to-end.

### Step 7: Update fixtures → verify: parity test

Regenerate `fixture_audit_allowed_2000.jsonl` and `fixture_audit_denied.jsonl`
with the real computed envelope ids. Update the integration harness to
expect non-zero values.
Verify: `test_fixture_parity` in
`src/tickoni/test/integration/test_process_fixture_parity.zig` passes with
the regenerated fixtures.

### Step 8: Update the debt tracking doc → verify: doc check

Update `doc/execution/plans/audit-debt-tracking.md` to mark MNT-02
(`capability_envelope_id`) as resolved. The audit-debt-tracking doc's
follow-up column references this plan.

## Files to touch

| File | Change |
|------|--------|
| `src/tickoni/schema/audit/audit.zig` | `CapabilityEnvelope`, `CapabilityScope` structs |
| `src/tickoni/c_abi/shim/audit_schema.h` | C mirrors of envelope structs; `capability_envelope_id` on `PolicyDecisionPayload` |
| `src/tickoni/c_abi/shim/tk_event_wire.h` | `capability_envelope_id` field on `TkEvent` |
| `src/tickoni/c_abi/shim/tk_policy_stem.c` | Envelope computation in `tkpoly_decide_payment()`, `tkpoly_decide_agent_request()`, `tkpoly_decide_policy_update()` |
| `src/tickoni/c_abi/shim/tk_audit_stem.c` | Stamp `event->capability_envelope_id` in spine record builders |
| `src/tickoni/test/unit/test_capability_envelope.zig` | Unit tests for envelope hash determinism |
| `src/tickoni/test/integration/test_audit_chain_envelope.zig` | Integration test for envelope id in audit chain |
| `src/tickoni/test/integration/test_process_fixture_parity.zig` | Fixture regeneration |
| `doc/execution/plans/audit-debt-tracking.md` | Mark MNT-02 resolved |

## Verification checklist

- [x] `zig build` compiles without errors or new warnings
- [ ] `zig build test` — unit tests pass (envelope hash determinism, struct layout)
- [ ] `make test` — integration tests pass (audit chain with envelope id, fixture parity)
- [ ] `just test-audit` — audit-specific integration tests pass
- [ ] All `_Static_assert` and `layoutsMatch` comptime assertions pass
- [ ] No ABI drift: `sizeof()` and `offsetof()` assertions unchanged for spine records
- [ ] Hash chain verification: replay produces the same envelope ids
- [ ] MNT-02 marked resolved in audit-debt-tracking.md
- [ ] Documentation: envelope struct documented in `doc/knowledge/audit-schema.md` or equivalent
