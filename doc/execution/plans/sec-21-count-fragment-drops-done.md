# SEC-21 — Count malformed fragment drops in DURING_FRAG early returns

## Problem

Six stem tiles return early from `DURING_FRAG` on validation failures, leaving `stage_valid = 0` so `AFTER_FRAG` never sees the fragment and never counts it. This creates silent-drop blind spots in the diagnostic fan-in (`tkdiag`) and CNC counter schema.

### Affected tiles

| Tile | File | Early-return paths in `DURING_FRAG` |
|---|---|---|
| `tkmodl` | `tk_model_stem.c:497-512` | `!sz`, `sz>MTU`, `!wksp`, `!stk_link_in_contains`, `sig!=TK_LINK_SIG_MODEL_REQUEST` |
| `tknorm` | `tk_normalize_stem.c:354-357` | `sig!=TK_LINK_SIG_EVENT`, `!stk_validate_frag`, `!stk_link_in_contains` |
| `tkpoly` | `tk_policy_stem.c:330-337` | `sig!=TK_LINK_SIG_EVENT`, `!stk_validate_frag`, `!stk_link_in_contains` |
| `tkdedu` | `tk_dedu_stem.c:298-301` | `sig!=TK_LINK_SIG_EVENT`, `!stk_validate_frag`, `!stk_link_in_contains` |
| `tkcase` | `tk_case_stem.c:280-282` | `sig!=TK_LINK_SIG_EVENT`, `!stk_validate_frag`, `!stk_link_in_contains` |
| `tkaudt` | `tk_audit_stem.c:624+` | `sig` not in expected set, `sz` out of range, `!stk_link_in_contains` |

### What's already correct

| Tile | Pattern |
|---|---|
| `tkgate` | Sets `stage_valid=1` at line 92, sets `stage_ok=0` on early exit — counted in `AFTER_FRAG` via `wire_invalid` |
| `tkdisp` | Stages everything in `DURING_FRAG`, validates in `AFTER_FRAG` — counted |
| `tkagnt` | Sets `stage_valid=1` on all paths except the very first `in_idx>=ctx->in_cnt` check — `transport_dropped` counts malformed multipart and bad-size requests in `AFTER_FRAG` |
| `tkings` | (not a stem tile in the current codebase; handled through the gate/ingress layer) |

### Impact

- **Security signal blind spots**: Uncounted drops can't trigger anomaly detection in `tkdiag`. An attacker flooding with malformed multipart streams on `tkmodl` or wrong-signature events on the spine would be invisible to the `diag_fragments_rejected` counter.
- **Audit reconciliation gaps**: `published + dropped ≠ expected` when drops are uncaptured.
- **No schema change needed**: The `tile_registry.zig` CNC slots and `diag_fragments_rejected` counter already exist. The fix is to make tiles reach `AFTER_FRAG` so the existing counters fire.

## Recommended fix

**Always stage a verdict in `DURING_FRAG`. Never return early with `stage_valid=0`.**

This is the `tkgate` pattern (proven, tested) and the `tkdisp` pattern (stages first, judges later). It follows the callback contract in `stem_helpers.h` (DURING_FRAG stages, AFTER_FRAG commits) — the contract says "no counters in DURING_FRAG", not "no staging for invalid fragments."

### Pattern

Every tile's `DURING_FRAG` should follow this structure:

```c
static void tile_during_frag(...) {
    ctx->stage_valid = 0;

    /* 1. Size/workspace sanity — stage as invalid, don't return */
    if( FD_UNLIKELY( !sz || sz>MTU || !in->wksp ) ) {
        ctx->stage_valid = 1;   /* will be counted as a drop in AFTER_FRAG */
        return;
    }

    /* 2. Chunk bounds — stage as invalid */
    if( FD_UNLIKELY( !stk_link_in_contains( in, chunk ) ) ) {
        ctx->stage_valid = 1;
        return;
    }

    /* 3. Signature — stage as invalid */
    if( FD_UNLIKELY( sig!=EXPECTED_SIG ) ) {
        ctx->stage_valid = 1;
        return;
    }

    /* 4. Valid fragment — copy and stage for processing */
    memcpy( ctx->stage, stk_link_in_laddr( in, chunk ), sz );
    ctx->stage_valid = 1;
}
```

