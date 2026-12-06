/// tkrepl through the real supervisor and stem child, in the smallest topology
/// that links it (topologies.minimalWithReplProcess):
///
///   harness -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
///                                            tkcase -> tkrepl -> tkaudt (the replay side-channel)
///
/// and in the event spine, where it has no link (topologies.eventSpineProcess).
///
/// What is proved here, from tkrepl's own scratch and the chain tkaudt commits:
///   * tkrepl folds every capsule event tkcase streams it to the capsule hash
///     tkcase recorded, finds no divergence, reports it on its CNC slots, and
///     tkaudt commits its one verdict as the chain's last record;
///   * tkrepl then stops on its own: one case per run;
///   * without a capsule link it observes nothing, reports no verdict, and
///     stops only on HALT.
///
/// The verdict's divergence rules are unit-tested in tiles/replay/decision.zig;
/// tkrepl inside the full workflow is covered by test_tile_tkagnt.zig.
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

const record_case_completion: u32 = 14; // RECORD_CASE_COMPLETION (audit_schema.h)
const record_replay_result: u32 = c_abi.tkaudit.RECORD_REPLAY_RESULT;

const max_polls: u32 = 400;
const poll_ns: u64 = 5 * std.time.ns_per_ms;

fn tileScratch(sup: *Supervisor, name: []const u8) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, name), 0);
    if (idx == c_abi.topob.not_found) return error.TileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, idx));
}

fn tileIndex(sup: *const Supervisor, id: rt.tile.TileId) usize {
    for (sup.topo.tiles, 0..) |t, i| if (t.name.eql(id)) return i;
    unreachable; // Every topology in this file configures tkrepl.
}

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);
}

/// Starts `topo` over `order_count` synthetic orders. Call `feed.finish()`
/// before `sup.stopProcess`.
fn startOrders(sup: *Supervisor, feed: *Harness, run_dir: []const u8) !void {
    var ws_buf: [16]u8 = undefined;
    try ingest.startOrderRun(sup, feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = order_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    }, .{});
}

test "tkrepl_integration: the case capsule replays to a match, committed as the chain's last record" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithReplProcess());
    defer sup.deinit();
    var feed: Harness = .{};
    try startOrders(&sup, &feed, run_dir);
    defer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    // The creation record, one decision per event, the completion record,
    // then the verdict.
    const records = spine_events + 3;
    const audit = try tileScratch(&sup, "tkaudt");
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (c_abi.tkaudit.replayCommitted(audit) and c_abi.tkaudit.recordCount(audit) >= records) break;
        util.process.sleepNanos(poll_ns);
    }
    try expectNoCrash(&sup);

    // tkrepl folded exactly what tkcase holds, and found no divergence.
    const repl = try tileScratch(&sup, "tkrepl");
    const case = try tileScratch(&sup, "tkcase");
    const case_id = c_abi.tkcase.scope(case).case_id;
    try std.testing.expect(case_id != 0);
    try std.testing.expectEqual(spine_events, c_abi.tkcase.capsuleCount(case));
    try std.testing.expect(c_abi.tkrepl.replayChecked(repl));
    try std.testing.expect(c_abi.tkrepl.replayMatch(repl));
    try std.testing.expectEqual(spine_events, c_abi.tkrepl.observedCount(repl));
    try std.testing.expectEqual(c_abi.tkcase.capsuleHash(case), c_abi.tkrepl.observedHash(repl));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkrepl.rejected(repl));
    const v = c_abi.tkrepl.verdict(repl);
    try std.testing.expectEqual(@as(u64, 0), v.divergences);
    try std.testing.expectEqual(@as(u64, 0), v.first_divergent_seq);
    // CNC slots 0 and 1 reach the supervisor's snapshot.
    const m = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), m.replay_checked);
    try std.testing.expectEqual(@as(u64, 1), m.replay_match);

    // The verdict is the chain's last record, after the case's completion: of
    // the case, at the capsule's last event (whose trace it carries), with the
    // capsule hash as its capsule id and no divergence.
    try std.testing.expectEqual(@as(usize, records), c_abi.tkaudit.recordCount(audit));
    const last = c_abi.tkcase.capsuleEvent(case, spine_events - 1);
    try std.testing.expectEqual(record_case_completion, c_abi.tkaudit.recordType(audit, records - 2));
    const idx = records - 1;
    try std.testing.expectEqual(record_replay_result, c_abi.tkaudit.recordType(audit, idx));
    try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, idx));
    try std.testing.expectEqual(last.source_offset, c_abi.tkaudit.recordSourceOffset(audit, idx));
    try std.testing.expectEqual(c_abi.trace_id.toInt(last.trace_id), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, idx)));
    // A replay result records no capability decision.
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordCapabilityEnvelope(audit, idx));
    var producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(audit, idx, &producer);
    try std.testing.expectEqualStrings("tkrepl", &producer);
    var rec: c_abi.tkaudit.CAuditEvent = undefined;
    c_abi.tkaudit.recordCopy(audit, idx, &rec);
    try std.testing.expectEqual(c_abi.tkcase.capsuleHash(case), rec.unnamed_0.replay_result.capsule_id);
    try std.testing.expectEqual(@as(u64, 0), rec.unnamed_0.replay_result.divergences);
    try std.testing.expectEqual(@as(u64, 0), rec.unnamed_0.replay_result.first_divergent_seq);
    try std.testing.expectEqual(c_abi.tkaudit.recordHash(audit, idx - 1), c_abi.tkaudit.recordPrevHash(audit, idx));

    // One case per run: tkrepl stops on its own after its verdict.
    const repl_idx = tileIndex(&sup, rt.tile_ids.tkrepl);
    poll = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[repl_idx].state == .stopped) break;
        util.process.sleepNanos(poll_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[repl_idx].state);

    feed.finish();
    try sup.stopProcess();
    for (sup.monitor()) |h| try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
}

test "tkrepl_integration: without a capsule link tkrepl observes nothing and stops only on HALT" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    // The event spine has tkrepl and no tkcase, so no capsule.
    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer sup.deinit();
    var feed: Harness = .{};
    try startOrders(&sup, &feed, run_dir);
    defer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    const audit = try tileScratch(&sup, "tkaudt");
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (c_abi.tkaudit.recordCount(audit) >= spine_events) break;
        util.process.sleepNanos(poll_ns);
    }
    try expectNoCrash(&sup);
    try std.testing.expectEqual(@as(usize, spine_events), c_abi.tkaudit.recordCount(audit));

    // The run is over, and tkrepl saw none of it.
    const repl = try tileScratch(&sup, "tkrepl");
    try std.testing.expect(!c_abi.tkrepl.replayChecked(repl));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkrepl.observedCount(repl));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkrepl.rejected(repl));
    try std.testing.expect(!c_abi.tkaudit.replayCommitted(audit));
    var i: usize = 0;
    while (i < spine_events) : (i += 1) try std.testing.expect(c_abi.tkaudit.recordType(audit, i) != record_replay_result);
    try std.testing.expectEqual(@as(u64, 0), sup.snapshotProcessMetrics().replay_checked);

    // No run-end reaches it, so it is still running until the HALT.
    const repl_idx = tileIndex(&sup, rt.tile_ids.tkrepl);
    sup.refreshProcessHealth();
    try std.testing.expectEqual(rt.tile.TileState.running, sup.monitor()[repl_idx].state);

    feed.finish();
    try sup.stopProcess();
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[repl_idx].state);
}
