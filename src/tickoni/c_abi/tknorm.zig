/// Thin Zig wrapper over tk_normalize_stem.c — the Firedancer stem tile for tknorm.
///
/// Exposes the C stem tile's public symbols (run tile descriptor, scratch
/// footprint, field accessors) as extern declarations with Zig-native wrapper
/// functions. This module is the FFI boundary for the tknorm stem tile.
const std = @import("std");

// ---------------------------------------------------------------------------
// Extern declarations — from c_abi/shim/tk_normalize_stem.c
// Link requires tk_normalize_stem.c (supervisor shim library).
// ---------------------------------------------------------------------------

/// Opaque handle for fd_topo_run_tile_t. Only shim code knows the real layout.
pub const TopoRunTile = opaque {};

extern fn tk_get_norm_run_name() [*:0]const u8;
extern fn tk_get_norm_run_tile() ?*TopoRunTile;
extern fn tk_get_norm_run_run() ?*anyopaque;
extern fn tk_get_norm_run_scratch_align() ?*anyopaque;
extern fn tk_get_norm_run_scratch_footprint() ?*anyopaque;
extern fn tk_get_norm_run_privileged_init() ?*anyopaque;
extern fn tk_get_norm_run_unprivileged_init() ?*anyopaque;
extern fn tknorm_tile_scratch_footprint(event_count: u64) usize;
extern fn tknorm_tile_scratch_align() usize;
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8, event_count: u64) usize;

pub const TkEvent = @import("audit_mod").TkEvent;

/// Exported FFI wrappers around the C canonical hash and kind validation.
extern fn tknorm_event_hash_compute(ev: *const TkEvent) u64;
extern fn tknorm_event_valid_compute(ev: *const TkEvent) c_int;

/// tknorm's canonical event hash of `ev`.
pub fn eventHash(ev: *const TkEvent) u64 {
    return tknorm_event_hash_compute(ev);
}

/// Whether tknorm accepts the kind's fields of `ev`.
pub fn eventValid(ev: *const TkEvent) bool {
    return tknorm_event_valid_compute(ev) != 0;
}

// ---------------------------------------------------------------------------
// Public Zig wrappers.
// ---------------------------------------------------------------------------

/// Returns the tile name for tknorm.
pub fn getNormRunName() [*:0]const u8 {
    return tk_get_norm_run_name();
}

/// Returns a pointer to the TK_NORM_RUN tile descriptor.
pub fn getNormRunTile() ?*TopoRunTile {
    return tk_get_norm_run_tile();
}

/// Returns the stem run callback pointer.
pub fn getNormRun() ?*anyopaque {
    return tk_get_norm_run_run();
}

/// Returns the scratch align callback pointer.
pub fn getNormRunScratchAlign() ?*anyopaque {
    return tk_get_norm_run_scratch_align();
}

/// Returns the scratch footprint callback pointer.
pub fn getNormRunScratchFootprint() ?*anyopaque {
    return tk_get_norm_run_scratch_footprint();
}

/// Returns the privileged init callback pointer.
pub fn getNormRunPrivilegedInit() ?*anyopaque {
    return tk_get_norm_run_privileged_init();
}

/// Returns the unprivileged init callback pointer.
pub fn getNormRunUnprivilegedInit() ?*anyopaque {
    return tk_get_norm_run_unprivileged_init();
}

/// Returns the scratch footprint (in bytes) for the tknorm tile.
pub fn normScratchFootprint() usize {
    return tknorm_tile_scratch_footprint(0);
}

// ---------------------------------------------------------------------------
// Identity tests — verify the C stem symbols are linked and accessible.
// These are compile-time linkage checks; they do not require a running pipeline.
// ---------------------------------------------------------------------------

test "tknorm tile identity — name is TILE_ID_TKNORM" {
    const name = std.mem.sliceTo(tk_get_norm_run_name(), 0);
    try std.testing.expectEqualStrings("tknorm", name);
}