Then in `AFTER_FRAG`, the existing commit logic already handles `stage_valid` — if it's set, the fragment gets processed or counted.

### Per-tile changes

**tkmodl** (`tk_model_stem.c` lines 497-512):
Replace early returns with `ctx->stage_valid = 1; return;` for the three validation paths (`!sz/sz>MTU/!wksp`, `!stk_link_in_contains`, wrong `sig`). The `AFTER_FRAG` already calls `tk_mp_rx_feed` which returns an error on an invalid staged fragment, and the error path already does `ctx->dropped += 1UL`.

**tknorm** (`tk_normalize_stem.c` lines 354-357):
Replace early returns with staging. Since tknorm stages into `ctx->output_msg`, set `stage_valid=1` and stamp a `POLICY_MALFORMED_DROP` decision so AFTER_FRAG routes it to the audit output and increments `ctx->invalid`.

**tkpoly** (`tk_policy_stem.c` lines 330-337):
Same as tknorm — stage into `ctx->staged_message`, set `stage_valid=1`, stamp `POLICY_MALFORMED_DROP` in decision.

**tkdedu** (`tk_dedu_stem.c` lines 298-301):
Same as tknorm — stage into `ctx->output_msg`, set `stage_valid=1`, stamp `POLICY_MALFORMED_DROP`.

**tkcase** (`tk_case_stem.c` lines 280-282):
Same pattern — stage the event, set `stage_valid=1`, mark as malformed.

**tkaudt** (`tk_audit_stem.c`):
Stage the fragment, set `stage_valid=1`, mark as rejected. After_FRAG already has the rejection counter.

### Verification

1. **Unit tests**: Each tile already has a `test_*_during_frag.c` file. Add test cases for each early-return path that now stages a verdict, verifying `stage_valid=1` after the call and the correct counter increment in `AFTER_FRAG`.
2. **Integration tests**: Run the stem liveness and diagnostic fan-in tests (`test_tile_tkmodl`, `test_tile_tkagnt`, `test_tile_tkdiag`, `stem_liveness.zig`). The `diag_fragments_rejected` counter should now reflect all dropped fragments.
3. **Counter reconciliation**: For any test topology with `event_count` set, verify `published + dropped == event_count` at shutdown.

### Risk assessment

- **Low risk**: Every change is a single `stage_valid = 1;` before the early `return;`. No logic change in `AFTER_FRAG`. The existing counter paths in `AFTER_FRAG` already handle both valid and invalid staged fragments.
- **No schema change**: The CNC slots and `tile_registry.zig` counters already exist. This fix makes them accurate, not new.
- **No behavioral change**: Fragments are still dropped — they just get counted now. Downstream behavior is identical.

## Results

Implemented. Every refusal in DURING_FRAG now stages a drop verdict
(`stage_valid = 1`, `stage_drop = 1`); AFTER_FRAG counts it once, publishes
nothing on the pipeline, and reports it in the `errors` field of the tile's
diagnostic fragment. The only fragment AFTER_FRAG does not count is one
fd_stem abandoned on an overrun. The callback contract in `stem_helpers.h` and
`doc/execution/contribution/tickoni.md` now states this rule.

