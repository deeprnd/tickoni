# Capability envelope story — plan

**Status:** implemented and verified on Linux (2026-12-01). The macOS and
Windows lanes remain to run in CI. Every owner decision is recorded (D1–D9,
below), and the release-identity prerequisite supplies the deployment
environment in `tile->tickoni.environment`.
**Resolves:** the `capability_envelope_id` part of MNT-02
(`doc/execution/audits/stories/V2.10.S14-maintainability-audit.md`), tracked as
accepted debt in `doc/execution/plans/audit-debt-tracking.md`.

## Problem

`AuditHeader.capability_envelope_id` (a `uint64_t` at offset 112) has no single
meaning:

- **Model and agent records** carry `tk_model_envelope_hash()`
  (`tk_model_request.h`): a SipHash of the request's `capability_envelope_id`
  *string*, such as `"capenv.trading_order.propose.fixture"`. That hashes a name
  someone wrote into the request, not the scope that was checked.
- **Every other record** carries 0: payment and policy-update decisions
  (`tk_audit_build_event`), tknorm and tkdedu drops (recorded as
  `RECORD_POLICY_DECISION` by the tile that decided them), case lifecycle
  records (`tk_audit_build_case`) and replay results (`tk_audit_build_replay`).
- **The Zig investment fixtures** (`test/fixtures/investment/mod.zig`) fill it
  from the same name string, so `fixture_audit_allowed_2000.jsonl` shows a
  nonzero value that the tkaudt tile itself never writes.

The field is covered by `record_hash` (C `tk_audit_hash_header`, Zig
`codec/audit/hash.zig`) and exported by the JSONL and protobuf codecs. So an
auditor sees a value on every record that seems to identify the capability
checked, but it identifies nothing on most records and only a label on the
rest.

## What a capability envelope is

The repository documents describe two objects. This story models the first and
identifies the second by the version it already has.

| Object | Source | What it is | Identified by |
|---|---|---|---|
| **Request envelope** | `AGENTS.md` (Framework Invariants; Example Flow, step 4) | The concrete action asked for, checked against policy: capability name, actor, role, workflow, case or run id, the domain scope (account, amount, currency, …), environment, policy version, budget. | `capability_envelope_id`, a content hash of the envelope (this story) |
| **Permitted envelope** | `doc/strategy/capabilities.md` ("The policy scope defines the permitted envelope") | The grant: the scope, limits, frequency and approval rules a capability allows. | The policy version: `rule_id` and `header.policy_version`, filled since MNT-02 |

So `capability_envelope_id` answers "what exactly was asked, by whom, under
which capability", and the policy version answers "which rules judged it". The
envelope hash never folds in limits or other grant contents.

## Industry alignment

- **Decision logging.** Policy engines record a decision as its input, the
  policy revision and the result (OPA decision logs; the subject, action,
  resource and environment attributes of NIST SP 800-162 ABAC). Here the input
  is the request envelope, the revision is the policy version, and the result
  is the outcome; each is already a separate field or is made one by this
  story.
- **Typed authorization details.** Open banking structures an authorization as
  a typed object with domain fields, such as amount and creditor account
  (OAuth 2.0 Rich Authorization Requests, RFC 9396). The envelope does the same:
  common fields, plus a scope keyed by capability domain.
- **Canonical encoding before hashing.** A content-addressed id must hash one
  canonical encoding, never in-memory struct bytes (RFC 8785 makes the same
  point for JSON). The repo already does this: tknorm's field-by-field event
  hash, and tkaudt's `fd_siphash13` with a Zig parity copy.
- **One meaning per audit field.** Audit-trail requirements (PCI DSS 10.2.2;
  books-and-records rules generally) expect each logged field to mean the same
  thing on every record. "0 = no capability decision was reached" is a valid
  value; two different hashes in one field are not.

## Design

### 1. Envelope fields

The envelope is defined once, in C (`c_abi/shim/tk_capability_envelope.h`),
with a Zig mirror in `src/tickoni/schema/capability/` (which already holds the
investment capability names). Only dimensions some event actually carries are
defined; a domain scope is added in the story that adds its event kind.