test "tknorm tile identity — run callback is non-null" {
    try std.testing.expect(tk_get_norm_run_run() != null);
}

test "tknorm tile identity — scratch callbacks are non-null" {
    try std.testing.expect(tk_get_norm_run_scratch_align() != null);
    try std.testing.expect(tk_get_norm_run_scratch_footprint() != null);
}

test "tknorm scratch align — describes the context block, not fd_stem's stack scratch" {
    // 16: the strictest of tknorm_ctx_t and the output TkEvent the same
    // footprint carves out of the same block (TkEvent is 16-aligned by its
    // 16-byte trace_id).
    //
    // 128 (FD_STEM_SCRATCH_ALIGN) here means .scratch_align was wired to the
    // STEM-generated tknorm_scratch_align() from fd_stem.c, which describes
    // fd_stem's own stack scratch: a different block from the one
    // .scratch_footprint reserves.  See "Tile Scratch Layout" in
    // doc/execution/contribution/tickoni.md.
    try std.testing.expectEqual(@as(usize, 16), tknorm_tile_scratch_align());
}

test "tknorm scratch align — footprint is a whole number of alignment units" {
    try std.testing.expectEqual(
        @as(usize, 0),
        tknorm_tile_scratch_footprint(0) % tknorm_tile_scratch_align(),
    );
}

test "tknorm tile identity — init callbacks are non-null" {
    try std.testing.expect(tk_get_norm_run_privileged_init() != null);
    try std.testing.expect(tk_get_norm_run_unprivileged_init() != null);
}

test "tknorm scratch footprint — returns deterministic value > 1" {
    const footprint = tknorm_tile_scratch_footprint(0);
    try std.testing.expect(footprint > 1);
    try std.testing.expectEqual(footprint, tknorm_tile_scratch_footprint(0));
}

test "tknorm scratch footprint — topob wrapper matches direct call" {
    const direct = tknorm_tile_scratch_footprint(0);
    const via_topob = tk_topob_tickoni_tile_scratch_footprint("tknorm", 0);
    try std.testing.expectEqual(direct, via_topob);
}

// ---------------------------------------------------------------------------
// FNV-1a hash parity tests — C vs Zig stableEventHash
// ---------------------------------------------------------------------------

const audit_mod = @import("audit_mod");
const trace_id = @import("trace_id.zig");

/// An order intent fixture: idempotency_key=1, account_id=2,
/// notional_cents=100, currency=USD, a buy of NVDA in information technology /
/// semiconductors.
fn makeFixture() TkEvent {
    var ev = std.mem.zeroes(TkEvent);
    ev.version = audit_mod.TK_EVENT_WIRE_VERSION;
    ev.kind = audit_mod.TK_EVENT_KIND_ORDER_INTENT;
    ev.source = audit_mod.TK_EVENT_SOURCE_TKGATE;
    ev.trace_id = trace_id.fromInt(1);
    ev.idempotency_key = 1;
    const o = &ev.body.order_intent;
    o.account_id = 2;
    o.notional_cents = 100;
    o.currency = audit_mod.TK_CURRENCY_USD;
    o.side = audit_mod.TK_ORDER_SIDE_BUY;
    o.sector = audit_mod.TK_GICS_SECTOR_INFORMATION_TECHNOLOGY;
    o.industry = audit_mod.TK_GICS_INDUSTRY_SEMICONDUCTORS_AND_SEMICONDUCTOR_EQUIPMENT;
    @memcpy(o.ticker[0..4], "NVDA");
    return ev;
}

fn fnv(h: *u64, x: u64, n: usize) void {
    var v = x;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        h.* = (h.* ^ (v & 0xff)) *% 0x100000001b3;
        v >>= 8;
    }
}

test "FNV-1a C hash is deterministic for identical inputs" {
    const fixture = makeFixture();
    const h1 = eventHash(&fixture);
    try std.testing.expectEqual(h1, eventHash(&fixture));
    try std.testing.expectEqual(h1, eventHash(&fixture));
    try std.testing.expect(h1 > 0);
}

