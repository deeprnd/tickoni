/// Thin Zig wrapper over tk_policy_stem.c — the Firedancer stem tile for tkpoly.
///
/// Exposes the C stem tile's public symbols (run tile descriptor, scratch
/// footprint, field accessors) as extern declarations with Zig-native wrapper
/// functions. This module is the FFI boundary for the tkpoly stem tile.
const std = @import("std");
const stem_run = @import("stem_run.zig");

// ---------------------------------------------------------------------------
// Extern declarations — from c_abi/shim/tk_policy_stem.c
// Link requires tk_policy_stem.c (supervisor shim library).
// ---------------------------------------------------------------------------

/// Opaque handle for fd_topo_run_tile_t. Only shim code knows the real layout.
pub const TopoRunTile = opaque {};

const run_desc = stem_run.RunDescriptor("policy", TopoRunTile);

extern fn tkpoly_tile_scratch_footprint() usize;
extern fn tkpoly_tile_scratch_align() usize;
extern fn tkpoly_set_event_count(event_count: u64) void;
extern fn tkpoly_policy_helper(
    decision: u8,
    is_duplicate: c_int,
    amount_cents: i64,
    policy_limit_cents: i64,
) u8;
extern fn tkpoly_payment_helper(
    decision: u8,
    is_duplicate: c_int,
    amount_cents: i64,
    currency: u8,
    policy_present: c_int,
    policy_limit_cents: i64,
) u8;
extern fn tkpoly_policy_update_helper(
    decision: u8,
    is_duplicate: c_int,
    op: u8,
    actor_role: u8,
    currency: u8,
    policy_present: c_int,
    result: *u8,
) u8;
extern fn tkpoly_upstream_verdict_preserved(decision: u8) c_int;
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8) usize;

// ---------------------------------------------------------------------------
// Public Zig wrappers.
// ---------------------------------------------------------------------------

/// Returns the tile name for tkpoly.
pub fn getPolicyRunName() [*:0]const u8 {
    return run_desc.name();
}

/// Returns a pointer to the TK_POLICY_RUN tile descriptor.
pub fn getPolicyRunTile() ?*TopoRunTile {
    return run_desc.tile();
}

/// Returns the stem run callback pointer.
pub fn getPolicyRun() ?*anyopaque {
    return run_desc.run();
}

/// Returns the scratch align callback pointer.
pub fn getPolicyRunScratchAlign() ?*anyopaque {
    return run_desc.scratchAlign();
}

/// Returns the scratch footprint callback pointer.
pub fn getPolicyRunScratchFootprint() ?*anyopaque {
    return run_desc.scratchFootprint();
}

/// Returns the privileged init callback pointer.
pub fn getPolicyRunPrivilegedInit() ?*anyopaque {
    return run_desc.privilegedInit();
}

/// Returns the unprivileged init callback pointer.
pub fn getPolicyRunUnprivilegedInit() ?*anyopaque {
    return run_desc.unprivilegedInit();
}

/// Returns the scratch footprint (in bytes) for the tkpoly tile.
pub fn policyScratchFootprint() usize {
    return tkpoly_tile_scratch_footprint();
}

/// Returns the alignment (in bytes) of the tkpoly tile's scratch object —
/// the block holding the context and the output message.
pub fn policyScratchAlign() usize {
    return tkpoly_tile_scratch_align();
}

/// Sets the event count for this process.
///
/// This value gates the tile's shutdown when it processes N events.
/// The supervisor and every child must pass the identical value.
pub fn setEventCount(event_count: u64) void {
    tkpoly_set_event_count(event_count);
}

/// Evaluates the preserved tkpoly outcome chain without mutating tile state.
pub fn policyOutcome(
    incoming_decision: u8,
    is_duplicate: bool,
    amount_cents: i64,
    policy_limit_cents: i64,
) u8 {
    return tkpoly_policy_helper(
        incoming_decision,
        @intFromBool(is_duplicate),
        amount_cents,
        policy_limit_cents,
    );
}

