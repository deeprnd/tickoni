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

extern fn tkpoly_tile_scratch_footprint(event_count: u64) usize;
extern fn tkpoly_tile_scratch_align() usize;
extern fn tkpoly_order_precheck(
    decision: u8,
    is_duplicate: c_int,
    o: *const audit_mod.TkEventOrderIntent,
    policy_present: c_int,
    max_order_notional_cents: i64,
    failed_scope: *u8,
) u8;
extern fn tkpoly_order_exposure(
    o: *const audit_mod.TkEventOrderIntent,
    exposure: *const audit_mod.TkPortExposureMsg,
    run_ticker_buys_cents: i64,
    run_sector_buys_cents: i64,
    max_ticker_bps: u16,
    max_sector_bps: u16,
    failed_scope: *u8,
    ticker_post_cents: *i64,
    sector_post_cents: *i64,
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
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8, event_count: u64) usize;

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
    return tkpoly_tile_scratch_footprint(0);
}

/// Returns the alignment (in bytes) of the tkpoly tile's scratch object —
/// the block holding the context and the output message.
pub fn policyScratchAlign() usize {
    return tkpoly_tile_scratch_align();
}

pub const OrderOutcome = struct { outcome: u8, failed_scope: u8 };

/// An order intent's precheck under the policy tkpoly holds for its currency:
/// malformed > duplicate > unsupported currency or no policy (deny, scope
/// POLICY) > notional <= 0 or above the per-order limit (deny, scope
/// NOTIONAL_PER_ORDER) > allow. Mirrors `tkpoly_order_precheck`.
pub fn orderPrecheck(
    incoming_decision: u8,
    is_duplicate: bool,
    intent: *const audit_mod.TkEventOrderIntent,
    policy_present: bool,
    max_order_notional_cents: i64,
) OrderOutcome {
    var scope: u8 = 0;
    const outcome = tkpoly_order_precheck(incoming_decision, @intFromBool(is_duplicate), intent, @intFromBool(policy_present), max_order_notional_cents, &scope);
    return .{ .outcome = outcome, .failed_scope = scope };
}

pub const ExposureOutcome = struct { outcome: u8, failed_scope: u8, ticker_post_cents: i64, sector_post_cents: i64 };

/// A buy's concentration check on tkport's reply. Mirrors
/// `tkpoly_order_exposure`.
pub fn orderExposure(
    intent: *const audit_mod.TkEventOrderIntent,
    exposure: *const audit_mod.TkPortExposureMsg,
    run_ticker_buys_cents: i64,
    run_sector_buys_cents: i64,
    max_ticker_bps: u16,
    max_sector_bps: u16,
) ExposureOutcome {
    var out: ExposureOutcome = .{ .outcome = 0, .failed_scope = 0, .ticker_post_cents = 0, .sector_post_cents = 0 };
    out.outcome = tkpoly_order_exposure(intent, exposure, run_ticker_buys_cents, run_sector_buys_cents, max_ticker_bps, max_sector_bps, &out.failed_scope, &out.ticker_post_cents, &out.sector_post_cents);
    return out;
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
/// tests: the kind, the operations, the one role authorized to change the
/// policy (an event-level TkEvent.actor_role) and the results tkpoly stamps.
pub const kind_policy_update: u8 = audit_mod.TK_EVENT_KIND_POLICY_UPDATE;
/// The order intent wire values: the kind and its sides.
pub const kind_order_intent: u8 = audit_mod.TK_EVENT_KIND_ORDER_INTENT;
/// The agent tier update kind: only `role_admin` may change tkagnt's tier.
pub const kind_agent_tier_update: u8 = audit_mod.TK_EVENT_KIND_AGENT_TIER_UPDATE;
pub const side_buy: u8 = audit_mod.TK_ORDER_SIDE_BUY;
pub const side_sell: u8 = audit_mod.TK_ORDER_SIDE_SELL;
pub const op_create: u8 = audit_mod.TK_POLICY_OP_CREATE;
pub const op_update: u8 = audit_mod.TK_POLICY_OP_UPDATE;
pub const op_delete: u8 = audit_mod.TK_POLICY_OP_DELETE;
pub const role_admin: u8 = audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN;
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
        tkpoly_tile_scratch_footprint(0) % tkpoly_tile_scratch_align(),
    );
}

test "tkpoly tile identity — init callbacks are non-null" {
    try std.testing.expect(run_desc.privilegedInit() != null);
    try std.testing.expect(run_desc.unprivilegedInit() != null);
}

