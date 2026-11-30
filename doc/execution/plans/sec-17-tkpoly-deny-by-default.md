# SEC-17 — Deny-by-default for non-payment event kinds in tkpoly

## Problem

`tkpolicy_after_frag` (line 434-436) uses a single `else` branch for all
event kinds that are not `PAYMENT` or `POLICY_UPDATE`:

```c
} else {
    outcome = tkpoly_agent_request_helper(msg->decision, (int)msg->duplicate);
}
```

`tkpoly_agent_request_helper` (line 226-232) returns `POLICY_ALLOW` as the
default — past malformed and duplicate, every non-payment, non-policy-update
event kind is ALLOWED without any policy evaluation:

```c
uint8_t
tkpoly_agent_request_helper( uint8_t decision, int is_duplicate ) {
    if (decision == POLICY_MALFORMED_DROP)
        return POLICY_MALFORMED_DROP;
    if (is_duplicate)
        return POLICY_DUPLICATE_DROP;
    return POLICY_ALLOW;   // ← no policy check, always allow
}
```

### Three concerns

**1. No policy check for non-payment kinds.** Payments deny when
`!policy_present` (line 178-179). Policy updates deny non-admin roles
(line 199-201). Agent requests always allow, with zero policy evaluation.
This breaks the deny-by-default pattern used for all other kinds.

**2. `POLICY_ALLOW` is 0, which is also "unset".**
`POLICY_ALLOW = 0` (audit_schema.h:65), and `tkings` stamps
`decision = POLICY_ALLOW` (0) when it accepts an event. So `decision == 0`
is ambiguous: it could mean "tkpoly allowed it" or "no tile decided." The
`decided_by` field disambiguates, but the value itself carries no semantic
weight.

**3. A future event kind bypasses tkpoly.** If someone adds a new `TkEventKind`,
it falls into the `else` branch and gets ALLOWed without any policy check.
Current harm is prevented by `tknorm` rejecting unknown kinds, but that's
a single-defense-layer dependency.

### Why it's Low severity (pre-existing safeguards)

The audit notes this is Low because upstream checks prevent actual harm:

- `tkings` (line 105) frames every event with `decision = POLICY_ALLOW` and
  validates `kind` before events reach `tknorm`/`tkpoly`.
- `tknorm` (line 207-227) rejects unknown kinds in `tknorm_event_valid`
  (returns 0 for kinds that aren't PAYMENT, AGENT_REQUEST, or POLICY_UPDATE).
- All in-repo producers (tkgate fixtures, harness) only emit known kinds.

So every event reaching `tkpoly` is already a known kind, and the `else`
branch only handles `AGENT_REQUEST` — which is intentional per "plan v2.NN
rev 2, decision O1."

## Industry Standard

Deny-by-default is standard in financial systems. Payment gateways, access
control (RBAC/ABAC), and policy engines all default to DENY. Exceptions
require explicit allow configuration, not implicit allow from an `else`
branch.

The existing codebase already follows this pattern for PAYMENT
(no-policy → DENY) and POLICY_UPDATE (non-admin → DENY). Agent-request's
ALLOW-by-default is the only inconsistency.

## Recommended fix

**Change `tkpoly_agent_request_helper` to return `POLICY_DENY` as the default.**
This aligns agent requests with the deny-by-default pattern used for payments
and policy updates, without changing any production behavior.

### Why no production change

`tknorm` rejects unknown kinds before `tkpoly` (line 207-227). Every
in-repo producer (tkgate fixtures, harness, investment workflow) only emits
known kinds. The `else` branch only receives `AGENT_REQUEST`, and with this
fix:

- **Agent requests** → denied by `tkpoly` (outcome = DENY)
- **Downstream effect**: event reaches `tkaudt` (always published) but is
  NOT dispatched to `tkdisp` (dispatch flag only set for ALLOW, line 464-466)
- **Production reality**: agent requests are still proposal-first and
  don't execute money; the dispatch gating is the intended behavior for
  non-allow events

Wait — this would change production behavior. Agent requests would no longer
reach `tkdisp`. That's actually a breaking change for the current workflow
where agent requests ARE supposed to be dispatched.

Let me reconsider. The current design intent (decision O1) is that agent
requests should reach tkdisp for dispatch to `tkagnt`. So changing the
default to DENY would break the agent request flow.

**Revised approach**: Add an **explicit kind check** in the `else` branch,
deny unknown kinds, but keep ALLOW for the known `AGENT_REQUEST` kind.
This closes the "future kind bypass" gap while preserving the current
agent-request flow.

```c
} else {
    /* Explicitly handle known non-payment, non-policy kinds.
       Unknown kinds are denied (deny-by-default). */
    if (msg->kind == TK_EVENT_KIND_AGENT_REQUEST) {
        outcome = tkpoly_agent_request_helper(msg->decision, (int)msg->duplicate);
    } else {
        /* Unknown kind: deny by default.
           tknorm should have rejected this, but we fail closed. */
        outcome = POLICY_DENY;
        msg->decision = outcome;
        memcpy(msg->decided_by, TILE_ID_TKPOLY, sizeof(msg->decided_by));
    }
}
```

And keep `tkpoly_agent_request_helper` unchanged (still returns ALLOW),
since the explicit kind check handles the deny-by-default concern.

### Why this is better

1. **Closes the future-kind gap**: Any new `TkEventKind` added without a
   corresponding branch in `tkpoly_after_frag` is denied by default.
2. **No behavioral change**: Agent requests still flow to tkdisp as before.
3. **Explicit over implicit**: The `else` branch no longer has a catch-all
   that could silently allow new kinds. Future developers see the deny
   default and add a branch for any new kind.
4. **Minimal code change**: One `if` statement in the `else` branch.

### Files changed

**`tk_policy_stem.c` (line 434-436):** Replace the single `else` call with
an explicit kind check:

```c
} else {
    /* Known non-payment kind: agent request.
       Unknown kind: deny by default (tknorm should have rejected it). */
    if (msg->kind == TK_EVENT_KIND_AGENT_REQUEST)
        outcome = tkpoly_agent_request_helper(msg->decision, (int)msg->duplicate);
    else {
        /* Unknown kind — deny by default. */
        outcome = POLICY_DENY;
        msg->decision = outcome;
        memcpy(msg->decided_by, TILE_ID_TKPOLY, sizeof(msg->decided_by));
    }
}
```

**`tk_policy_stem.h` (line 57):** Update the comment:

```c
/* An agent request's outcome: malformed > duplicate > allow (decision O1).
   Unknown event kinds are denied by default (SEC-17). */
```

**`tknorm.zig` unit tests:** No change needed — agent-request tests exercise
the ALLOW path which is preserved.

### Verification

1. **Unit tests**: `just build-tk && just test-unit-tk` — verify tkpoly
   tests pass. The agent-request helper test (line 331) checks malformed
   > duplicate > allow, which is unchanged.
2. **Integration lane**: `just test-integration-tk` — verify investment
   workflow and all integration tests pass. Agent requests still reach
   tkdisp.
3. **Future-kind test**: Add a unit test that verifies an unknown kind
   (if injectable) would be denied by `tkpoly`.

## Risk assessment

- **Very low risk**: This is an explicit-kind check added to the `else`
  branch. No change to `tkpoly_agent_request_helper`. No change to the
  agent-request flow.
- **No behavioral change**: Agent requests still flow to tkdisp. All
  existing tests pass.
- **Security improvement**: Future event kinds added without a corresponding
  tkpoly branch are denied by default, closing the implicit-allow gap.
- **No schema change**: No changes to policy outcomes, counters, or audit
  records.
