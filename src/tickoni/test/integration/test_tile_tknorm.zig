/// Standalone pipeline integration tests for the tknorm fd_stem tile.
///
/// Tests:
/// 1. Stem tile processes all events — normalized + invalid == event_count
/// 2. Pipeline completes end-to-end — audited == event_count (tkaudt sink)
/// 3. No crashes, no hangs, no deadlocks — all tiles stop cleanly
///
/// Identity tests (compile-time symbol linkage) live in c_abi/tknorm.zig.
const std = @import("std");
const builtin = @import("builtin");
const c_abi = @import("c_abi");
const runtime = @import("runtime");
const rt = runtime;
const tile_ids = runtime.tile_ids;
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const topologies = @import("topologies");
const util = @import("util");

const Supervisor = supervisor_mod.Supervisor;

/// Maximum polls before giving up waiting for the pipeline to complete.
const MAX_POLL: u32 = 400;

/// Poll interval: 5 ms.
const POLL_INTERVAL: u64 = 5 * std.time.ns_per_ms;

/// Default event count.
const DEFAULT_EVENT_COUNT: u64 = 8;

/// Expected number of tiles in the minimal-with-norm topology:
/// tkings, tknorm, tkaudt, metric.
const EXPECTED_TILE_COUNT: usize = 4;

test "tknorm_integration: stem tile processes all events" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalWithNormProcess();
    try std.testing.expectEqual(EXPECTED_TILE_COUNT, topo.tiles.len);

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const event_count: u64 = 8;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    // Wait for tkaudt to finish auditing (tkaudt is the pipeline sink).
    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] tknorm stem: normalized={d} invalid={d} audited={d}\\n", .{
        metrics.normalized, metrics.invalid, metrics.audited,
    });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s}\\n", .{ i, @tagName(h.state) });
    }

    // Task 9 assertion 1: tknorm processed every event (either normalized
    // or rejected).  With duplicate=null and inject_malformed=false
    // all events have currency=USD, amount_cents>0, malformed=false so
    // every event should be normalized.
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(u64, event_count), metrics.normalized + metrics.invalid);
    try std.testing.expectEqual(@as(u64, event_count), metrics.normalized);
    try std.testing.expectEqual(@as(u64, 0), metrics.invalid);

    // Task 9 assertion 2: no tile crashed.
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "tknorm_integration: stem tile rejects malformed framing" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalWithNormProcess();
    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const event_count: u64 = 8;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{ .inject_malformed = true });

    // Wait for tkaudt to finish auditing (pipeline sink).
    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] tknorm malformed: normalized={d} invalid={d} audited={d}\\n", .{
        metrics.normalized, metrics.invalid, metrics.audited,
    });

    // Task 9 assertion: tknorm rejects the malformed event generated by
    // syntheticPayment. inject_malformed=true marks offset 5 malformed while
    // the remaining events retain valid framing.
    const expected_invalid: u64 = 1;
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(u64, event_count), metrics.normalized + metrics.invalid);
    try std.testing.expectEqual(expected_invalid, metrics.invalid);
    try std.testing.expectEqual(event_count - expected_invalid, metrics.normalized);

    // No tile crashed.
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "tknorm_integration: pipeline completes without crashes or hangs" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalWithNormProcess();
    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer {
        sup.stopProcess() catch |err| std.log.err("defer teardown stop: {any}", .{err});
        sup.deinit();
    }

    const event_count: u64 = 8;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{ .duplicate = .{ .offset = 3, .source = 1 } });

    // Wait for tkaudt to finish auditing (pipeline sink).
    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] pipeline: normalized={d} invalid={d} audited={d}\\n", .{
        metrics.normalized, metrics.invalid, metrics.audited,
    });

    // Task 9 assertion 1: every event produced was audited.
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);

    // Task 9 assertion 2: no tile crashed.
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    // Task 9 assertion 3: clean shutdown — all tiles reach .stopped.
    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "tknorm_integration: CNC HALT stops tile cleanly" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalWithNormProcess();
    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer {
        sup.stopProcess() catch |err| std.log.err("defer teardown stop: {any}", .{err});
        sup.deinit();
    }

    const event_count: u64 = 2;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    // Wait for at least 1 event to be processed before stopping.
    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.normalized >= 1) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    // Signal stop — verifies SHOULD_SHUTDOWN / CNC HALT path.
    feed.finish();
    sup.stopProcess() catch |err| std.log.err("CNC HALT stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    // All tiles should reach .stopped (not crashed or hung).
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "tknorm_integration: sequential runs on same workspace" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Run 3x: start → event_count=20 → stop → deinit.
    // Each run must reset counters cleanly — catches stale workspace / CNC
    // collision bugs.
    const runs: usize = 3;
    const per_run_events: u64 = 20;
    var i: usize = 0;
    while (i < runs) : (i += 1) {
        var sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithNormProcess());
        defer {
            sup.stopProcess() catch |err| std.log.err("defer teardown stop: {any}", .{err});
            sup.deinit();
        }

        const metric_port = util.nextMetricPort();
        var ws_buf: [16]u8 = undefined;
        const workspace_name = util.nextWorkspaceName(&ws_buf);
        var feed: Harness = .{};
        defer feed.finish();
        try ingest.startPaymentRun(&sup, &feed, .{
            .run_dir = run_dir,
            .manifest = runtime.manifest.testing,
            .event_count = per_run_events,
            .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
            .workspace_name = workspace_name,
            .metric_port = metric_port,
        }, .{});

        // Wait for all events to be audited.
        const max_polls: u32 = MAX_POLL;
        var poll: u32 = 0;
        while (poll < max_polls) : (poll += 1) {
            const snap = sup.snapshotProcessMetrics();
            if (snap.audited >= per_run_events) break;
            util.process.sleepNanos(POLL_INTERVAL);
        }

        const metrics = sup.snapshotProcessMetrics();
        try std.testing.expectEqual(per_run_events, metrics.audited);
        try std.testing.expectEqual(per_run_events, metrics.normalized);
        try std.testing.expectEqual(@as(u64, 0), metrics.invalid);

        for (sup.monitor()) |h| {
            try std.testing.expect(h.state != .crashed);
        }

        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
        for (sup.monitor()) |h| {
            try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        }
    }
}