test "tkpoly scratch footprint — returns deterministic value > 1" {
    const footprint = tkpoly_tile_scratch_footprint(0);
    try std.testing.expect(footprint > 1);
    try std.testing.expectEqual(footprint, tkpoly_tile_scratch_footprint(0));
}

test "tkpoly scratch footprint — topob wrapper matches direct call" {
    const direct = tkpoly_tile_scratch_footprint(0);
    const via_topob = tk_topob_tickoni_tile_scratch_footprint("tkpoly", 0);
    try std.testing.expectEqual(direct, via_topob);
}

test "tkpoly scratch footprint — fixed across behavior configuration" {
    const footprint = policyScratchFootprint();
    const alignment = policyScratchAlign();

    for ([_]u64{ 0, 1, 32 }) |event_count| {
        try std.testing.expectEqual(footprint, tkpoly_tile_scratch_footprint(event_count));
        try std.testing.expectEqual(@as(usize, 0), tkpoly_tile_scratch_footprint(event_count) % alignment);
    }
}

// ---------------------------------------------------------------------------
// Pure decision helper unit tests (order intent, agent request, policy update).
// ---------------------------------------------------------------------------

// Import the C enum constants (translate-c from audit_schema.h).
const audit_mod = @import("audit_mod");

const POLICY_ALLOW = audit_mod.POLICY_ALLOW;
const POLICY_DENY = audit_mod.POLICY_DENY;
const POLICY_MALFORMED_DROP = audit_mod.POLICY_MALFORMED_DROP;
const POLICY_DUPLICATE_DROP = audit_mod.POLICY_DUPLICATE_DROP;

extern fn tkpoly_agent_request_helper(decision: u8, is_duplicate: c_int) u8;

test "tkpoly agent-request helper — malformed > duplicate > allow, never an amount denial" {
    const malformed: u8 = 3;
    const duplicate: u8 = 4;
    try std.testing.expectEqual(malformed, tkpoly_agent_request_helper(malformed, 1));
    try std.testing.expectEqual(duplicate, tkpoly_agent_request_helper(0, 1));
    try std.testing.expectEqual(@as(u8, 0), tkpoly_agent_request_helper(0, 0));
}

extern fn tkpoly_agent_tier_update_helper(decision: u8, is_duplicate: c_int, actor_role: u8) u8;