/// A payment's outcome under the policy tkpoly holds for its currency:
/// malformed > duplicate > unsupported currency (deny) > no policy for that
/// currency (deny) > amount <= 0 (deny) > high-amount. `currency` is the wire
/// code (TK_CURRENCY_*); `policy_present`/`policy_limit_cents` are that
/// currency's. Mirrors `tkpoly_payment_helper`.
pub fn paymentOutcome(
    incoming_decision: u8,
    is_duplicate: bool,
    amount_cents: i64,
    currency: u8,
    policy_present: bool,
    policy_limit_cents: i64,
) u8 {
    return tkpoly_payment_helper(
        incoming_decision,
        @intFromBool(is_duplicate),
        amount_cents,
        currency,
        @intFromBool(policy_present),
        policy_limit_cents,
    );
}

/// True when tkpoly keeps an upstream verdict instead of deciding: deny,
/// require_approval, escalate or require_more_evidence (SEC-23).
pub fn upstreamVerdictPreserved(decision: u8) bool {
    return tkpoly_upstream_verdict_preserved(decision) != 0;
}

/// tkpoly's CNC app slots (tk_cnc_app.h). The limit gauge of the currency with
/// wire code `c` is at `cnc_slot_limit0 + c - 1`.
pub const cnc_slot_allowed: u8 = audit_mod.TK_CNC_TKPOLY_ALLOWED;
pub const cnc_slot_denied: u8 = audit_mod.TK_CNC_TKPOLY_DENIED;
pub const cnc_slot_updates_applied: u8 = audit_mod.TK_CNC_TKPOLY_UPDATES_APPLIED;
pub const cnc_slot_updates_denied: u8 = audit_mod.TK_CNC_TKPOLY_UPDATES_DENIED;
pub const cnc_slot_policy_version: u8 = audit_mod.TK_CNC_TKPOLY_POLICY_VERSION;
pub const cnc_slot_limit0: u8 = audit_mod.TK_CNC_TKPOLY_LIMIT0;

/// The policy update wire values (shim/tk_event_wire.h), for producers and
/// tests: the kind, the operations, the one authorized role and the results
/// tkpoly stamps.
pub const kind_policy_update: u8 = audit_mod.TK_EVENT_KIND_POLICY_UPDATE;
pub const op_create: u8 = audit_mod.TK_POLICY_OP_CREATE;
pub const op_update: u8 = audit_mod.TK_POLICY_OP_UPDATE;
pub const op_delete: u8 = audit_mod.TK_POLICY_OP_DELETE;
pub const role_admin: u8 = audit_mod.TK_POLICY_ROLE_ADMIN;
pub const result_applied: u8 = audit_mod.TK_POLICY_RESULT_APPLIED;
pub const result_denied_role: u8 = audit_mod.TK_POLICY_RESULT_DENIED_ROLE;
pub const result_denied_exists: u8 = audit_mod.TK_POLICY_RESULT_DENIED_EXISTS;
pub const result_denied_absent: u8 = audit_mod.TK_POLICY_RESULT_DENIED_ABSENT;
pub const result_denied_op: u8 = audit_mod.TK_POLICY_RESULT_DENIED_OP;
pub const result_denied_currency: u8 = audit_mod.TK_POLICY_RESULT_DENIED_CURRENCY;

pub const PolicyUpdateOutcome = struct { outcome: u8, result: u8 };

/// A policy update's outcome and result code: malformed > duplicate >
/// unsupported currency > actor role > state of that currency's policy.
/// Mirrors `tkpoly_policy_update_helper`.
pub fn policyUpdateOutcome(
    incoming_decision: u8,
    is_duplicate: bool,
    op: u8,
    actor_role: u8,
    currency: u8,
    policy_present: bool,
) PolicyUpdateOutcome {
    var result: u8 = 0;
    const outcome = tkpoly_policy_update_helper(
        incoming_decision,
        @intFromBool(is_duplicate),
        op,
        actor_role,
        currency,
        @intFromBool(policy_present),
        &result,
    );
    return .{ .outcome = outcome, .result = result };
}

// ---------------------------------------------------------------------------
// Identity tests — verify the C stem symbols are linked and accessible.
// These are compile-time linkage checks; they do not require a running pipeline.
// ---------------------------------------------------------------------------

test "tkpoly tile identity — name is TILE_ID_TKPOLY" {
    const name = std.mem.sliceTo(run_desc.name(), 0);
    try std.testing.expectEqualStrings("tkpoly", name);
}

test "tkpoly tile identity — run callback is non-null" {
    try std.testing.expect(run_desc.run() != null);
}

