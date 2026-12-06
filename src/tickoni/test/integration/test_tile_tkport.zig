/// tkport through the real supervisor and stem child, in the smallest topology
/// it starts in (topologies.minimalWithPolyProcess):
///
///   harness -> tkings -> tknorm -> tkdedu -> tkpoly -> tkaudt
///                                            tkpoly <-> tkport (exposure query and reply)
///
/// What is proved here, from tkport's own scratch:
///   * tkport answers one exposure query per buy that passed tkpoly's
///     precheck, and is asked nothing for a sell or a buy denied before it;
///   * an account its portfolio does not hold is answered not present, which
///     tkpoly denies as portfolio_exposure; a held account is answered with
///     its value, which tkpoly records;
///   * its counters reach the supervisor's snapshot through its CNC slots;
///   * it stops on tkpoly's run-end, and an idle tkport stops on HALT.
///
/// The concentration rules tkpoly applies to tkport's answers are covered by
/// test_tile_tkpoly.zig; the answer's fail-closed checks by c_abi/tkport.zig.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const topologies = @import("topologies");
const util = @import("util");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;

const Supervisor = supervisor_mod.Supervisor;
const TkEvent = ingest.TkEvent;
const gics = c_abi.gics;

const max_polls: u32 = 400;
const poll_ns: u64 = 5 * std.time.ns_per_ms;

/// The per-order notional limit of the policy the run creates.
const policy_limit_cents: i64 = 1_000_000;
/// tkport's stub account `cash_rich` (schema/portfolio fixtures): USD 50,000,
/// nothing held. The synthetic order stream trades it.
const held_account: u32 = @import("tiles").synthetic_order_account_id;
const held_account_value_cents: i64 = 5_000_000;
/// An account the stub does not hold.
const unknown_account: u32 = 42;

fn tileScratch(sup: *Supervisor, name: []const u8) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, name), 0);
    if (idx == c_abi.topob.not_found) return error.TileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, idx));
}

fn portIndex(sup: *const Supervisor) usize {
    for (sup.topo.tiles, 0..) |t, i| if (t.name.eql(rt.tile_ids.tkport)) return i;
    unreachable; // minimalWithPolyProcess configures tkport.
}

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);
}

/// An order at stream offset `offset`'s identity: `notional` of NVDA for
/// `account`, on `side`.
fn orderOf(offset: u64, account: u32, notional: i64, side: u8) TkEvent {
    var ev = ingest.orderEvent(.{ .event_count = 1_000 }, offset);
    const o = &ev.body.order_intent;
    o.account_id = account;
    o.notional_cents = notional;
    o.side = side;
    o.industry = gics.Industry.semiconductors.wire();
    o.sector = gics.Industry.semiconductors.sector().wire();
    @memset(&o.ticker, 0);
    @memcpy(o.ticker[0..4], "NVDA");
    return ev;
}

fn startEvents(sup: *Supervisor, feed: *Harness, run_dir: []const u8, events: []const TkEvent) !void {
    var ws_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = events.len,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    });
    if (events.len > 0) try feed.start(std.testing.allocator, sup, .{ .events = events }, 0);
}

test "tkport_integration: one reply per queried buy, unknown accounts answered not present, then it stops on the run-end" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    const buy = c_abi.tkpoly.side_buy;
    const sell = c_abi.tkpoly.side_sell;
    const events = [_]TkEvent{
        ingest.policyUpdateEvent(.{
            .op = c_abi.tkpoly.op_create,
            .max_order_notional_cents = policy_limit_cents,
            .max_ticker_bps = ingest.default_max_ticker_bps,
            .max_sector_bps = ingest.default_max_sector_bps,
        }, 0), // 0: no query
        orderOf(1, held_account, 1_000, buy), // 1: queried, held: allow
        orderOf(2, unknown_account, 1_000, buy), // 2: queried, not held: deny
        orderOf(3, held_account, 1_000, sell), // 3: a sell: no query
        orderOf(4, held_account, policy_limit_cents + 1, buy), // 4: denied by the precheck: no query
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithPolyProcess());
    defer sup.deinit();
    var feed: Harness = .{};
    try startEvents(&sup, &feed, run_dir, &events);
    defer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    const audit = try tileScratch(&sup, "tkaudt");
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (c_abi.tkaudit.recordCount(audit) >= events.len) break;
        util.process.sleepNanos(poll_ns);
    }
    try expectNoCrash(&sup);
    try std.testing.expectEqual(@as(usize, events.len), c_abi.tkaudit.recordCount(audit));

    // tkport answered the two queried buys, one of them not present, and
    // refused nothing.
    const port = try tileScratch(&sup, "tkport");
    try std.testing.expectEqual(@as(u64, 2), c_abi.tkport.answered(port));
    try std.testing.expectEqual(@as(u64, 1), c_abi.tkport.unknown(port));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkport.rejectedCount(port));
    const m = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(c_abi.tkport.answered(port), m.port_answered);
    try std.testing.expectEqual(c_abi.tkport.unknown(port), m.port_unknown);
    try std.testing.expectEqual(c_abi.tkport.rejectedCount(port), m.port_rejected);

    // What tkpoly decided on each answer, and recorded of it.
    const Want = struct { outcome: u8, dim: []const u8, account_value_cents: i64 };
    const want = [_]Want{
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .account_value_cents = 0 },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .account_value_cents = held_account_value_cents },
        .{ .outcome = c_abi.tkaudit.POLICY_DENY, .dim = "portfolio_exposure", .account_value_cents = 0 },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .account_value_cents = 0 },
        .{ .outcome = c_abi.tkaudit.POLICY_DENY, .dim = "notional_per_order", .account_value_cents = 0 },
    };
    for (want, 0..) |w, i| {
        var dim_buf: [33]u8 = undefined;
        try std.testing.expectEqual(w.outcome, c_abi.tkaudit.recordOutcome(audit, i));
        try std.testing.expectEqualStrings(w.dim, c_abi.tkaudit.recordFailedScopeDim(audit, i, &dim_buf));
        if (i == 0) continue; // The policy update's record carries no exposure.
        var rec: c_abi.tkaudit.CAuditEvent = undefined;
        c_abi.tkaudit.recordCopy(audit, i, &rec);
        try std.testing.expectEqual(w.account_value_cents, rec.unnamed_0.policy_decision.account_value_cents);
    }

    // tkpoly's run-end reaches tkport on the query link: it stops on its own.
    const idx = portIndex(&sup);
    poll = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[idx].state == .stopped) break;
        util.process.sleepNanos(poll_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[idx].state);
}

test "tkport_integration: an idle tkport answers nothing and stops on HALT" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithPolyProcess());
    defer sup.deinit();
    var feed: Harness = .{};
    // Zero events: no gate, so every tile idles until the HALT.
    try startEvents(&sup, &feed, run_dir, &.{});
    defer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    const port = try tileScratch(&sup, "tkport");
    const idx = portIndex(&sup);
    sup.refreshProcessHealth();
    try std.testing.expectEqual(rt.tile.TileState.running, sup.monitor()[idx].state);
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkport.answered(port));
    try std.testing.expectEqual(@as(u64, 0), sup.snapshotProcessMetrics().port_answered);

    try sup.stopProcess();
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[idx].state);
}