| Field | Payment event | Agent request event | Policy update event |
|---|---|---|---|
| `capability` (name) | fixed by the event kind (D4) | `scope.capability` | fixed by the event kind (D4) |
| `actor_id`, `actor_role` | the event's, set by the producer (D2) | `scope.actor_id`, `scope.actor_role`, the only source (D7) | the event's (D2); the body's `actor_role` is retired (D6) |
| `workflow` | from ingress (D2) | `scope.workflow` | from ingress (D2) |
| `case_id`, `run_id` | `TkEvent.case_id` | `scope.case_id`, `scope.run_id` | `TkEvent.case_id` |
| `environment` | `tile->tickoni.environment`, from the manifest (D5) | the same | the same |
| `policy_version` | `"payment.v<N>"` (tkpoly, as in MNT-02) | `scope.policy_version` | `"payment.v<N>"` before the update |
| `budget_id` | none (empty) | `scope.budget_id` | none (empty) |
| domain scope | payment: `account_id`, `currency`, `amount_cents` | model: `scope.account_id`, `model_id` (D9) | policy: `op`, `currency`, `limit_cents` |

Not in the envelope: idempotency key, trace id, source offset, event hash,
prompt hash, request id, token limits and timeouts. They identify the event or
its content, not the scope that was checked; the record already carries the
event through `source_event_hash` and the header's trace and offset.

Trading, ledger and fraud/risk scopes are left out until an event kind carries
them (AGENTS.md, Simplicity First).

### 2. The id

`capability_envelope_id = SipHash1-3(AUDIT_HASH_K0, AUDIT_HASH_K1, encoding)`,
where `encoding` is:

- a domain-separation tag and encoding version (`"tk.capenv"`, `u8 1`), so a
  future change to the encoding is a new version and never a silent
  collision;
- each field in the table's order, as fixed-width little-endian integers, or as
  a `u8` length followed by the bytes of a NUL-terminated string field;
- the scope kind (`u8`), then that kind's fields.

There is one implementation, `tk_capability_envelope_hash()` in C, used by
every tile that computes the id, and one Zig mirror for the fixtures and
codecs, kept equal by a parity test. `tk_model_envelope_hash()` and its
string-name input are retired (D3).

### 3. Who computes it, and what each record carries

The rule on every record: the header's `capability_envelope_id` is the id of
the request envelope whose capability decision the record records, or 0 when
the record records no capability decision.

| Record | Value | Computed by |
|---|---|---|
| Payment, agent-request and policy-update decisions (decided by tkpoly) | the event's envelope id | tkpoly, stamped on `TkEvent.capability_envelope_id` (D1) and copied by tkaudt |
| tknorm and tkdedu drops (malformed, duplicate) | 0: the event never reached a capability decision | tkings zeroes the field; nothing stamps it |
| Model call / model denial | the envelope id of the agent request it serves | tkmodl, from the request's scope (D3) |
| Agent proposal / denial | the same id | tkagnt, from the request's scope (D3) |
| Case creation and completion, replay result | 0: lifecycle and replay records are not capability decisions | none |

Because tkpoly's agent-request decision, the model call and the agent result
hash the same scope fields, all three records of one agent run carry the same
id. That links them in the chain without a new field.

Copying the id into `PolicyDecisionPayload` is not proposed. It would duplicate
the header field and change the record hash and both codecs for no new
information.

### 4. Ingress attribution (prerequisite)

A payment event carries no actor, role or workflow today. `TkEvent.source` is
one byte, and only a policy update has an `actor_role`. An envelope built
without them would hash empty identity fields, which is the gap `AGENTS.md`'s
first invariant names: events must be authenticated and source-attributed
before they become runtime facts. This story therefore starts by carrying the
actor, role and workflow on the event (D2).

tkgate does no authentication: the terminal tile, the Qt CaseOps app, owns it
and does not exist yet. So the producer sets the three fields, and tkgate
refuses a payment or policy update whose role or workflow is not a known value
(D8). Once the terminal tile exists, it sets them from the authenticated
session. One source per event kind:

- **Payment and policy update:** the event-level fields only. A policy
  update's body `actor_role` is retired, and tkpoly authorizes on the
  event-level role (D6).
- **Agent request:** its scope only. The event-level fields must be zero, so
  one event cannot claim two actors (D7).

## Owner decisions (all decided, 2026-12-01)

Each one is on `AGENTS.md`'s "Ask Before You Change" list.