| Tile | Refusals now counted | Counter | Diagnostic `errors` |
|---|---|---|---|
| `tkmodl` | empty or oversized fragment, chunk out of range, unknown sig, malformed run-end | `dropped` (existing) | `dropped` (existing) |
| `tkagnt` | unknown input, empty or oversized fragment, chunk out of range, wrong sig for the link, malformed run-end | `transport_dropped` (existing) | `mismatched + transport_dropped` (existing, AFTER_CREDIT) |
| `tknorm` | wrong sig, wrong or empty size, chunk out of range | `transport_dropped` (new ctx field) | `invalid + transport_dropped` |
| `tkdedu` | same | `transport_dropped` (new) | `duplicates + transport_dropped` |
| `tkpoly` | same | `transport_dropped` (new) | `denied + transport_dropped` |
| `tkcase` | same | `transport_dropped` (new) | `transport_dropped` (was 0) |
| `tkaudt` | already counted in `rejected` | `rejected` (existing) | now also published on the refusal path |

tkdiag sums `errors` across tiles into `tkdiag_total_errors`.

### Where this differs from the plan text, and why

- **tkagnt was not already correct.** Its DURING_FRAG returned unstaged for an
  unknown input, a zero or oversized fragment, an out-of-range chunk, a wrong
  sig and a malformed run-end; only a wrong-size request was counted. The
  audit's SEC-21 entry listed it. Fixed with the same pattern.
- **tkings is a stem tile** (`tk_ingest_stem.c`); like tkgate it already staged
  every refusal and counted it in `invalid`. No change.
- **Spine drops are not routed to tkaudt as `POLICY_MALFORMED_DROP`.** A
  fragment refused for its transport shape has no readable event: the chunk
  may be outside the dcache, or the bytes may be a different record. A
  synthetic event would carry no valid source, ordinal or offset, so tkaudt
  would refuse it (`source==0`) or stop on an ordinal gap, and tkcase would
  attach it to the capsule. That would change audit, case and replay
  behaviour, which the plan's risk section rules out ("Downstream behavior is
  identical"). The drop is counted in the tile instead, and tknorm's
  `invalid` keeps meaning "malformed events forwarded to tkaudt".
- **tkmodl uses an explicit `stage_drop` flag** rather than feeding the stage
  to `tk_mp_rx_feed`. Feeding a refused fragment could abandon a message in
  progress (an interleave) or be taken as a continuation; the flag counts it
  without touching the reassembler. The unit test proves a message in
  progress is byte-for-byte unchanged by each refusal.
- **No CNC slot changed.** The new counters are reported through the
  diagnostic fragment only, as tkagnt's and tkmodl's drop counters already
  were. `diag_fragments_rejected` is tkdiag's count of diagnostic fragments
  it refused, not of pipeline drops, so it is unaffected; the drops show in
  `tkdiag_total_errors`.
- **Verification 3 (`published + dropped == event_count`)** applies only to
  the tiles that gate on an event count, tkgate and tkings, which already
  satisfy it. The spine tiles, tkmodl and tkagnt stop on the run-end.

### Tests

- `test_tkmodl_during_frag.c`: seven refusal cases, each staged as a drop and
  counted once with a message in progress left unchanged; the
  abandoned-fragment case counts the replacing drop.
- `test_tknorm_during_frag.c`, `test_tkdedu_during_frag.c` (new) and
  `test_tkpoly_during_frag.c` (rewritten: it mirrored the tile logic, now it
  compiles the real tile source) share `test_spine_drop_fixture.h`: six
  refusal cases per tile, the abandoned-fragment case, AFTER_FRAG with
  nothing staged, and the content verdicts (normalize, dedupe, policy
  decision) unchanged after drops.
- `test_tkcase_after_frag.c` and `test_tkagnt_correlation.c`: every refusal
  path staged as a drop and counted once; nothing admitted, attached or
  forwarded.
- A mutation check (tknorm's increment disabled) fails the lane.
- `build-lib/lib/shims.zig` `max_test_run_series` raised from 72 to 80 for the
  two new unit binaries.
- Lanes: `just test-unit-tk`, `just security-sanitize-check-tk`,
  `just test-integration-tk`, `just test-system-tk` and
  `just quality-format-check-tk` pass. The first integration run failed once
  in `test_process_topology.zig` ("a self-exiting tile is reported crashed",
  tkrepl, a tile this change does not touch, timing-dependent); it passed on
  both reruns.