test "FNV-1a C hash differs for different inputs" {
    const fixture1 = makeFixture();
    var fixture2 = makeFixture();
    fixture2.idempotency_key = 99;
    try std.testing.expect(eventHash(&fixture1) != eventHash(&fixture2));
    var fixture3 = makeFixture();
    fixture3.body.order_intent.notional_cents = 9999;
    try std.testing.expect(eventHash(&fixture1) != eventHash(&fixture3));
}

test "the order hash ignores the envelope fields and the decision inputs tiles stamp" {
    const fixture = makeFixture();
    var stamped = makeFixture();
    stamped.trace_id = trace_id.fromInt(77);
    stamped.source_offset = 5;
    stamped.pipeline_hops = 3;
    stamped.case_id = 9;
    stamped.body.order_intent.policy_version = 4;
    stamped.body.order_intent.failed_scope = audit_mod.TK_ORDER_SCOPE_SECTOR_CONCENTRATION;
    stamped.body.order_intent.account_value_cents = 1;
    stamped.body.order_intent.ticker_exposure_cents = 2;
    stamped.body.order_intent.sector_exposure_cents = 3;
    @memset(&stamped.body.order_intent._pad, 0xa5);
    @memset(&stamped.body.order_intent._pad1, 0x5a);
    try std.testing.expectEqual(eventHash(&fixture), eventHash(&stamped));
}

test "FNV-1a order hash matches its field order" {
    // The kind byte, idempotency_key=1 (u64), account_id=2 (u32),
    // notional_cents=100 (i64->u64), currency, side, sector, industry (u8
    // each), the 8 ticker bytes; seed 0 (AUDIT_INITIAL_HASH), little-endian.
    // The same order as tiles/event_spine/synthetic_orders.zig:stableEventHash.
    const fixture = makeFixture();
    var h: u64 = 0;
    fnv(&h, audit_mod.TK_EVENT_KIND_ORDER_INTENT, 1);
    fnv(&h, 1, 8);
    fnv(&h, 2, 4);
    fnv(&h, @bitCast(@as(i64, 100)), 8);
    fnv(&h, audit_mod.TK_CURRENCY_USD, 1);
    fnv(&h, audit_mod.TK_ORDER_SIDE_BUY, 1);
    fnv(&h, audit_mod.TK_GICS_SECTOR_INFORMATION_TECHNOLOGY, 1);
    fnv(&h, audit_mod.TK_GICS_INDUSTRY_SEMICONDUCTORS_AND_SEMICONDUCTOR_EQUIPMENT, 1);
    for ("NVDA\x00\x00\x00\x00") |b| fnv(&h, b, 1);
    try std.testing.expectEqual(eventHash(&fixture), h);
}

test "the order hash depends on every requested field" {
    // A different currency, side, classification or ticker is a different
    // request, so tkdedu never folds one into the other.
    const base = eventHash(&makeFixture());
    var eur = makeFixture();
    eur.body.order_intent.currency = audit_mod.TK_CURRENCY_EUR;
    try std.testing.expect(base != eventHash(&eur));
    var sell = makeFixture();
    sell.body.order_intent.side = audit_mod.TK_ORDER_SIDE_SELL;
    try std.testing.expect(base != eventHash(&sell));
    var sector = makeFixture();
    sector.body.order_intent.sector = audit_mod.TK_GICS_SECTOR_MULTI_SECTOR;
    try std.testing.expect(base != eventHash(&sector));
    var industry = makeFixture();
    industry.body.order_intent.industry = audit_mod.TK_GICS_INDUSTRY_SOFTWARE;
    try std.testing.expect(base != eventHash(&industry));
    var ticker = makeFixture();
    ticker.body.order_intent.ticker[3] = 'B';
    try std.testing.expect(base != eventHash(&ticker));
}