| # | Question | Decision |
|---|---|---|
| D1 | Add `uint64_t capability_envelope_id` to `TkEvent` (wire layout and version change; hand-built hash tests and `TkEvent` size assertions move). | Approved. tkpoly stamps it; tkings zeroes it; tknorm does not hash it. |
| D2 | How the actor, role and workflow reach a payment or policy-update event, and whether tknorm's event hash covers them. | The producer sets the actor id, and role and workflow as enums (`TkEvent`). tkgate refuses a payment or policy update without a known role and workflow (D8). tknorm's hash leaves them out, so a retried request from the same source still deduplicates. tkgate has no session to stamp from (the terminal tile owns authentication); once that tile exists, it sets them from the authenticated session. |
| D3 | Move tkmodl and tkagnt from `tk_model_envelope_hash(name)` to the content hash. | Approved. `ModelRequestMsg.capability_envelope_id` (the name string) stays as a label outside the hash until the dispatch template stops writing it, then it is removed. Model and agent audit content and fixtures change. |
| D4 | The capability name of a payment and of a policy update. | `payment_retry.propose` for payments and `policy.modify` for policy updates, as shared constants in `schema/capability/`. Policy updates belong to a new workflow, `policy_administration`. |
| D5 | The environment dimension. | `development`, `staging`, `production` (`shim/tk_environment.h`), from the deployment manifest. Every tile carries it in `tile->tickoni.environment`. |
| D6 | A policy update would carry the role twice: in its body (`actor_role`, which tkpoly authorizes on today) and on the event (D2). | The event-level role is the only one. tkpoly authorizes policy updates on it, and the body's `actor_role` byte becomes padding. This changes the wire format and tkpoly's authorization input. |
| D7 | An agent request would carry identity twice: in its scope (actor id, role and workflow, as strings) and on the event (D2). | The scope stays the only source for agent requests. tkgate refuses an agent request whose event-level actor id, role or workflow is nonzero, so one event cannot claim two actors. |
| D8 | The known roles and workflows (the enums of D2). | Only names the docs already define, as append-only codes with 0 = none. Roles: `policy_admin`, `payment_exception_investigator`, `reconciliation_investigator`, `trading_ops_reviewer`. Workflows: `payment_exception`, `reconciliation_break`, `trading_control`, `policy_administration` (D4). tkgate checks only that a value is one of these, not whether a role fits the event kind: that pairing is policy, and tkpoly has no such rule today, so none is invented. |
| D9 | An agent request's scope carries `account_id` beside `model_id`; AGENTS.md requires the account in sensitive scope. | The model scope hashes `account_id` (`u64`) then `model_id`. Decided 2026-12-01, while implementing. |

## Implementation steps

Order per `AGENTS.md` (Goal-Driven Execution): docs, then tests, then code.

### Step 1: Document the envelope → verify: doc review

Add the definition (the two objects, the field table, the encoding and the
per-record rule) to `doc/knowledge/architecture.md` (Audit Journal) and point
`capabilities.md` at it. Add the `policy_administration` workflow beside the
`policy_admin` role in `capabilities.md` (D4, D8), and describe the new
`TkEvent` fields and the retired body role in `tk_event_wire.h`'s "who stamps
what".

### Step 2: Envelope encoding and hash, with tests first → verify: unit lane

- Tests: in the Zig mirror module (`schema/capability`), registered in the unit
  lane (mind `max_test_run_series`):
  - the same scope gives the same id;
  - every field changes the id, and each excluded field (trace id, prompt hash,
    request id, …) does not;
  - a known-answer vector per scope kind;
  - the Zig mirror equals `tk_capability_envelope_hash()` through the C ABI.
- Code: `tk_capability_envelope.h` (struct, encoder, hash) and the Zig mirror.

### Step 3: Ingress attribution (D2, D6–D8) → verify: tkgate, tknorm and tkpoly tests

- Tests:
  - `test_tile_tkgate.zig`:
    - a payment and a policy update with a known role and workflow reach the
      spine unchanged;
    - one with an unknown or absent role or workflow is refused and counted
      (D8);
    - an agent request with a nonzero event-level actor id, role or workflow
      is refused (D7).
  - `test_tile_tknorm.zig`: the event hash ignores the three fields.
  - `test_tile_tkpoly.zig`: "only the policy_admin role may change the policy"
    now sets the event-level role, and a policy update whose body still
    carries a role byte is decided on the event-level role alone (D6).
- Code:
  - `TkEvent`: the actor id, role and workflow (wire version bump), and the
    role and workflow enums (`tk_event_wire.h`);
  - the body `actor_role` becomes padding;
  - tkgate's checks;
  - tkpoly's policy-update authorization reads the event-level role;
  - the harness in `ingest_harness.zig` (`PolicyRequest.actor_role` moves to
    the envelope).
- Check every hand-built hash and wire-size test: the source and event hashes
  built by hand in the tknorm and integration tests, and the `TkEvent` size and
  offset assertions in `tk_event_wire.h`.

### Step 4: tkpoly stamps the id (D1, D4) → verify: tkpoly tests

- Tests in `test_tile_tkpoly.zig`:
  - a decided payment, agent request and policy update each carry the id their
    envelope fields give;
  - a preserved upstream verdict carries none.