test "tkpoly tile identity — scratch callbacks are non-null" {
    try std.testing.expect(run_desc.scratchAlign() != null);
    try std.testing.expect(run_desc.scratchFootprint() != null);
}

test "tkpoly scratch align — describes the context block, not fd_stem's stack scratch" {
    // 16: alignof(tkpoly_ctx_t), which embeds the staged TkEvent (16-aligned
    // by its 16-byte trace_id).
    //
    // 128 (FD_STEM_SCRATCH_ALIGN) here means .scratch_align was wired to the
    // STEM-generated tkpolicy_scratch_align() from fd_stem.c, which describes
    // fd_stem's own stack scratch: a different block from the one
    // .scratch_footprint reserves.  See "Tile Scratch Layout" in
    // doc/execution/contribution/tickoni.md.
    try std.testing.expectEqual(@as(usize, 16), tkpoly_tile_scratch_align());
}

test "tkpoly scratch align — footprint is a whole number of alignment units" {
    // The topology places the object on scratch_align and reserves
    // scratch_footprint bytes; a footprint that is not a multiple of the
    // alignment leaves the next object's offset depending on the slack.
    try std.testing.expectEqual(
        @as(usize, 0),
        tkpoly_tile_scratch_footprint() % tkpoly_tile_scratch_align(),
    );
}

test "tkpoly tile identity — init callbacks are non-null" {
    try std.testing.expect(run_desc.privilegedInit() != null);
    try std.testing.expect(run_desc.unprivilegedInit() != null);
}

test "tkpoly scratch footprint — returns deterministic value > 1" {
    const footprint = tkpoly_tile_scratch_footprint();
    try std.testing.expect(footprint > 1);
    try std.testing.expectEqual(footprint, tkpoly_tile_scratch_footprint());
}

test "tkpoly scratch footprint — topob wrapper matches direct call" {
    const direct = tkpoly_tile_scratch_footprint();
    const via_topob = tk_topob_tickoni_tile_scratch_footprint("tkpoly");
    try std.testing.expectEqual(direct, via_topob);
}

test "tkpoly scratch footprint — fixed across behavior configuration" {
    const footprint = policyScratchFootprint();
    const alignment = policyScratchAlign();

    for ([_]u64{ 0, 1, 32 }) |event_count| {
        setEventCount(event_count);
        try std.testing.expectEqual(footprint, policyScratchFootprint());
        try std.testing.expectEqual(@as(usize, 0), policyScratchFootprint() % alignment);
    }
}

// ---------------------------------------------------------------------------
// P2.4 — Pure policy helper unit tests.
//
// Branch precedence: malformed > duplicate > high-amount.
// High-amount check: signed comparison amount_cents > limit.
// ---------------------------------------------------------------------------

// Import the C enum constants (translate-c from audit_schema.h).
const audit_mod = @import("audit_mod");

const POLICY_ALLOW = audit_mod.POLICY_ALLOW;
const POLICY_DENY = audit_mod.POLICY_DENY;
const POLICY_MALFORMED_DROP = audit_mod.POLICY_MALFORMED_DROP;
const POLICY_DUPLICATE_DROP = audit_mod.POLICY_DUPLICATE_DROP;

test "tkpoly policy helper — malformed-plus-duplicate/high-amount => MALFORMED_DROP" {
    const got = policyOutcome(POLICY_MALFORMED_DROP, true, std.math.maxInt(i64), 1);
    try std.testing.expectEqual(POLICY_MALFORMED_DROP, got);
}

test "tkpoly policy helper — duplicate-plus-high-amount => DUPLICATE_DROP" {
    const got = policyOutcome(POLICY_ALLOW, true, std.math.maxInt(i64), 1);
    try std.testing.expectEqual(POLICY_DUPLICATE_DROP, got);
}

test "tkpoly policy helper — limit-minus-one => ALLOW" {
    const got = policyOutcome(POLICY_ALLOW, false, 49, 50);
    try std.testing.expectEqual(POLICY_ALLOW, got);
}

test "tkpoly policy helper — equality => ALLOW" {
    const got = policyOutcome(POLICY_ALLOW, false, 50, 50);
    try std.testing.expectEqual(POLICY_ALLOW, got);
}

test "tkpoly policy helper — limit-plus-one => DENY" {
    const got = policyOutcome(POLICY_ALLOW, false, 51, 50);
    try std.testing.expectEqual(POLICY_DENY, got);
}

