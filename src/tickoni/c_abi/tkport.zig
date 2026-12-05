/// Thin Zig wrapper over tk_port_stem.c — the tkport portfolio tile. It
/// answers tkpoly's exposure queries (shim/tk_port_wire.h) through one
/// Zig-owned hook, registered with `setHooks` before the tile runs.
const std = @import("std");
const audit_mod = @import("audit_mod");

pub const Query = audit_mod.TkPortQueryMsg;
pub const Exposure = audit_mod.TkPortExposureMsg;
pub const Hooks = audit_mod.TkPortHooks;

extern fn tkport_tile_scratch_footprint(event_count: u64) usize;
extern fn tkport_tile_scratch_align() usize;
extern fn tkport_set_hooks(hooks: ?*const Hooks) c_int;
extern fn tkport_answer(hooks: *const Hooks, q: *const Query, rejected: *c_int) Exposure;
extern fn tkport_answered(scratch: ?*anyopaque) usize;
extern fn tkport_unknown(scratch: ?*anyopaque) usize;
extern fn tkport_rejected(scratch: ?*anyopaque) usize;
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8, event_count: u64) usize;

pub fn scratchFootprint() usize {
    return tkport_tile_scratch_footprint(0);
}

pub fn scratchAlign() usize {
    return tkport_tile_scratch_align();
}

/// Registers the Zig-owned exposure hook for this process. The tile refuses
/// to start without it.
pub fn setHooks(hooks: *const Hooks) error{MissingHook}!void {
    if (tkport_set_hooks(hooks) != 0) return error.MissingHook;
}

pub const Answer = struct { exposure: Exposure, rejected: bool };

/// The reply the tile sends for `q` under `hooks` (tkport_answer).
pub fn answer(hooks: *const Hooks, q: *const Query) Answer {
    var refused: c_int = 0;
    const e = tkport_answer(hooks, q, &refused);
    return .{ .exposure = e, .rejected = refused != 0 };
}

/// Replies published, replies with present = 0, and rejected queries or
/// answers, from the tile's scratch base.
pub fn answered(scratch: ?*anyopaque) u64 {
    return tkport_answered(scratch);
}
pub fn unknown(scratch: ?*anyopaque) u64 {
    return tkport_unknown(scratch);
}
pub fn rejectedCount(scratch: ?*anyopaque) u64 {
    return tkport_rejected(scratch);
}

/// CNC slots (tk_cnc_app.h).
pub const cnc_slot_answered: u8 = audit_mod.TK_CNC_TKPORT_ANSWERED;
pub const cnc_slot_unknown: u8 = audit_mod.TK_CNC_TKPORT_UNKNOWN;
pub const cnc_slot_rejected: u8 = audit_mod.TK_CNC_TKPORT_REJECTED;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "tkport scratch is one aligned layout, registered under its identity" {
    const footprint = scratchFootprint();
    try std.testing.expect(footprint > 1);
    try std.testing.expectEqual(@as(usize, 0), footprint % scratchAlign());
    try std.testing.expectEqual(footprint, tk_topob_tickoni_tile_scratch_footprint("tkport", 0));
}

test "tkport refuses a missing hook" {
    const none: Hooks = .{ .exposure = null };
    try std.testing.expectError(error.MissingHook, setHooks(&none));
}

fn query(request_id: u64) Query {
    var q = std.mem.zeroes(Query);
    q.request_id = request_id;
    q.account_id = 1;
    q.currency = audit_mod.TK_CURRENCY_USD;
    q.sector = audit_mod.TK_GICS_SECTOR_INFORMATION_TECHNOLOGY;
    @memcpy(q.ticker[0..4], "NVDA");
    return q;
}

fn heldHook(q: [*c]const Query) callconv(.c) Exposure {
    _ = q;
    var e = std.mem.zeroes(Exposure);
    e.request_id = 0xdead; // the stem stamps the request id, not the hook
    e.present = 1;
    e.account_value_cents = 1_000;
    e.ticker_holding_cents = 100;
    e.sector_holding_cents = 200;
    return e;
}

fn inconsistentHook(q: [*c]const Query) callconv(.c) Exposure {
    var e = heldHook(q);
    e.ticker_holding_cents = 1_001; // above the account value
    return e;
}

test "tkport answers a well-formed query with the hook's exposure, under the query's id" {
    const hooks: Hooks = .{ .exposure = heldHook };
    const got = answer(&hooks, &query(7));
    try std.testing.expect(!got.rejected);
    try std.testing.expectEqual(@as(u64, 7), got.exposure.request_id);
    try std.testing.expectEqual(@as(u8, 1), got.exposure.present);
    try std.testing.expectEqual(@as(i64, 1_000), got.exposure.account_value_cents);
    try std.testing.expectEqual(@as(i64, 100), got.exposure.ticker_holding_cents);
    try std.testing.expectEqual(@as(i64, 200), got.exposure.sector_holding_cents);
}

test "tkport answers a malformed query or an inconsistent hook answer as not held" {
    const held: Hooks = .{ .exposure = heldHook };
    var bad_currency = query(1);
    bad_currency.currency = 0;
    var bad_sector = query(2);
    bad_sector.sector = 0;
    var bad_ticker = query(3);
    bad_ticker.ticker[0] = 'n';
    for ([_]Query{ bad_currency, bad_sector, bad_ticker }) |q| {
        const got = answer(&held, &q);
        try std.testing.expect(got.rejected);
        try std.testing.expectEqual(@as(u8, 0), got.exposure.present);
        try std.testing.expectEqual(q.request_id, got.exposure.request_id);
        try std.testing.expectEqual(@as(i64, 0), got.exposure.account_value_cents);
    }
    const inconsistent: Hooks = .{ .exposure = inconsistentHook };
    const got = answer(&inconsistent, &query(4));
    try std.testing.expect(got.rejected);
    try std.testing.expectEqual(@as(u8, 0), got.exposure.present);
}