fn agentFixture() TkEvent {
    var ev = makeFixture();
    ev.kind = audit_mod.TK_EVENT_KIND_AGENT_REQUEST;
    ev.body = std.mem.zeroes(@TypeOf(ev.body));
    const r = &ev.body.agent_request;
    r.version = audit_mod.TK_AGENT_WIRE_VERSION;
    r.request_type = audit_mod.TK_AGENT_REQ_CHAT;
    r.requested_tier = 6;
    r.prompt_ref.prompt_hash = 0xabcdef;
    r.prompt_ref.prompt_len = 96;
    r.scope.version = audit_mod.TKMODL_WIRE_VERSION;
    r.scope.replay_substitution_id = 1000;
    return ev;
}

test "an agent request's hash is its content, not the identities tiles stamp" {
    const base = agentFixture();
    var stamped = agentFixture();
    stamped.trace_id = trace_id.fromInt(42);
    stamped.body.agent_request.scope.run_id = 5;
    stamped.body.agent_request.scope.trace_id = trace_id.fromInt(42);
    stamped.body.agent_request.scope.request_id = 3;
    stamped.body.agent_request.scope.prompt_hash = 0x99;
    try std.testing.expectEqual(eventHash(&base), eventHash(&stamped));

    var other = agentFixture();
    other.body.agent_request.prompt_ref.prompt_hash = 0xabcdee;
    try std.testing.expect(eventHash(&base) != eventHash(&other));
    var tier = agentFixture();
    tier.body.agent_request.requested_tier = 7;
    try std.testing.expect(eventHash(&base) != eventHash(&tier));
    // The kind is part of the hash: an order never collides with a request.
    try std.testing.expect(eventHash(&base) != eventHash(&makeFixture()));
}

test "an agent request's hash ignores scope.case_id" {
    // SEC-22: tkdisp stamps the case id; at tknorm it is whatever the producer
    // sent, so the same request in two cases is one request to tkdedu.
    const base = agentFixture();
    var different_case = agentFixture();
    different_case.body.agent_request.scope.case_id = 0xDEAD_BEEF;
    try std.testing.expectEqual(eventHash(&base), eventHash(&different_case));
}

test "an agent request's hash ignores every padding byte a producer controls" {
    // Padding is not content: two requests that differ only there are the same
    // request, or a producer could pass a duplicate past tkdedu.
    const base = agentFixture();
    var padded = agentFixture();
    const r = &padded.body.agent_request;
    r._pad = 0xffff_ffff;
    @memset(&r._pad1, 0xa5);
    r.prompt_ref._pad = 0xffff_ffff;
    r.scope._pad0 = 0xffff_ffff;
    // ModelRequestMsg's implicit tail, after case_id.
    const scope_bytes = std.mem.asBytes(&r.scope);
    const tail = @offsetOf(@TypeOf(r.scope), "case_id") + @sizeOf(@TypeOf(r.scope.case_id));
    try std.testing.expect(tail < scope_bytes.len);
    @memset(scope_bytes[tail..], 0x5a);
    try std.testing.expectEqual(eventHash(&base), eventHash(&padded));
}

