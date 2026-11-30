# SEC-23 — Decision-level gaps in tkpoly

## Problem

SEC-17 was partially remediated (deny-by-default for unknown kinds), but three
related gaps remain in `tk_policy_stem.c` lines 148-167 and 296-302:

**1. Incoming `DENY` / `REQUIRE_APPROVAL` verdict is overwritten.**

`tkpoly_after_frag` (line 456) unconditionally overwrites `msg->decision` for
every outcome except `POLICY_MALFORMED_DROP`:

```c
if (outcome != (uint8_t)POLICY_MALFORMED_DROP) {
    msg->decision = outcome;   // erases any prior DENY / REQUIRE_APPROVAL
```

If a prior tile had stamped `POLICY_DENY` or `POLICY_REQUIRE_APPROVAL`,
`tkpoly` would overwrite it with its own `POLICY_ALLOW`.

**2. `tkpoly` does not re-check that amount > 0 or validate currency.**

`tkpoly_payment_helper` (line 170-181) only checks `amount_cents > policy_limit_cents`.
It does not verify the amount is positive or the currency is valid. A corrupt or
adversarial event with `amount_cents <= 0` or non-USD currency passes through.

**3. `POLICY_ALLOW = 0` collides with the unset decision state.**

`POLICY_ALLOW = 0` (audit_schema.h:65), and `tkings` stamps
`ev->decision = (uint8_t)POLICY_ALLOW` (line 105). So `decision == 0` is
ambiguous — it means both "no tile has decided yet" and "this event was allowed."
The `decided_by` field disambiguates at read time, but the value itself carries
no semantic weight and creates accidental aliasing.

### Why these are Low severity (pre-existing safeguards)

The audit marks these Low because the upstream chain prevents actual harm:

- `tkings` (line 105) frames every event with `decision = POLICY_ALLOW` and
  validates `kind` before events reach `tknorm`.
- `tknorm` rejects unknown kinds, non-USD currency, and `amount <= 0` in
  `tknorm_event_valid` — it stamps `POLICY_MALFORMED_DROP` for these, which
  `tkpoly` preserves (line 442-443).
- `tknorm` currently only stamps `POLICY_MALFORMED_DROP`, never `DENY` or
  `REQUIRE_APPROVAL`. So there is no intermediate verdict for `tkpoly` to
  overwrite.
- Pipeline ordering guarantees `tkings` always stamps `POLICY_ALLOW` before any
  consumer sees the event. The "unset" and "allowed" states are never ambiguous
  within the pipeline flow.

## Industry Standard

Financial policy engines use explicit, non-zero sentinel values for decisions.
`POLICY_ALLOW = 0` creating an alias with the unset state violates the principle
that every bit pattern should have a unique semantic meaning — this is standard
defensive coding practice (e.g., C errno values, POSIX error codes, gRPC status
codes all avoid 0-as-success when 0 means "nothing happened").

Guarding against overwriting a prior `DENY` verdict is also standard defense-in-depth:
each policy tile should preserve decisions made by upstream tiles unless it
explicitly supersedes them.

Re-checking critical constraints (amount > 0) at each policy boundary is standard
defense-in-depth for financial systems. The normalization layer is the primary
gate; the policy layer is the secondary gate.

## Decisions (2026-11-30)

Resolved with the policy owner while implementing this plan:

- **D1 — Gap 1 covers every restrictive verdict.** tkpoly preserves an
  upstream `DENY`, `REQUIRE_APPROVAL`, `ESCALATE` or `REQUIRE_MORE_EVIDENCE`;
  no upstream non-allow verdict can be downgraded to `ALLOW`.
- **D2 — Gap 2 covers amount and currency.** tkpoly denies a payment whose
  amount is `<= 0` or whose currency is not a supported currency.
- **D3 — Currency is an enum, on the wire too.** `currency[3]` (ISO bytes)
  becomes a one-byte `TkCurrency` code in `TkEventPayment` and
  `TkEventPolicyUpdate`; `TK_EVENT_WIRE_VERSION` goes to 2; `event_hash`
  folds in the one-byte code.
- **D4 — Supported currencies: USD, EUR, HKD, CAD, GBP**, and the list must
  stay open: adding JPY or CNY later is one entry in the C list plus the
  matching Zig tag, and nothing else is sized by hand.
- **D5 — Per-currency limits.** tkpoly holds one limit per currency; a policy
  update creates, updates or deletes the limit of its own currency. There is
  no FX in tkpoly.
- **D6 — CNC app region grows to 16 slots** (128 bytes, one named constant)
  so tkpoly can publish one limit gauge per currency.