// Contract regression: AFTER_FRAG is tknorm's only publish point, so the
// final event is published even though SHOULD_SHUTDOWN breaks the stem loop
// at its top — before AFTER_CREDIT would run. event_count = 1 makes the
// only event the final one, so this fails outright if the publish ever moves
// back to AFTER_CREDIT.
//
// See the fd_stem Callback Contract in doc/execution/contribution/tickoni.md.
test "tknorm_integration: the final event is published (event_count = 1)" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalWithNormProcess();
    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer {
        sup.stopProcess() catch |err| std.log.err("defer teardown stop: {any}", .{err});
        sup.deinit();
    }

    const event_count: u64 = 1;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();

    // tkaudt auditing the single event proves tknorm published it.
    try std.testing.expectEqual(@as(u64, 1), metrics.produced);
    try std.testing.expectEqual(@as(u64, 1), metrics.normalized);
    try std.testing.expectEqual(@as(u64, 1), metrics.audited);
    try std.testing.expectEqual(@as(u64, 0), metrics.invalid);

    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }
}

test "tknorm_integration: the event hash leaves out the actor id, role and workflow (D2)" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    // The same request twice, sent by different actors, roles and workflows:
    // one hash, so a retry from another session still deduplicates.
    var events = [_]ingest.TkEvent{ ingest.paymentEvent(.{ .event_count = 2 }, 0), ingest.paymentEvent(.{ .event_count = 2 }, 0) };
    events[1].trace_id = c_abi.trace_id.fromInt(99);
    events[1].actor_id = 42;
    events[1].actor_role = ingest.ActorRole.trading_ops_reviewer.code();
    events[1].workflow = ingest.Workflow.trading_control.code();

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithNormProcess());
    defer sup.deinit();
    var ws_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = events.len,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    });
    var feed: Harness = .{};
    try feed.start(std.testing.allocator, &sup, .{ .events = &events }, 0);
    defer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    var poll: u32 = 0;
    while (poll < MAX_POLL) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= events.len) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }
    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, events.len), metrics.normalized);

    var name_buf: [8]u8 = undefined;
    const topo = sup.getTopo() orelse return error.NoProcessState;
    const audit_idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, "tkaudt"), 0);
    if (audit_idx == c_abi.topob.not_found) return error.AuditTileNotFound;
    const audit = c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, audit_idx));
    try std.testing.expectEqual(@as(usize, 2), c_abi.tkaudit.recordCount(audit));
    const first = c_abi.tkaudit.recordSourceEventHash(audit, 0);
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(first, c_abi.tkaudit.recordSourceEventHash(audit, 1));
}