test "tknorm validates each kind's own fields" {
    try std.testing.expect(eventValid(&makeFixture()));
    // Every supported currency is valid; NONE and codes past the list are not.
    var code: u8 = 1;
    while (code < audit_mod.TK_CURRENCY_CNT) : (code += 1) {
        var ok = makeFixture();
        ok.body.order_intent.currency = code;
        try std.testing.expect(eventValid(&ok));
    }
    for ([_]u8{ audit_mod.TK_CURRENCY_NONE, audit_mod.TK_CURRENCY_CNT, 0xff }) |bad| {
        var bad_currency = makeFixture();
        bad_currency.body.order_intent.currency = bad;
        try std.testing.expect(!eventValid(&bad_currency));
    }
    var negative = makeFixture();
    negative.body.order_intent.notional_cents = -1;
    try std.testing.expect(!eventValid(&negative));
    var zero = makeFixture();
    zero.body.order_intent.notional_cents = 0;
    try std.testing.expect(!eventValid(&zero));
    var flagged = makeFixture();
    flagged.body.order_intent.malformed = 1;
    try std.testing.expect(!eventValid(&flagged));

    try std.testing.expect(eventValid(&agentFixture()));
    var no_prompt = agentFixture();
    no_prompt.body.agent_request.prompt_ref.prompt_len = 0;
    try std.testing.expect(!eventValid(&no_prompt));
    var huge = agentFixture();
    huge.body.agent_request.prompt_ref.prompt_len = audit_mod.TKAGNT_PROMPT_MAX_BYTES + 1;
    try std.testing.expect(!eventValid(&huge));
    var bad_type = agentFixture();
    bad_type.body.agent_request.request_type = 9;
    try std.testing.expect(!eventValid(&bad_type));
    var bad_wire = agentFixture();
    bad_wire.body.agent_request.version = audit_mod.TK_AGENT_WIRE_VERSION + 1;
    try std.testing.expect(!eventValid(&bad_wire));
    var bad_scope = agentFixture();
    bad_scope.body.agent_request.scope.version = audit_mod.TKMODL_WIRE_VERSION + 1;
    try std.testing.expect(!eventValid(&bad_scope));
}

test "tknorm validates an order's side, ticker and classification" {
    var sell = makeFixture();
    sell.body.order_intent.side = audit_mod.TK_ORDER_SIDE_SELL;
    try std.testing.expect(eventValid(&sell));
    for ([_]u8{ audit_mod.TK_ORDER_SIDE_NONE, 3, 0xff }) |side| {
        var bad = makeFixture();
        bad.body.order_intent.side = side;
        try std.testing.expect(!eventValid(&bad));
    }
    // Tickers: 1 to 8 bytes of A-Z, 0-9, '.' or '-', NUL-padded.
    for ([_][]const u8{ "A", "BRK.B", "BF-B", "ABCDEFGH", "X1" }) |t| {
        var ok = makeFixture();
        @memset(&ok.body.order_intent.ticker, 0);
        @memcpy(ok.body.order_intent.ticker[0..t.len], t);
        try std.testing.expect(eventValid(&ok));
    }
    for ([_][]const u8{ "", "nvda", "NV DA", "NV_DA", "NVDA\x00X" }) |t| {
        var bad = makeFixture();
        @memset(&bad.body.order_intent.ticker, 0);
        @memcpy(bad.body.order_intent.ticker[0..t.len], t);
        try std.testing.expect(!eventValid(&bad));
    }
    // A known sector and an industry of that sector; a broad fund is
    // multi_sector for both.
    var fund = makeFixture();
    fund.body.order_intent.sector = audit_mod.TK_GICS_SECTOR_MULTI_SECTOR;
    fund.body.order_intent.industry = audit_mod.TK_GICS_INDUSTRY_MULTI_SECTOR;
    try std.testing.expect(eventValid(&fund));
    var mismatch = makeFixture();
    mismatch.body.order_intent.industry = audit_mod.TK_GICS_INDUSTRY_BANKS;
    try std.testing.expect(!eventValid(&mismatch));
    for ([_]u8{ 0, audit_mod.TK_GICS_SECTOR_CNT, 0xff }) |sector| {
        var bad = makeFixture();
        bad.body.order_intent.sector = sector;
        try std.testing.expect(!eventValid(&bad));
    }
    for ([_]u8{ 0, audit_mod.TK_GICS_INDUSTRY_CNT, 0xff }) |industry| {
        var bad = makeFixture();
        bad.body.order_intent.industry = industry;
        try std.testing.expect(!eventValid(&bad));
    }
}