test "tkpoly policy helper — negative amount => signed comparison" {
    // -100 > 50 is false (negative < positive) → ALLOW
    const got = policyOutcome(POLICY_ALLOW, false, -100, 50);
    try std.testing.expectEqual(POLICY_ALLOW, got);
}

test "tkpoly policy helper — negative amount within limit => ALLOW" {
    // -30 > 50 is false → ALLOW
    const got = policyOutcome(POLICY_ALLOW, false, -30, 50);
    try std.testing.expectEqual(POLICY_ALLOW, got);
}

test "tkpoly policy helper — negative limit => deny positive amounts" {
    const got = policyOutcome(POLICY_ALLOW, false, 1, -1);
    try std.testing.expectEqual(POLICY_DENY, got);
}

test "tkpoly policy helper — negative limit + zero amount => DENY" {
    // 0 > -1 is true → DENY (signed comparison)
    const got = policyOutcome(POLICY_ALLOW, false, 0, -1);
    try std.testing.expectEqual(POLICY_DENY, got);
}

test "tkpoly policy helper — signed extrema i64::MIN amount (overflow-safe)" {
    // LLONG_MIN = -9223372036854775808. -amount overflows back to LLONG_MIN in
    // two's complement. LLONG_MIN > 50 is false (it's negative), so ALLOW.
    // This tests that the C code handles the edge case without UB in fixture
    // construction.
    const got = policyOutcome(POLICY_ALLOW, false, std.math.minInt(i64), 50);
    try std.testing.expectEqual(POLICY_ALLOW, got);
}

test "tkpoly policy helper — signed extrema i64::MAX amount => DENY" {
    const got = policyOutcome(POLICY_ALLOW, false, std.math.maxInt(i64), 50);
    try std.testing.expectEqual(POLICY_DENY, got);
}

test "tkpoly policy helper — zero amount with positive limit => ALLOW" {
    const got = policyOutcome(POLICY_ALLOW, false, 0, 100);
    try std.testing.expectEqual(POLICY_ALLOW, got);
}

test "tkpoly policy helper — duplicate overrides deny => DUPLICATE_DROP" {
    const got = policyOutcome(POLICY_DENY, true, 50, 100);
    try std.testing.expectEqual(POLICY_DUPLICATE_DROP, got);
}

extern fn tkpoly_agent_request_helper(decision: u8, is_duplicate: c_int) u8;

test "tkpoly agent-request helper — malformed > duplicate > allow, never an amount denial" {
    const malformed: u8 = 3;
    const duplicate: u8 = 4;
    try std.testing.expectEqual(malformed, tkpoly_agent_request_helper(malformed, 1));
    try std.testing.expectEqual(duplicate, tkpoly_agent_request_helper(0, 1));
    try std.testing.expectEqual(@as(u8, 0), tkpoly_agent_request_helper(0, 0));
}

// ---------------------------------------------------------------------------
// P2.5 — Zig FFI parity: pure Zig policy mirrors the C helper.
//
// policyOutcomeZig() is the retained Zig implementation that must always
// produce the same result as the C helper.  Parity tests cover the same
// cases the C helper was tested above plus a bulk sweep over small
// amounts/limits to catch divergences.
// ---------------------------------------------------------------------------

/// Pure Zig implementation of the tkpoly outcome chain.
/// Branch precedence: malformed > duplicate > high-amount.
/// High-amount check: signed comparison amount_cents > limit,
/// matching the C helper exactly.
pub fn policyOutcomeZig(
    incoming_decision: u8,
    is_duplicate: bool,
    amount_cents: i64,
    policy_limit_cents: i64,
) u8 {
    // Branch precedence: malformed > duplicate > high-amount.
    if (incoming_decision == POLICY_MALFORMED_DROP) return POLICY_MALFORMED_DROP;
    if (is_duplicate) return POLICY_DUPLICATE_DROP;

    if (amount_cents > policy_limit_cents) return POLICY_DENY;
    return POLICY_ALLOW;
}

