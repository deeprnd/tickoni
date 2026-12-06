/// tkcase through the real supervisor and stem child, in the smallest topology
/// it starts in (topologies.minimalWithCaseProcess):
///
///   harness -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
///                                            tkcase -> tkaudt (case lifecycle records)
///                                            tkpoly <-> tkport
///
/// What is proved here, from tkcase's own scratch and the chain tkaudt commits:
///   * the run's first event opens one case under a nonzero id, every event is
///     stamped with it, kept in the capsule in arrival order and forwarded to
///     tkpoly, and the run-end closes it;
///   * tkaudt commits the case's creation record first and its completion
///     record last, around one decision per event, every one of the case;
///   * the case scope is what the opening event names;
///   * a seeded run opens its case under the same id and commits the same
///     capsule and audit chain on every run; another seed opens another id;
///   * an idle run opens no case.
///
/// tkcase inside the agent and full workflows is covered by test_tile_tkagnt.zig.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const topologies = @import("topologies");
const util = @import("util");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;

const Supervisor = supervisor_mod.Supervisor;

/// Synthetic orders per run; the harness's policy create event precedes them.
const order_count: u64 = 8;
const policy_events: u64 = 1;
const spine_events: u64 = order_count + policy_events;

const record_policy_decision: u32 = c_abi.tkaudit.RECORD_POLICY_DECISION;
const record_case_creation: u32 = c_abi.tkaudit.RECORD_CASE_CREATION;
/// RECORD_CASE_COMPLETION (audit_schema.h), which c_abi.tkaudit does not export.
const record_case_completion: u32 = 14;

const max_polls: u32 = 400;
const poll_ns: u64 = 5 * std.time.ns_per_ms;

fn tileScratch(sup: *Supervisor, name: []const u8) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, name), 0);
    if (idx == c_abi.topob.not_found) return error.TileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, idx));
}

/// One minimalWithCaseProcess run over `order_count` synthetic orders.
const CaseRun = struct {
    sup: Supervisor,
    tmp: @TypeOf(util.tmpDir()),
    feed: Harness = .{},

    fn start(self: *CaseRun, event_count: u64, case_rng_seed: u64, opts: ingest.OrderOptions) !void {
        self.tmp = util.tmpDir();
        errdefer self.tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const run_dir = path_buf[0..try self.tmp.dir.realPath(std.testing.io, &path_buf)];
        self.sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithCaseProcess());
        errdefer self.sup.deinit();
        self.feed = .{};
        var ws_buf: [16]u8 = undefined;
        try ingest.startOrderRun(&self.sup, &self.feed, .{
            .run_dir = run_dir,
            .manifest = rt.manifest.testing,
            .event_count = event_count,
            .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
            .workspace_name = util.nextWorkspaceName(&ws_buf),
            .metric_port = util.nextMetricPort(),
            .case_rng_seed = case_rng_seed,
        }, opts);
    }

    /// Polls until tkaudt has committed `records` records and the case's
    /// completion record.
    fn waitClosed(self: *CaseRun, records: usize) !void {
        const audit = try tileScratch(&self.sup, "tkaudt");
        var poll: u32 = 0;
        while (poll < max_polls) : (poll += 1) {
            if (c_abi.tkaudit.caseClosed(audit) and c_abi.tkaudit.recordCount(audit) >= records) return;
            util.process.sleepNanos(poll_ns);
        }
    }

    /// Stops the run and checks that every tile stopped.
    fn stop(self: *CaseRun) !void {
        self.feed.finish();
        try self.sup.stopProcess();
        for (self.sup.monitor()) |h| try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }

    fn deinit(self: *CaseRun) void {
        // The harness writes into the shared workspace: stop it first.
        self.feed.finish();
        self.sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
        self.sup.deinit();
        self.tmp.cleanup();
    }
};

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);
}