fn policyUpdateFixture(op: u8, limit_cents: i64) TkEvent {
    var ev = makeFixture();
    ev.kind = audit_mod.TK_EVENT_KIND_POLICY_UPDATE;
    ev.body = std.mem.zeroes(@TypeOf(ev.body));
    ev.actor_role = audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN;
    ev.workflow = audit_mod.TK_WORKFLOW_POLICY_ADMINISTRATION;
    const u = &ev.body.policy_update;
    u.op = op;
    u.currency = audit_mod.TK_CURRENCY_USD;
    u.max_order_notional_cents = limit_cents;
    if (op == audit_mod.TK_POLICY_OP_CREATE or op == audit_mod.TK_POLICY_OP_UPDATE) {
        u.max_ticker_bps = 500;
        u.max_sector_bps = 2_000;
    }
    return ev;
}

test "tknorm validates a policy update's shape, not who may send it" {
    try std.testing.expect(eventValid(&policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1)));
    try std.testing.expect(eventValid(&policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 100_000)));
    try std.testing.expect(eventValid(&policyUpdateFixture(audit_mod.TK_POLICY_OP_DELETE, 0)));

    // A limit has one canonical encoding per operation.
    try std.testing.expect(!eventValid(&policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 0)));
    try std.testing.expect(!eventValid(&policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, -1)));
    try std.testing.expect(!eventValid(&policyUpdateFixture(audit_mod.TK_POLICY_OP_DELETE, 1)));
    try std.testing.expect(!eventValid(&policyUpdateFixture(0, 1)));
    try std.testing.expect(!eventValid(&policyUpdateFixture(4, 1)));

    // Both concentration caps are 1..10000 bps on create and update, 0 on delete.
    for ([_]u16{ 1, 10_000 }) |bps| {
        var ok = policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 1);
        ok.body.policy_update.max_ticker_bps = bps;
        ok.body.policy_update.max_sector_bps = bps;
        try std.testing.expect(eventValid(&ok));
    }
    for ([_]u16{ 0, 10_001 }) |bps| {
        var ticker = policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1);
        ticker.body.policy_update.max_ticker_bps = bps;
        try std.testing.expect(!eventValid(&ticker));
        var sector = policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1);
        sector.body.policy_update.max_sector_bps = bps;
        try std.testing.expect(!eventValid(&sector));
    }
    var delete_caps = policyUpdateFixture(audit_mod.TK_POLICY_OP_DELETE, 0);
    delete_caps.body.policy_update.max_ticker_bps = 1;
    try std.testing.expect(!eventValid(&delete_caps));

    var code: u8 = 1;
    while (code < audit_mod.TK_CURRENCY_CNT) : (code += 1) {
        var ok = policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1);
        ok.body.policy_update.currency = code;
        try std.testing.expect(eventValid(&ok));
    }
    for ([_]u8{ audit_mod.TK_CURRENCY_NONE, audit_mod.TK_CURRENCY_CNT, 0xff }) |bad| {
        var bad_currency = policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1);
        bad_currency.body.policy_update.currency = bad;
        try std.testing.expect(!eventValid(&bad_currency));
    }

    // The role is tkpoly's to judge: a non-admin update is still well formed.
    var other_role = policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1);
    other_role.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    try std.testing.expect(eventValid(&other_role));
}

test "a policy update's hash is its request: not what tkpoly stamps, not padding" {
    const base = policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 5_000);
    var stamped = policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 5_000);
    stamped.trace_id = trace_id.fromInt(9);
    stamped.source_offset = 4;
    stamped.body.policy_update.result = audit_mod.TK_POLICY_RESULT_APPLIED;
    stamped.body.policy_update.applied_version = 7;
    @memset(&stamped.body.policy_update._pad, 0xa5);
    try std.testing.expectEqual(eventHash(&base), eventHash(&stamped));

    try std.testing.expect(eventHash(&base) != eventHash(&policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 5_001)));
    try std.testing.expect(eventHash(&base) != eventHash(&policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 5_000)));
    var caps = policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 5_000);
    caps.body.policy_update.max_ticker_bps = 501;
    try std.testing.expect(eventHash(&base) != eventHash(&caps));
    caps = policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 5_000);
    caps.body.policy_update.max_sector_bps = 2_001;
    try std.testing.expect(eventHash(&base) != eventHash(&caps));
    var eur = policyUpdateFixture(audit_mod.TK_POLICY_OP_UPDATE, 5_000);
    eur.body.policy_update.currency = audit_mod.TK_CURRENCY_EUR;
    try std.testing.expect(eventHash(&base) != eventHash(&eur));
    stamped.body.policy_update._pad0 = 0x5a;
    try std.testing.expectEqual(eventHash(&base), eventHash(&stamped));
    // The kind is part of the hash.
    try std.testing.expect(eventHash(&base) != eventHash(&makeFixture()));
}