test "tkpoly FFI parity — malformed-plus-duplicate/high-amount" {
    const c_got = policyOutcome(POLICY_MALFORMED_DROP, true, std.math.maxInt(i64), 1);
    const z_got = policyOutcomeZig(POLICY_MALFORMED_DROP, true, std.math.maxInt(i64), 1);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — duplicate-plus-high-amount" {
    const c_got = policyOutcome(POLICY_ALLOW, true, std.math.maxInt(i64), 1);
    const z_got = policyOutcomeZig(POLICY_ALLOW, true, std.math.maxInt(i64), 1);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — limit-minus-one" {
    const c_got = policyOutcome(POLICY_ALLOW, false, 49, 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, 49, 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — equality" {
    const c_got = policyOutcome(POLICY_ALLOW, false, 50, 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, 50, 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — limit-plus-one" {
    const c_got = policyOutcome(POLICY_ALLOW, false, 51, 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, 51, 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — negative amount exceeds limit" {
    const c_got = policyOutcome(POLICY_ALLOW, false, -100, 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, -100, 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — negative amount within limit" {
    const c_got = policyOutcome(POLICY_ALLOW, false, -30, 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, -30, 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — negative limit" {
    const c_got = policyOutcome(POLICY_ALLOW, false, 1, -1);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, 1, -1);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — negative limit + zero amount" {
    const c_got = policyOutcome(POLICY_ALLOW, false, 0, -1);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, 0, -1);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — signed extrema i64::MIN" {
    const c_got = policyOutcome(POLICY_ALLOW, false, std.math.minInt(i64), 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, std.math.minInt(i64), 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — signed extrema i64::MAX" {
    const c_got = policyOutcome(POLICY_ALLOW, false, std.math.maxInt(i64), 50);
    const z_got = policyOutcomeZig(POLICY_ALLOW, false, std.math.maxInt(i64), 50);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — duplicate overrides deny" {
    const c_got = policyOutcome(POLICY_DENY, true, 50, 100);
    const z_got = policyOutcomeZig(POLICY_DENY, true, 50, 100);
    try std.testing.expectEqual(c_got, z_got);
}

test "tkpoly FFI parity — bulk sweep (amount, limit)" {
    // Exhaustive sweep over small amounts and limits to catch boundary
    // divergences between C and Zig implementations.
    for ([_]i64{ -10, -5, -2, -1, 0, 1, 2, 5, 10 }) |amt| {
        for ([_]i64{ -2, -1, 0, 1, 2, 5, 10, 50 }) |lim| {
            const c_got = policyOutcome(POLICY_ALLOW, false, amt, lim);
            const z_got = policyOutcomeZig(POLICY_ALLOW, false, amt, lim);
            try std.testing.expectEqual(c_got, z_got);
        }
    }
}

// ---------------------------------------------------------------------------
// Policy CRUD (plans/v2.NN-sXX-tkpoly-policy-crud.md)
// ---------------------------------------------------------------------------

const OP_CREATE = op_create;
const OP_UPDATE = op_update;
const OP_DELETE = op_delete;
const ROLE_ADMIN = role_admin;
const RESULT_APPLIED = result_applied;
const RESULT_ROLE = result_denied_role;
const RESULT_EXISTS = result_denied_exists;
const RESULT_ABSENT = result_denied_absent;
const RESULT_CURRENCY = result_denied_currency;

// Currency wire codes (tk_currency.h). The supported set is 1 ..
// TK_CURRENCY_CNT-1; NONE and anything at or past CNT is unsupported.
const USD: u8 = audit_mod.TK_CURRENCY_USD;
const CURRENCY_NONE: u8 = audit_mod.TK_CURRENCY_NONE;
const CURRENCY_CNT: u8 = audit_mod.TK_CURRENCY_CNT;
const unsupported_currencies = [_]u8{ CURRENCY_NONE, CURRENCY_CNT, CURRENCY_CNT + 1, 0xff };

test "tkpoly payment: no policy denies, whatever the amount" {
    try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, 1, USD, false, 0));
    try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, 1, USD, false, std.math.maxInt(i64)));
}

test "tkpoly payment: malformed and duplicate keep precedence over a missing policy" {
    try std.testing.expectEqual(POLICY_MALFORMED_DROP, paymentOutcome(POLICY_MALFORMED_DROP, true, 1, USD, false, 0));
    try std.testing.expectEqual(POLICY_DUPLICATE_DROP, paymentOutcome(POLICY_ALLOW, true, 1, USD, false, 0));
}

test "tkpoly payment: with a policy the signed limit decides, equality allows" {
    try std.testing.expectEqual(POLICY_ALLOW, paymentOutcome(POLICY_ALLOW, false, 1_000, USD, true, 1_000));
    try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, 1_001, USD, true, 1_000));
}