/// A case lifecycle record: produced by tkcase for case `case_id`, triggered by
/// capsule event `ev` (whose source offset and trace it carries).
fn expectLifecycleRecord(audit: ?*anyopaque, idx: usize, record_type: u32, case_id: u64, ev: c_abi.tkcase.Event) !void {
    try std.testing.expectEqual(record_type, c_abi.tkaudit.recordType(audit, idx));
    try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, idx));
    try std.testing.expectEqual(ev.source_offset, c_abi.tkaudit.recordSourceOffset(audit, idx));
    try std.testing.expectEqual(c_abi.trace_id.toInt(ev.trace_id), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, idx)));
    // A lifecycle record records no capability decision.
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordCapabilityEnvelope(audit, idx));
    var producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(audit, idx, &producer);
    try std.testing.expectEqualStrings("tkcase", &producer);
    var rec: c_abi.tkaudit.CAuditEvent = undefined;
    c_abi.tkaudit.recordCopy(audit, idx, &rec);
    try std.testing.expectEqual(case_id, rec.unnamed_0.case_creation.basket_id);
}

test "tkcase_integration: one case holds every event in arrival order between its creation and completion records" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var run: CaseRun = undefined;
    try run.start(order_count, 0, .{});
    defer run.deinit();
    const records = spine_events + 2;
    try run.waitClosed(records);
    try expectNoCrash(&run.sup);

    // tkcase's view: one completed case, every event attached and forwarded.
    const case = try tileScratch(&run.sup, "tkcase");
    const scope = c_abi.tkcase.scope(case);
    try std.testing.expect(scope.case_id != 0);
    try std.testing.expectEqual(@backingInt(c_abi.tkcase.State.completed), scope.state);
    try std.testing.expectEqual(spine_events, scope.event_count);
    try std.testing.expectEqual(@as(u64, 0), scope.first_source_offset);
    try std.testing.expectEqual(spine_events - 1, scope.last_source_offset);
    try std.testing.expectEqual(spine_events, c_abi.tkcase.consumed(case));
    try std.testing.expectEqual(spine_events, c_abi.tkcase.forwarded(case));
    try std.testing.expectEqual(@as(u64, 2), c_abi.tkcase.caseAuditEmitted(case));
    try std.testing.expectEqual(spine_events, c_abi.tkcase.capsuleCount(case));
    try std.testing.expect(c_abi.tkcase.capsuleHash(case) != 0);
    // CNC slot 0 carries the forwarded count (tile_registry.zig).
    try std.testing.expectEqual(spine_events, run.sup.snapshotProcessMetrics().forwarded);

    // The capsule, in arrival order: the policy create event, then the
    // orders, each stamped with the case id.
    var i: usize = 0;
    while (i < spine_events) : (i += 1) {
        const ev = c_abi.tkcase.capsuleEvent(case, i);
        try std.testing.expectEqual(@as(u64, i), ev.source_offset);
        try std.testing.expectEqual(scope.case_id, ev.case_id);
        try std.testing.expectEqual(if (i < policy_events) c_abi.tkpoly.kind_policy_update else c_abi.tkpoly.kind_order_intent, ev.kind);
    }

    // The chain: creation, one decision per capsule event in capsule order,
    // completion. Every record is of the case.
    const audit = try tileScratch(&run.sup, "tkaudt");
    try std.testing.expectEqual(@as(usize, records), c_abi.tkaudit.recordCount(audit));
    try expectLifecycleRecord(audit, 0, record_case_creation, scope.case_id, c_abi.tkcase.capsuleEvent(case, 0));
    i = 0;
    while (i < spine_events) : (i += 1) {
        const rec = i + 1;
        const ev = c_abi.tkcase.capsuleEvent(case, i);
        try std.testing.expectEqual(record_policy_decision, c_abi.tkaudit.recordType(audit, rec));
        try std.testing.expectEqual(scope.case_id, c_abi.tkaudit.recordCaseId(audit, rec));
        try std.testing.expectEqual(ev.source_offset, c_abi.tkaudit.recordSourceOffset(audit, rec));
        try std.testing.expectEqual(c_abi.trace_id.toInt(ev.trace_id), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, rec)));
    }
    try expectLifecycleRecord(audit, records - 1, record_case_completion, scope.case_id, c_abi.tkcase.capsuleEvent(case, spine_events - 1));

    // The chain is contiguous from the zero seed.
    i = 0;
    while (i < records) : (i += 1) {
        try std.testing.expectEqual(@as(u64, i), c_abi.tkaudit.recordSeq(audit, i));
        try std.testing.expectEqual(
            if (i == 0) @as(u64, 0) else c_abi.tkaudit.recordHash(audit, i - 1),
            c_abi.tkaudit.recordPrevHash(audit, i),
        );
    }

    try run.stop();
}