- **D7 — One currency enum across the code**: the spine (C and Zig), the
  payment-pipeline runtime, the portfolio schema and the consumer-money cards
  all use it.

## Recommended fix

Gap 1 and Gap 2 are code-level defensive additions. Gap 3 stays deferred as
a policy-level migration decision (see below). D3-D7 are the currency
migration Gap 2's currency check needs.

### Gap 1: Preserve an upstream restrictive verdict

In `tkpoly_after_frag`, before any kind branch:

```c
int const preserved = tkpoly_upstream_verdict_preserved(msg->decision);
```

`tkpoly_upstream_verdict_preserved` is true for `DENY`, `REQUIRE_APPROVAL`,
`ESCALATE` and `REQUIRE_MORE_EVIDENCE`. A preserved event:

- keeps its `decision` and `decided_by` (tkpoly stamps neither);
- runs no helper, so a preserved policy update never changes the policy
  tkpoly holds and leaves `result`/`applied_version` as tkings zeroed them;
- moves none of tkpoly's own decision counters (`allowed`, `denied`,
  `policy_updates_applied`, `policy_updates_denied`);
- is never flagged for dispatch, is published on the audit path, and counts
  toward `processed` (the event gate).

The check runs before the kind branches (not just before the decision
stamp) so a preserved policy update cannot mutate policy state.

### Gap 2: Secondary amount and currency gate

Payment precedence becomes:

malformed > duplicate > invalid currency > no policy for that currency >
amount <= 0 > high-amount (signed, against that currency's limit).

Every new branch returns `POLICY_DENY`. tknorm stays the primary gate.

### Currency enum (D3, D4, D7)

**C — `src/tickoni/c_abi/shim/tk_currency.h`**, included by
`tk_event_wire.h`:

```c
#define TK_CURRENCY_LIST(X) \
    X(USD, 1) X(EUR, 2) X(HKD, 3) X(CAD, 4) X(GBP, 5)
```

generates `TK_CURRENCY_<ISO>`, `TK_CURRENCY_CNT` (one past the last code)
and `tk_currency_valid(code)`. `TK_CURRENCY_NONE = 0` is never valid, so a
zeroed field fails closed. Codes are wire and hash values: append only,
never renumber or reuse.

**Zig — `src/tickoni/schema/currency/currency.zig`** (module `currency`):
`Currency = enum(u8)` whose tag values come from the translated C constants,
with a comptime assertion that it lists exactly `TK_CURRENCY_CNT - 1`
currencies. `isoCode()` derives the ISO code from the tag name,
`fromIsoCode()` parses one, `fromWire()` validates a wire byte, `count` and
`all` size and iterate per-currency state. Zig 0.18 has no declaration
reflection, so the Zig tag list is written out; the assertion turns a missed
tag into a build error.

Adding a currency: one `X(...)` entry in `tk_currency.h` and one tag in
`currency.zig`. tkpoly's arrays, CNC gauges, supervisor snapshot and the
per-currency tests are all sized from the count.

**Consumers moved onto the enum:**

- wire: `TkEventPayment.currency`, `TkEventPolicyUpdate.currency` (u8);
  `malformed` stays at offset 15 and `result` at 17;
- tknorm: `tk_currency_valid` replaces the `"USD"` compare for both kinds;
  hashes the one-byte code;
- tkpoly: as below;
- `tiles/payment_pipeline` `RawPayment.currency: Currency`, its hash and
  framing check;
- `schema/portfolio` `Currency` re-exports the shared enum;
- `schema/consumer_money` `MoneyProposalCard.currency` and
  `PaymentProposalUpdate.currency` become `Currency`; ISO text appears only at
  the JSON/contract boundary via `isoCode()` / `fromIsoCode()`;
- tests and harness builders.

### Per-currency policy in tkpoly (D5)

- Context: `policy_present[TK_CURRENCY_CNT]`,
  `policy_limit_cents[TK_CURRENCY_CNT]` indexed by currency code (slot 0
  unused). `policy_version` stays one global counter.
- Policy update precedence: malformed > duplicate > invalid currency
  (`TK_POLICY_RESULT_DENIED_CURRENCY`, new result code 6) > actor role >
  state of *that currency's* policy.
- Payment: looks up the present flag and limit of its own currency.

### CNC gauges (D6)

- `src/tickoni/c_abi/shim/tk_cnc_app.h`: `TK_CNC_APP_SLOT_CNT = 16`,
  `TK_CNC_APP_SZ = 128`. `topob.c` creates every tile CNC with it;
  `cnc_counters.app_counter_cap` reads it.
- tkpoly slots: 0 allowed, 1 denied, 2 updates applied, 3 updates denied,
  4 policy version, `5 + (code - 1)` limit of currency `code`. A currency's
  policy is present iff its limit gauge is nonzero (tknorm requires a
  create/update limit > 0). A static assert keeps the slots within the region.
- `tile_registry.CounterSchemaEntry` gains `lane` (the currency index);
  tkpoly's limit entries are generated per currency; the supervisor snapshot
  holds `policy_limit_cents: [currency.count]u64` and `policyPresent(c)`.
  The separate `policy_present` gauge is removed.

### Gap 3: Defer POLICY_ALLOW enum change (policy-level decision)

Changing `POLICY_ALLOW = 0` to `POLICY_ALLOW = 1` (and shifting all other
values by +1) cascades through:

- `audit_schema.h` (C enum definition)
- `tk_event_wire.h` (TkEvent.decision field, wire format)
- `audit.zig` (Zig FFI re-export via translate-c)
- `tkpoly.zig` (Zig policyOutcome function)
- `tk_normalize_stem.c` (POLICY_ALLOW usage in decision stamping)
- `tk_ingest_stem.c` (POLICY_ALLOW usage in tkings_after_frag)
- `tk_disp_stem.c` (POLICY_ALLOW comparison)
- `tk_audit_stem.c` (POLICY_ALLOW comparison)
- All unit tests referencing specific POLICY_* values
- Any wire-format consumers (CaseOps UI, tkgate fixtures)

This is a significant migration that requires:
1. Explicit policy approval (AGENTS.md reserves this for the policy owner)
2. Wire-format version bump (breaking change for external consumers)
3. Full audit of all consumers that compare `decision == 0` or `decision == 1`
4. Schema version migration for any stored audit records

**Recommendation: defer.** Pipeline ordering prevents the ambiguity in practice.
When the enum change is eventually approved, it can be done as a dedicated
migration story with a wire-format version bump.

### Tests

**`src/tickoni/test/unit/test_tkpoly_during_frag.c`** (real AFTER_FRAG):

1. Each of the four restrictive verdicts, on a payment, an agent request and
   an unknown kind, is preserved with its upstream attribution, counted
   neither allowed nor denied, never dispatched, published on the audit path
   and counted in `processed`; a preserved duplicate keeps the verdict.
2. A preserved policy update changes no policy state and no update counter.
3. An upstream `ALLOW` is still decided by tkpoly (not preserved).
4. A payment with amount `0`, `-1`, `INT64_MIN` is denied with a policy
   present; currency `NONE`, `TK_CURRENCY_CNT` and `0xff` are denied.
5. Per-currency policy: a USD limit does not authorize a EUR payment; each
   supported currency's payment is decided against its own limit; deleting
   one currency's policy leaves the others; a policy update with an invalid
   currency is denied with `DENIED_CURRENCY` and changes nothing; the CNC
   gauges carry each currency's limit at its slot.

**`src/tickoni/c_abi/tkpoly.zig`**: `paymentOutcome` and
`policyUpdateOutcome` cases for amount `<= 0`, every supported currency,
invalid currency codes, and precedence; the preserved-verdict predicate over
every `PolicyOutcome`.

**`src/tickoni/schema/currency/currency.zig`**: C/Zig parity, ISO round trip
for every currency, rejection of unknown ISO codes and wire bytes.

**`src/tickoni/c_abi/tknorm.zig`**: every supported currency is valid for a
payment and a policy update; `NONE` / out-of-range codes are invalid; the
hand-computed `event_hash` uses the one-byte code.

**Integration (`test_tile_tkpoly.zig`)**: per-currency limits through the
real spine and the supervisor snapshot.

### Verification

1. **Unit tests**: `just build-tk && just test-unit-tk`.
2. **Integration lane**: `just test-integration-tk` (check the new tests ran:
   steps are chained).
3. **Sanitizer**: `just test-unit-tk --sanitizer` if the recipe supports it.

## Risk assessment

- **Gap 1 / Gap 2**: no behavior change for well-formed events.
- **Wire v2 / hash**: breaking for any stored v1 event or capsule; audit
  fixtures and hand-computed hashes are regenerated.
- **CNC 128 B**: every tile's CNC object grows by 64 bytes.
- **CNC tkpoly layout**: `policy_version` moves from slot 5 to 4 and
  `policy_present` is replaced by the per-currency limits; readers go through
  `tile_registry`, so the supervisor snapshot is the contract.
- **Gap 3**: deferred.