fn agentTierUpdateFixture(tier: u8) TkEvent {
    var ev = makeFixture();
    ev.kind = audit_mod.TK_EVENT_KIND_AGENT_TIER_UPDATE;
    ev.body = std.mem.zeroes(@TypeOf(ev.body));
    ev.actor_role = audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN;
    ev.workflow = audit_mod.TK_WORKFLOW_POLICY_ADMINISTRATION;
    ev.body.agent_tier_update.tier = tier;
    return ev;
}

test "tknorm validates an agent tier update's shape: a chat tier and zero padding" {
    var tier: u8 = 0;
    while (tier < audit_mod.TK_AGENT_TIER_COUNT) : (tier += 1) {
        const ok = tier != audit_mod.TK_AGENT_TIER_EMBEDDING;
        try std.testing.expectEqual(ok, eventValid(&agentTierUpdateFixture(tier)));
    }
    for ([_]u8{ audit_mod.TK_AGENT_TIER_COUNT, audit_mod.TK_AGENT_TIER_NONE }) |bad| {
        try std.testing.expect(!eventValid(&agentTierUpdateFixture(bad)));
    }
    var padded = agentTierUpdateFixture(7);
    padded.body.agent_tier_update._pad[6] = 1;
    try std.testing.expect(!eventValid(&padded));
    // The role is tkpoly's to judge: a non-admin update is still well formed.
    var other_role = agentTierUpdateFixture(7);
    other_role.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    try std.testing.expect(eventValid(&other_role));
}

test "an agent tier update's hash is its kind, idempotency key and tier" {
    const base = agentTierUpdateFixture(7);
    var stamped = base;
    stamped.trace_id = trace_id.fromInt(9);
    stamped.source_offset = 4;
    stamped.case_id = 3;
    try std.testing.expectEqual(eventHash(&base), eventHash(&stamped));
    try std.testing.expect(eventHash(&base) != eventHash(&agentTierUpdateFixture(8)));
    var key = base;
    key.idempotency_key +%= 1;
    try std.testing.expect(eventHash(&base) != eventHash(&key));
    // Same bytes under another kind hash differently.
    var as_order = base;
    as_order.kind = audit_mod.TK_EVENT_KIND_ORDER_INTENT;
    try std.testing.expect(eventHash(&base) != eventHash(&as_order));
}

test "no kind's hash covers the event-level actor id, role or workflow (D2)" {
    // A retried request from the same source still deduplicates.
    var agent = makeFixture();
    agent.kind = audit_mod.TK_EVENT_KIND_AGENT_REQUEST;
    agent.body = std.mem.zeroes(@TypeOf(agent.body));
    for ([_]TkEvent{ makeFixture(), policyUpdateFixture(audit_mod.TK_POLICY_OP_CREATE, 1), agentTierUpdateFixture(7), agent }) |base| {
        var other = base;
        other.actor_id = 99;
        other.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
        other.workflow = audit_mod.TK_WORKFLOW_TRADING_CONTROL;
        other.capability_envelope_id = 0x1234; // tkpoly's, stamped after the hash
        try std.testing.expectEqual(eventHash(&base), eventHash(&other));
    }
}