test "tkpoly agent tier update helper — malformed > duplicate > policy_admin only" {
    const admin = audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN;
    try std.testing.expectEqual(@as(u8, POLICY_MALFORMED_DROP), tkpoly_agent_tier_update_helper(POLICY_MALFORMED_DROP, 1, admin));
    try std.testing.expectEqual(@as(u8, POLICY_DUPLICATE_DROP), tkpoly_agent_tier_update_helper(POLICY_ALLOW, 1, admin));
    try std.testing.expectEqual(@as(u8, POLICY_ALLOW), tkpoly_agent_tier_update_helper(POLICY_ALLOW, 0, admin));
    var role: u8 = 0;
    while (role < audit_mod.TK_ACTOR_ROLE_CNT) : (role += 1) {
        if (role == admin) continue;
        try std.testing.expectEqual(@as(u8, POLICY_DENY), tkpoly_agent_tier_update_helper(POLICY_ALLOW, 0, role));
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

const SCOPE_NONE: u8 = audit_mod.TK_ORDER_SCOPE_NONE;
const SCOPE_POLICY: u8 = audit_mod.TK_ORDER_SCOPE_POLICY;
const SCOPE_NOTIONAL: u8 = audit_mod.TK_ORDER_SCOPE_NOTIONAL_PER_ORDER;
const SCOPE_EXPOSURE: u8 = audit_mod.TK_ORDER_SCOPE_PORTFOLIO_EXPOSURE;
const SCOPE_TICKER: u8 = audit_mod.TK_ORDER_SCOPE_TICKER_CONCENTRATION;
const SCOPE_SECTOR: u8 = audit_mod.TK_ORDER_SCOPE_SECTOR_CONCENTRATION;

fn order(currency: u8, notional_cents: i64, sector: u8) audit_mod.TkEventOrderIntent {
    var o = std.mem.zeroes(audit_mod.TkEventOrderIntent);
    o.notional_cents = notional_cents;
    o.account_id = 7;
    o.currency = currency;
    o.side = audit_mod.TK_ORDER_SIDE_BUY;
    o.sector = sector;
    @memcpy(o.ticker[0..4], "NVDA");
    return o;
}

const IT: u8 = audit_mod.TK_GICS_SECTOR_INFORMATION_TECHNOLOGY;
const MULTI: u8 = audit_mod.TK_GICS_SECTOR_MULTI_SECTOR;

fn held(account_value: i64, ticker: i64, sector: i64) audit_mod.TkPortExposureMsg {
    var e = std.mem.zeroes(audit_mod.TkPortExposureMsg);
    e.present = 1;
    e.account_value_cents = account_value;
    e.ticker_holding_cents = ticker;
    e.sector_holding_cents = sector;
    return e;
}

test "tkpoly order: no policy denies with scope policy, whatever the notional" {
    for ([_]i64{ 1, std.math.maxInt(i64) }) |n| {
        const o = order(USD, n, IT);
        const got = orderPrecheck(POLICY_ALLOW, false, &o, false, 0);
        try std.testing.expectEqual(POLICY_DENY, got.outcome);
        try std.testing.expectEqual(SCOPE_POLICY, got.failed_scope);
    }
}

test "tkpoly order: malformed and duplicate keep precedence and name no scope" {
    const o = order(USD, 1, IT);
    try std.testing.expectEqual(OrderOutcome{ .outcome = POLICY_MALFORMED_DROP, .failed_scope = SCOPE_NONE }, orderPrecheck(POLICY_MALFORMED_DROP, true, &o, false, 0));
    try std.testing.expectEqual(OrderOutcome{ .outcome = POLICY_DUPLICATE_DROP, .failed_scope = SCOPE_NONE }, orderPrecheck(POLICY_ALLOW, true, &o, false, 0));
}

test "tkpoly order: the per-order notional limit decides, equality allows" {
    const at = order(USD, 1_000, IT);
    try std.testing.expectEqual(OrderOutcome{ .outcome = POLICY_ALLOW, .failed_scope = SCOPE_NONE }, orderPrecheck(POLICY_ALLOW, false, &at, true, 1_000));
    const over = order(USD, 1_001, IT);
    try std.testing.expectEqual(OrderOutcome{ .outcome = POLICY_DENY, .failed_scope = SCOPE_NOTIONAL }, orderPrecheck(POLICY_ALLOW, false, &over, true, 1_000));
}

test "tkpoly order: a ticker at exactly its cap is allowed, one cent over is denied" {
    // 5% of 100_000 is 5_000: holding 3_000 + this run 1_000 + order 1_000.
    const o = order(USD, 1_000, IT);
    const e = held(100_000, 3_000, 3_000);
    const at = orderExposure(&o, &e, 1_000, 1_000, 500, 2_000);
    try std.testing.expectEqual(POLICY_ALLOW, at.outcome);
    try std.testing.expectEqual(@as(i64, 5_000), at.ticker_post_cents);
    try std.testing.expectEqual(@as(i64, 5_000), at.sector_post_cents);
    const over = orderExposure(&o, &e, 1_001, 1_001, 500, 2_000);
    try std.testing.expectEqual(POLICY_DENY, over.outcome);
    try std.testing.expectEqual(SCOPE_TICKER, over.failed_scope);
    try std.testing.expectEqual(@as(i64, 5_001), over.ticker_post_cents);
}

test "tkpoly order: a sector at exactly its cap is allowed, one cent over is denied" {
    // 20% of 100_000 is 20_000; the ticker stays under its 5%.
    const o = order(USD, 1_000, IT);
    const at = orderExposure(&o, &held(100_000, 0, 19_000), 0, 0, 500, 2_000);
    try std.testing.expectEqual(POLICY_ALLOW, at.outcome);
    const over = orderExposure(&o, &held(100_000, 0, 19_001), 0, 0, 500, 2_000);
    try std.testing.expectEqual(POLICY_DENY, over.outcome);
    try std.testing.expectEqual(SCOPE_SECTOR, over.failed_scope);
    try std.testing.expectEqual(@as(i64, 20_001), over.sector_post_cents);
}

test "tkpoly order: multi_sector is exempt from the sector cap, not the ticker cap" {
    const o = order(USD, 1_000, MULTI);
    const free = orderExposure(&o, &held(100_000, 0, 100_000), 0, 50_000, 500, 2_000);
    try std.testing.expectEqual(POLICY_ALLOW, free.outcome);
    try std.testing.expectEqual(@as(i64, 0), free.sector_post_cents);
    const capped = orderExposure(&o, &held(100_000, 4_001, 0), 0, 0, 500, 2_000);
    try std.testing.expectEqual(POLICY_DENY, capped.outcome);
    try std.testing.expectEqual(SCOPE_TICKER, capped.failed_scope);
}

test "tkpoly order: an account tkport does not hold is denied with scope portfolio_exposure" {
    const o = order(USD, 1, IT);
    const none = std.mem.zeroes(audit_mod.TkPortExposureMsg);
    const got = orderExposure(&o, &none, 0, 0, 10_000, 10_000);
    try std.testing.expectEqual(POLICY_DENY, got.outcome);
    try std.testing.expectEqual(SCOPE_EXPOSURE, got.failed_scope);
}

test "tkpoly order: an inconsistent reply is denied, never trusted" {
    const o = order(USD, 1, IT);
    // A holding above the account value, a negative value, present > 1.
    for ([_]audit_mod.TkPortExposureMsg{ held(100, 101, 0), held(-1, 0, 0), blk: {
        var e = held(100, 0, 0);
        e.present = 2;
        break :blk e;
    } }) |e| {
        const got = orderExposure(&o, &e, 0, 0, 10_000, 10_000);
        try std.testing.expectEqual(POLICY_DENY, got.outcome);
        try std.testing.expectEqual(SCOPE_EXPOSURE, got.failed_scope);
    }
}

test "tkpoly order: overflow in the exposure sum or the cap product denies" {
    const o = order(USD, std.math.maxInt(i64), IT);
    const got = orderExposure(&o, &held(std.math.maxInt(i64), 1, 1), 0, 0, 10_000, 10_000);
    try std.testing.expectEqual(POLICY_DENY, got.outcome);
    try std.testing.expectEqual(SCOPE_TICKER, got.failed_scope);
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

test "SEC-23 order: a non-positive notional is denied even within a present policy" {
    for ([_]i64{ 0, -1, -100, std.math.minInt(i64) }) |n| {
        const o = order(USD, n, IT);
        try std.testing.expectEqual(POLICY_DENY, orderPrecheck(POLICY_ALLOW, false, &o, true, 1_000).outcome);
        try std.testing.expectEqual(POLICY_DENY, orderPrecheck(POLICY_ALLOW, false, &o, true, std.math.maxInt(i64)).outcome);
    }
    const smallest = order(USD, 1, IT);
    try std.testing.expectEqual(POLICY_ALLOW, orderPrecheck(POLICY_ALLOW, false, &smallest, true, 1_000).outcome);
}

test "SEC-23 order: every supported currency is decided by its own limit" {
    var code: u8 = 1;
    while (code < CURRENCY_CNT) : (code += 1) {
        try std.testing.expectEqual(POLICY_ALLOW, orderPrecheck(POLICY_ALLOW, false, &order(code, 500, IT), true, 500).outcome);
        try std.testing.expectEqual(POLICY_DENY, orderPrecheck(POLICY_ALLOW, false, &order(code, 501, IT), true, 500).outcome);
        try std.testing.expectEqual(POLICY_DENY, orderPrecheck(POLICY_ALLOW, false, &order(code, 1, IT), false, 0).outcome);
    }
}

test "SEC-23 order: an unsupported currency is denied even with a policy present" {
    for (unsupported_currencies) |code| {
        const got = orderPrecheck(POLICY_ALLOW, false, &order(code, 1, IT), true, std.math.maxInt(i64));
        try std.testing.expectEqual(POLICY_DENY, got.outcome);
        try std.testing.expectEqual(SCOPE_POLICY, got.failed_scope);
    }
}

test "SEC-23 order: malformed and duplicate precede the currency and notional checks" {
    for (unsupported_currencies) |code| {
        try std.testing.expectEqual(POLICY_MALFORMED_DROP, orderPrecheck(POLICY_MALFORMED_DROP, true, &order(code, 0, IT), false, 0).outcome);
        try std.testing.expectEqual(POLICY_DUPLICATE_DROP, orderPrecheck(POLICY_ALLOW, true, &order(code, 0, IT), false, 0).outcome);
    }
    try std.testing.expectEqual(POLICY_DUPLICATE_DROP, orderPrecheck(POLICY_ALLOW, true, &order(USD, -1, IT), true, 1_000).outcome);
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