test "tkcase_integration: the case scope is what the opening event names" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    // Opened by an order intent (no policy create ahead of it): the scope
    // names the order's account, and no actor or workflow.
    {
        var run: CaseRun = undefined;
        try run.start(order_count, 0, .{ .policy_limit_cents = null });
        defer run.deinit();
        try run.waitClosed(order_count + 2);
        try expectNoCrash(&run.sup);
        const case = try tileScratch(&run.sup, "tkcase");
        const scope = c_abi.tkcase.scope(case);
        try std.testing.expectEqual(c_abi.tkpoly.kind_order_intent, c_abi.tkcase.capsuleEvent(case, 0).kind);
        try std.testing.expectEqual(@as(u64, @import("tiles").synthetic_order_account_id), scope.account_id);
        try std.testing.expectEqual(@as(u64, 0), scope.actor_id);
        try std.testing.expect(std.mem.allEqual(u8, &scope.workflow, 0));
        try std.testing.expectEqual(order_count, scope.event_count);
        try run.stop();
    }

    // Opened by a policy update: an event that names no scope.
    {
        var run: CaseRun = undefined;
        try run.start(order_count, 0, .{});
        defer run.deinit();
        try run.waitClosed(spine_events + 2);
        try expectNoCrash(&run.sup);
        const case = try tileScratch(&run.sup, "tkcase");
        const scope = c_abi.tkcase.scope(case);
        try std.testing.expectEqual(c_abi.tkpoly.kind_policy_update, c_abi.tkcase.capsuleEvent(case, 0).kind);
        try std.testing.expectEqual(@as(u64, 0), scope.account_id);
        try std.testing.expectEqual(@as(u64, 0), scope.actor_id);
        try std.testing.expect(std.mem.allEqual(u8, &scope.workflow, 0));
        try run.stop();
    }
}

test "tkcase_integration: a seeded run opens its case under the same id and commits the same chain every run" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const Outcome = struct { case_id: u64, capsule_hash: u64, last_record_hash: u64 };
    const seeds = [_]u64{ 0x5eed_0001, 0x5eed_0001, 0x5eed_0002 };
    var got: [seeds.len]Outcome = undefined;
    for (seeds, &got) |seed, *out| {
        var run: CaseRun = undefined;
        try run.start(order_count, seed, .{});
        defer run.deinit();
        try run.waitClosed(spine_events + 2);
        try expectNoCrash(&run.sup);
        const case = try tileScratch(&run.sup, "tkcase");
        const audit = try tileScratch(&run.sup, "tkaudt");
        const count = c_abi.tkaudit.recordCount(audit);
        try std.testing.expectEqual(@as(usize, spine_events + 2), count);
        out.* = .{
            .case_id = c_abi.tkcase.scope(case).case_id,
            .capsule_hash = c_abi.tkcase.capsuleHash(case),
            .last_record_hash = c_abi.tkaudit.recordHash(audit, count - 1),
        };
        try run.stop();
    }
    // The same seed and inputs: the same case id, capsule and chain.
    try std.testing.expect(got[0].case_id != 0);
    try std.testing.expectEqual(got[0], got[1]);
    // Another seed: another case id, so another capsule and chain.
    try std.testing.expect(got[2].case_id != got[0].case_id);
    try std.testing.expect(got[2].capsule_hash != got[0].capsule_hash);
    try std.testing.expect(got[2].last_record_hash != got[0].last_record_hash);
}

test "tkcase_integration: an idle run opens no case and tkcase stops on HALT" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var run: CaseRun = undefined;
    // Zero events: no gate, so every tile idles until stopProcess's HALT.
    try run.start(0, 0, .{});
    defer run.deinit();

    const case = try tileScratch(&run.sup, "tkcase");
    const idx = for (run.sup.topo.tiles, 0..) |t, i| {
        if (t.name.eql(rt.tile_ids.tkcase)) break i;
    } else unreachable;
    run.sup.refreshProcessHealth();
    try std.testing.expectEqual(rt.tile.TileState.running, run.sup.monitor()[idx].state);
    try std.testing.expectEqual(@backingInt(c_abi.tkcase.State.none), c_abi.tkcase.scope(case).state);
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkcase.consumed(case));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkcase.caseAuditEmitted(case));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkcase.capsuleCount(case));
    try std.testing.expectEqual(@as(usize, 0), c_abi.tkaudit.recordCount(try tileScratch(&run.sup, "tkaudt")));

    try run.stop();
}