test "tkpoly policy update: only the admin role changes the policy" {
    for ([_]u8{ 0, 2, 255 }) |role| {
        const got = policyUpdateOutcome(POLICY_ALLOW, false, OP_CREATE, role, USD, false);
        try std.testing.expectEqual(POLICY_DENY, got.outcome);
        try std.testing.expectEqual(RESULT_ROLE, got.result);
    }
    const ok = policyUpdateOutcome(POLICY_ALLOW, false, OP_CREATE, ROLE_ADMIN, USD, false);
    try std.testing.expectEqual(POLICY_ALLOW, ok.outcome);
    try std.testing.expectEqual(RESULT_APPLIED, ok.result);
}

test "tkpoly policy update: create needs no policy, update and delete need one" {
    const create_present = policyUpdateOutcome(POLICY_ALLOW, false, OP_CREATE, ROLE_ADMIN, USD, true);
    try std.testing.expectEqual(POLICY_DENY, create_present.outcome);
    try std.testing.expectEqual(RESULT_EXISTS, create_present.result);
    for ([_]u8{ OP_UPDATE, OP_DELETE }) |op| {
        const absent = policyUpdateOutcome(POLICY_ALLOW, false, op, ROLE_ADMIN, USD, false);
        try std.testing.expectEqual(POLICY_DENY, absent.outcome);
        try std.testing.expectEqual(RESULT_ABSENT, absent.result);
        const present = policyUpdateOutcome(POLICY_ALLOW, false, op, ROLE_ADMIN, USD, true);
        try std.testing.expectEqual(POLICY_ALLOW, present.outcome);
        try std.testing.expectEqual(RESULT_APPLIED, present.result);
    }
}

test "tkpoly policy update: malformed and duplicate precede the role check and apply nothing" {
    const malformed = policyUpdateOutcome(POLICY_MALFORMED_DROP, true, OP_CREATE, 0, USD, false);
    try std.testing.expectEqual(POLICY_MALFORMED_DROP, malformed.outcome);
    try std.testing.expectEqual(@as(u8, 0), malformed.result);
    const duplicate = policyUpdateOutcome(POLICY_ALLOW, true, OP_CREATE, ROLE_ADMIN, USD, false);
    try std.testing.expectEqual(POLICY_DUPLICATE_DROP, duplicate.outcome);
    try std.testing.expectEqual(@as(u8, 0), duplicate.result);
}

test "tkpoly policy update: an unknown operation is denied, never applied" {
    const got = policyUpdateOutcome(POLICY_ALLOW, false, 0, ROLE_ADMIN, USD, true);
    try std.testing.expectEqual(POLICY_DENY, got.outcome);
    try std.testing.expectEqual(result_denied_op, got.result);
}

// ---------------------------------------------------------------------------
// SEC-23 — upstream verdicts, amount and currency (plans/sec-23-tkpoly-decision-gaps.md)
// ---------------------------------------------------------------------------

test "SEC-23 payment: a non-positive amount is denied even within a present policy" {
    for ([_]i64{ 0, -1, -100, std.math.minInt(i64) }) |amount| {
        try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, amount, USD, true, 1_000));
        // A limit no amount can exceed changes nothing.
        try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, amount, USD, true, std.math.maxInt(i64)));
    }
    // The smallest positive amount is still decided by the limit.
    try std.testing.expectEqual(POLICY_ALLOW, paymentOutcome(POLICY_ALLOW, false, 1, USD, true, 1_000));
}

test "SEC-23 payment: every supported currency is decided by its own limit" {
    var code: u8 = 1;
    while (code < CURRENCY_CNT) : (code += 1) {
        try std.testing.expectEqual(POLICY_ALLOW, paymentOutcome(POLICY_ALLOW, false, 500, code, true, 500));
        try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, 501, code, true, 500));
        try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, 1, code, false, 0));
    }
}

test "SEC-23 payment: an unsupported currency is denied even with a policy present" {
    for (unsupported_currencies) |code| {
        try std.testing.expectEqual(POLICY_DENY, paymentOutcome(POLICY_ALLOW, false, 1, code, true, std.math.maxInt(i64)));
    }
}

