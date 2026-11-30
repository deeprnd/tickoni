# SEC-22 — Zero `scope.case_id` in agent-request hash

## Problem

`tk_normalize_stem.c:165-168` zeroes `run_id`, `trace_id`, `request_id`, and
`prompt_hash` (fields tkdisp stamps per-request) but **does not zero
`scope.case_id`** when computing the agent-request canonical hash.

The hash computation (line 172) includes the full `TkAgentRequestMsg canon`
struct, which contains `scope.case_id` at offset 288 of `ModelRequestMsg`.
Two agent requests with identical content but different `case_id` values
produce different hashes and pass `tkdedu` — the same dedup vulnerability
SEC-03 fixed for padding fields (content-addressed hashing).

The existing test `tknorm.zig:237` ("an agent request's hash is its content,
not the identities tiles stamp") sets `case_id` to 0 in the base fixture
and does not test a non-zero `case_id` variant. The test verifies `run_id`,
`trace_id`, `request_id`, and `prompt_hash` are excluded from the hash but
never exercises whether `case_id` should be.

## Why this matters

### Content-addressed dedup is the standard

Standard deduplication (idempotency keys, content-addressed storage) uses
**content-only** hashing. Identity and routing metadata (`run_id`, `trace_id`,
`request_id`, `case_id`) are per-request stamps, not content. Mixing routing
metadata into the dedup hash is a common anti-pattern.

### A malicious producer can bypass dedup by varying `case_id`

If `case_id` is included in the hash, a producer can send the same agent
request repeatedly with different `case_id` values — each will hash differently
and pass `tkdedu`. This defeats the purpose of content-addressed dedup and
creates a resource-exhaustion vector (no dedup on replayed requests from
different cases).

### Inconsistency with other event kinds

- **Payment hash**: content only (`idempotency_key`, `account_id`, `amount_cents`,
  `currency`). Excludes `trace_id`, `case_id`, `source_offset`, `pipeline_hops`.
  Test at `tknorm.zig:199` verifies this.
- **Policy-update hash**: content only (`op`, `actor_role`, `limit_cents`,
  `currency`). Excludes tkpoly-stamped `result` and `applied_version`.
  Test at `tknorm.zig:339` verifies this.
- **Agent-request hash**: excludes `run_id`, `trace_id`, `request_id`,
  `prompt_hash`, and padding — but **includes `case_id`**. Inconsistent.

### `case_id` is routing metadata, not content

`case_id` is assigned by `tkcase` (or is 0 if cases are disabled). It is not
part of the agent request's semantic content — it is the case scope the request
is routed into. Two requests with identical content in different cases should
still be recognized as the same request content; the case scope is orthogonal
to dedup.

## Recommended fix

**Zero `scope.case_id` in the hash computation**, aligning it with the other
identity fields. This makes agent-request dedup content-based, matching payment
and policy-update dedup semantics.

### Change 1: `tk_normalize_stem.c`

Add `canon.scope.case_id = 0UL;` after line 168:

```c
        canon.scope.run_id     = 0UL;
        memset( canon.scope.trace_id, 0, sizeof(canon.scope.trace_id) );
        canon.scope.request_id = 0UL;
        canon.scope.prompt_hash = 0UL;
+       canon.scope.case_id    = 0UL;   /* SEC-22: routing metadata, not content */
```

Also update the comment at line 151-154 to mention `case_id`:

```c
        /* Byte copy, then zero every padding byte and every identity field:
           a producer or router controls them, so hashing them would give
           equivalent requests different hashes and let a duplicate past
           tkdedu.  Identity fields: scope.run_id, scope.trace_id,
           scope.request_id, scope.prompt_hash, scope.case_id.  Padding:
           _pad, _pad1, prompt_ref._pad, scope._pad0, and the implicit tail
           of ModelRequestMsg after case_id (static asserts in audit_schema.h). */
```

### Change 2: `tknorm.zig` — add a non-zero `case_id` test variant

Add a test case verifying that two agent requests with identical content but
different non-zero `case_id` values hash the same:

```zig
test "an agent request's hash ignores scope.case_id" {
    const base = agentFixture();
    var different_case = agentFixture();
    // The base fixture has case_id = 0 (from zeroed TkEvent).
    // Set a non-zero case_id in the body's scope.
    different_case.body.agent_request.scope.case_id = 0xDEAD_BEEF;
    try std.testing.expectEqual(eventHash(&base), eventHash(&different_case));
}
```

### Change 3: Update audit doc

Move SEC-22 from "Open — need an owner decision" to "Resolved" in
`doc/execution/audits/stories/V2.10.S14-security-audit.md` with a note
pointing to this plan.

## Verification

1. **Unit tests pass**: `just build-tk && just test-unit-tk` — verify the new
   `case_id` test passes and all existing tests (padding test, identity test,
   payment test, policy-update test) still pass.
2. **Integration lane**: `just test-integration-tk` — verify the investment
   workflow and all other integration tests still pass. The hash change is
   content-only; it should not affect any downstream behavior since dedup
   was already content-based for payments and policy-updates.
3. **No behavioral change for valid traffic**: In all shipped topologies,
   `case_id` in agent-request bodies is 0 (set by the producer fixtures).
   The hash is identical to the current hash for valid traffic. Only requests
   with a non-zero body `case_id` would see a hash change — and those should
   already be deduplicating on content.

## Risk assessment

- **Very low risk**: The change is one line of code (`canon.scope.case_id = 0UL`)
  plus one test case. No logic change in `AFTER_FRAG`, no counter changes,
  no schema changes.
- **No behavioral change for valid traffic**: All in-repo agent-request fixtures
  have `case_id = 0` in the body scope. The hash is identical to the current
  hash.
- **Dedup becomes more aggressive, not less**: The same content is now deduped
  across case boundaries. This is the intended semantic — dedup on content,
  not on routing metadata.
- **Audit replay unchanged**: Replay substitutes captured results; the hash
  is only used for dedup and audit chain integrity, both of which are
  content-addressed.