- Code: `TkEvent.capability_envelope_id`; tkpoly builds the envelope in
  `tkpoly_decide_payment`, `tkpoly_decide_policy_update` and the agent-request
  branch of `tkpoly_decide`; tkings zeroes the field.

### Step 5: tkaudt records it → verify: tkaudt tests

- Tests in `test_tile_tkaudt.zig`:
  - a tkpoly decision record carries the event's id;
  - a tknorm or tkdedu drop, a case record and a replay record carry 0.
- Code: `tk_audit_build_event` copies the field. The other builders already
  leave it at 0.

### Step 6: Model and agent paths (D3) → verify: tkagnt and tkmodl tests

- Tests in `test_tile_tkagnt.zig` / `test_tile_tkmodl.zig`: the agent request's
  policy decision, its model record and its agent record carry one id, equal
  to the hash of the request's scope.
- Code: tkmodl and tkagnt call `tk_capability_envelope_hash()`; retire
  `tk_model_envelope_hash()`.

### Step 7: Fixtures and codecs → verify: both lanes

- Move the synthetic investment audit trace in
  `test/fixtures/investment/audit_trace.zig` to the Zig mirror for its modeled
  model and agent records. The other synthetic records have no modeled
  request envelope and carry 0 (owner clarification, 2026-12-01). Then
  regenerate the replay fixture on purpose with `just gen-audit-fixtures`
  (the replay test only compares since the release-identity story) and review
  its diff. The model request's string label in `mod.zig` remains outside the
  content hash, as D3 specifies.
- Check that the JSONL tests still pass. The header field is unchanged, so the
  codecs need no change. The binary (protobuf) codec does not compile and
  nothing calls it (release-identity story, "Found while implementing"), so it
  cannot be checked here.

### Step 8: Close the debt → verify: doc check

- Mark the `capability_envelope_id` debt resolved in `audit-debt-tracking.md`
  and in the MNT-02 entry of the V2.10.S14 audit.
- Change the field's comment in `audit_schema.h` to the per-record rule.

## Files to touch

| File | Change |
|---|---|
| `doc/knowledge/architecture.md`, `doc/strategy/capabilities.md` | Envelope definition, encoding, per-record rule |
| `src/tickoni/c_abi/shim/tk_capability_envelope.h` (new) | Envelope struct, canonical encoder, `tk_capability_envelope_hash()` |
| `src/tickoni/schema/capability/` | Zig mirror, capability-name constants (D4), parity and known-answer tests |
| `src/tickoni/c_abi/shim/tk_event_wire.h` | `TkEvent.capability_envelope_id` (D1); actor id, role and workflow, with their enums (D2, D8); body `actor_role` retired (D6) |
| `src/tickoni/c_abi/shim/tk_gate_stem.c`, `tk_ingest_stem.c` | Check attribution by event kind (D2, D7, D8); zero the envelope id |
| `src/tickoni/c_abi/shim/tk_normalize_stem.c` | Leave the new fields out of the event hash |
| `src/tickoni/c_abi/shim/tk_policy_stem.c` | Build and stamp the envelope id; authorize policy updates on the event-level role (D6) |
| `src/tickoni/c_abi/shim/tk_audit_stem.c` | Copy the id in `tk_audit_build_event` |
| `src/tickoni/c_abi/shim/tk_model_stem.c`, `tk_agent_stem.c`, `tk_model_request.h` | Content hash in place of `tk_model_envelope_hash()` (D3) |
| `src/tickoni/c_abi/shim/audit_schema.h` | Field comment states the per-record rule |
| `src/tickoni/test/integration/{ingest_harness,test_tile_tkgate,test_tile_tkpoly,test_tile_tkaudt,test_tile_tkagnt,test_tile_tkmodl}.zig` | Tests above |
| `src/tickoni/test/fixtures/investment/audit_trace.zig` | Use the Zig mirror for modeled model and agent records; use 0 for unmodeled records |
| `doc/execution/plans/audit-debt-tracking.md`, the V2.10.S14 audit | Close the debt |

## Verification

- [x] D1–D9 decided and recorded
- [x] `just build-tk`, `zig build lint-check-tk`
- [x] `just test-unit-tk`: hash determinism, field sensitivity, known-answer vectors, C/Zig parity
- [x] `just test-integration-tk`: the tkgate, tkpoly, tkaudt, tkagnt and tkmodl tests above; replay stability (the same inputs give the same ids and chain)
- [x] `just quality-check-all`
- [x] Every `TkEvent` size and offset assertion updated deliberately, with the wire version bumped
- [ ] macOS and Windows lanes (the id must not depend on the host)
- [x] Debt closed in `audit-debt-tracking.md` and the V2.10.S14 audit