test "SEC-23 payment: malformed and duplicate precede the currency and amount checks" {
    for (unsupported_currencies) |code| {
        try std.testing.expectEqual(POLICY_MALFORMED_DROP, paymentOutcome(POLICY_MALFORMED_DROP, true, 0, code, false, 0));
        try std.testing.expectEqual(POLICY_DUPLICATE_DROP, paymentOutcome(POLICY_ALLOW, true, 0, code, false, 0));
    }
    try std.testing.expectEqual(POLICY_DUPLICATE_DROP, paymentOutcome(POLICY_ALLOW, true, -1, USD, true, 1_000));
}

test "SEC-23 policy update: an unsupported currency is denied with DENIED_CURRENCY, before the role" {
    for (unsupported_currencies) |code| {
        for ([_]u8{ OP_CREATE, OP_UPDATE, OP_DELETE }) |op| {
            const admin = policyUpdateOutcome(POLICY_ALLOW, false, op, ROLE_ADMIN, code, false);
            try std.testing.expectEqual(POLICY_DENY, admin.outcome);
            try std.testing.expectEqual(RESULT_CURRENCY, admin.result);
            const other = policyUpdateOutcome(POLICY_ALLOW, false, op, 0, code, true);
            try std.testing.expectEqual(POLICY_DENY, other.outcome);
            try std.testing.expectEqual(RESULT_CURRENCY, other.result);
        }
        const malformed = policyUpdateOutcome(POLICY_MALFORMED_DROP, false, OP_CREATE, ROLE_ADMIN, code, false);
        try std.testing.expectEqual(POLICY_MALFORMED_DROP, malformed.outcome);
        try std.testing.expectEqual(@as(u8, 0), malformed.result);
        const duplicate = policyUpdateOutcome(POLICY_ALLOW, true, OP_CREATE, ROLE_ADMIN, code, false);
        try std.testing.expectEqual(POLICY_DUPLICATE_DROP, duplicate.outcome);
        try std.testing.expectEqual(@as(u8, 0), duplicate.result);
    }
}

test "SEC-23 policy update: every supported currency can be created, updated and deleted" {
    var code: u8 = 1;
    while (code < CURRENCY_CNT) : (code += 1) {
        try std.testing.expectEqual(RESULT_APPLIED, policyUpdateOutcome(POLICY_ALLOW, false, OP_CREATE, ROLE_ADMIN, code, false).result);
        try std.testing.expectEqual(RESULT_EXISTS, policyUpdateOutcome(POLICY_ALLOW, false, OP_CREATE, ROLE_ADMIN, code, true).result);
        try std.testing.expectEqual(RESULT_APPLIED, policyUpdateOutcome(POLICY_ALLOW, false, OP_UPDATE, ROLE_ADMIN, code, true).result);
        try std.testing.expectEqual(RESULT_APPLIED, policyUpdateOutcome(POLICY_ALLOW, false, OP_DELETE, ROLE_ADMIN, code, true).result);
        try std.testing.expectEqual(RESULT_ABSENT, policyUpdateOutcome(POLICY_ALLOW, false, OP_DELETE, ROLE_ADMIN, code, false).result);
    }
}

test "SEC-23 preserved verdicts: exactly the four restrictive outcomes" {
    var d: u16 = 0;
    while (d <= 0xff) : (d += 1) {
        const decision: u8 = @intCast(d);
        const want = decision == audit_mod.POLICY_DENY or
            decision == audit_mod.POLICY_REQUIRE_APPROVAL or
            decision == audit_mod.POLICY_ESCALATE or
            decision == audit_mod.POLICY_REQUIRE_MORE_EVIDENCE;
        try std.testing.expectEqual(want, upstreamVerdictPreserved(decision));
    }
    try std.testing.expect(!upstreamVerdictPreserved(POLICY_ALLOW));
    try std.testing.expect(!upstreamVerdictPreserved(POLICY_MALFORMED_DROP));
    try std.testing.expect(!upstreamVerdictPreserved(POLICY_DUPLICATE_DROP));
}

test "SEC-23 CNC: one limit gauge per currency fits the app region" {
    try std.testing.expectEqual(@as(u8, 4), cnc_slot_policy_version);
    try std.testing.expectEqual(@as(u8, 5), cnc_slot_limit0);
    try std.testing.expect(@as(usize, cnc_slot_limit0) + (CURRENCY_CNT - 1) <= audit_mod.TK_CNC_APP_SLOT_CNT);
}
