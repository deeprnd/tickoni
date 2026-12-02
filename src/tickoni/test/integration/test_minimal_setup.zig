/// Minimal integration tests: (harness) → tkings → tkaudt, with and without
/// the metric observer and tkgate, each further tile in the smallest topology
/// it starts in, and the event spine without the metric tile. No tile is mandatory: every tile gets its metrics object from
/// fd_topob_tile whether or not a metric tile exists.
const std = @import("std");
const builtin = @import("builtin");
const rt = @import("runtime");
const tile_ids = rt.tile_ids;
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const topologies = @import("topologies");
const util = @import("util");
const tiles = @import("tiles");

const mrs = tiles.model_request_source;
const ingest = @import("ingest_harness");

/// The harness creates the trading policy ahead of the orders: the spine
/// carries one more event than `event_count`.
const policy_events: u64 = 1;
const Harness = ingest.Harness;

const Supervisor = supervisor_mod.Supervisor;

test "minimal_setup_integration: tkings → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Minimal 3-tile topology: tkings → tkaudt + metric (observer only)
    const topo = topologies.minimalProcess();
    try std.testing.expectEqual(@as(usize, 3), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkings.slice(), topo.tiles[0].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkaudt.slice(), topo.tiles[1].name.slice());
    try std.testing.expectEqualStrings(tile_ids.metric.slice(), topo.tiles[2].name.slice());

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
    }, .{});
    errdefer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    const supervisor_pid = c_abi.sandbox.getpid();

    // Verify exactly 3 child processes, parented by the supervisor
    try std.testing.expectEqual(@as(usize, 3), sup.monitor().len);
    var seen_pids: [3]std.process.Child.Id = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;

        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }

    // Wait for tkaudt to finish auditing
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    var metrics = sup.snapshotProcessMetrics();
    while (poll < max_polls) : (poll += 1) {
        metrics = sup.snapshotProcessMetrics();
        if (metrics.audited >= event_count and metrics.produced >= event_count) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] metrics: produced={d} audited={d}\n", .{ metrics.produced, metrics.audited });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\n", .{ i, @tagName(h.state), h.pid });
    }

    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(u64, event_count), metrics.produced);

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "minimal_setup_integration: tkgate → tkings → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Minimal 4-tile topology: (harness as terminal tile) → tkgate → tkings → tkaudt + metric
    const topo = topologies.minimalWithApiProcess();
    try std.testing.expectEqual(@as(usize, 4), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkgate.slice(), topo.tiles[0].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkings.slice(), topo.tiles[1].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkaudt.slice(), topo.tiles[2].name.slice());
    try std.testing.expectEqualStrings(tile_ids.metric.slice(), topo.tiles[3].name.slice());

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    }, .{});
    errdefer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    // One child process per tile, parented by the supervisor.
    try std.testing.expectEqual(@as(usize, 4), sup.monitor().len);
    const supervisor_pid = c_abi.sandbox.getpid();
    for (sup.monitor()) |h| {
        const child_id = h.pid orelse return error.MissingPid;
        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }

    var metrics = sup.snapshotProcessMetrics();
    var poll: u32 = 0;
    while (poll < 400) : (poll += 1) {
        metrics = sup.snapshotProcessMetrics();
        if (metrics.audited >= event_count) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    metrics = sup.snapshotProcessMetrics();

    // Every event passed tkgate, then tkings, then reached the audit chain.
    try std.testing.expectEqual(event_count, metrics.api_published);
    try std.testing.expectEqual(@as(u64, 0), metrics.api_wire_invalid);
    try std.testing.expectEqual(event_count, metrics.produced);
    try std.testing.expectEqual(event_count, metrics.audited);

    // Every tile, tkgate included, stops on its event count or the HALT.
    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "minimal_setup_integration: tkings → tknorm → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Minimal 4-tile topology: tkings → tknorm → tkaudt + metric (observer only)
    const topo = topologies.minimalWithNormProcess();
    try std.testing.expectEqual(@as(usize, 4), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkings.slice(), topo.tiles[0].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tknorm.slice(), topo.tiles[1].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkaudt.slice(), topo.tiles[2].name.slice());
    try std.testing.expectEqualStrings(tile_ids.metric.slice(), topo.tiles[3].name.slice());

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
        .verbose = true,
    }, .{});
    errdefer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    const supervisor_pid = c_abi.sandbox.getpid();

    // Verify exactly 4 child processes, parented by the supervisor
    try std.testing.expectEqual(@as(usize, 4), sup.monitor().len);
    var seen_pids: [4]std.process.Child.Id = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;

        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }

    // Wait for tknorm and tkaudt to finish processing.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    var metrics = sup.snapshotProcessMetrics();
    while (poll < max_polls) : (poll += 1) {
        metrics = sup.snapshotProcessMetrics();
        if (metrics.produced >= event_count and
            metrics.normalized >= event_count and
            metrics.audited >= event_count)
        {
            break;
        }
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] metrics: produced={d} normalized={d} audited={d}\n", .{
        metrics.produced,
        metrics.normalized,
        metrics.audited,
    });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\n", .{ i, @tagName(h.state), h.pid });
    }

    try std.testing.expectEqual(@as(u64, event_count), metrics.produced);
    try std.testing.expectEqual(@as(u64, event_count), metrics.normalized);
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "minimal_setup_integration: tkings → tknorm → tkdedu → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Minimal 5-tile topology: tkings → tknorm → tkdedu → tkaudt + metric (observer only)
    const topo = topologies.minimalWithDeduProcess();
    try std.testing.expectEqual(@as(usize, 5), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkings.slice(), topo.tiles[0].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tknorm.slice(), topo.tiles[1].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkdedu.slice(), topo.tiles[2].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkaudt.slice(), topo.tiles[3].name.slice());
    try std.testing.expectEqualStrings(tile_ids.metric.slice(), topo.tiles[4].name.slice());

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
        .verbose = true,
    }, .{});
    errdefer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    const supervisor_pid = c_abi.sandbox.getpid();

    // Verify exactly 5 child processes, parented by the supervisor
    try std.testing.expectEqual(@as(usize, 5), sup.monitor().len);
    var seen_pids: [5]std.process.Child.Id = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;

        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }

    // Wait for tknorm, tkdedu and tkaudt to finish processing.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    var metrics = sup.snapshotProcessMetrics();
    while (poll < max_polls) : (poll += 1) {
        metrics = sup.snapshotProcessMetrics();
        if (metrics.produced >= event_count and
            metrics.normalized >= event_count and
            metrics.audited >= event_count)
        {
            break;
        }
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] metrics: produced={d} normalized={d} deduplicated={d} audited={d}\n", .{
        metrics.produced,
        metrics.normalized,
        metrics.duplicates,
        metrics.audited,
    });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\n", .{ i, @tagName(h.state), h.pid });
    }

    try std.testing.expectEqual(@as(u64, event_count), metrics.produced);
    try std.testing.expectEqual(@as(u64, event_count), metrics.normalized);
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(u64, 0), metrics.duplicates);

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "minimal_setup_integration: tkings → tknorm → tkdedu → tkpoly → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Minimal 7-tile topology: the event path, tkport, and metric observer.
    const topo = topologies.minimalWithPolyProcess();
    try std.testing.expectEqual(@as(usize, 7), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkings.slice(), topo.tiles[0].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tknorm.slice(), topo.tiles[1].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkdedu.slice(), topo.tiles[2].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkpoly.slice(), topo.tiles[3].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkaudt.slice(), topo.tiles[4].name.slice());
    try std.testing.expectEqualStrings(tile_ids.metric.slice(), topo.tiles[5].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkport.slice(), topo.tiles[6].name.slice());

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
        .verbose = true,
    }, .{});
    errdefer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    const supervisor_pid = c_abi.sandbox.getpid();

    // Verify exactly 7 child processes, parented by the supervisor.
    try std.testing.expectEqual(@as(usize, 7), sup.monitor().len);
    var seen_pids: [7]std.process.Child.Id = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;

        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }

    // Wait for tknorm, tkdedu, tkpoly and tkaudt to finish processing.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    var metrics = sup.snapshotProcessMetrics();
    while (poll < max_polls) : (poll += 1) {
        metrics = sup.snapshotProcessMetrics();
        if (metrics.produced >= event_count + policy_events and
            metrics.normalized >= event_count + policy_events and
            metrics.audited >= event_count + policy_events)
        {
            break;
        }
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] metrics: produced={d} normalized={d} deduplicated={d} allowed={d} denied={d} audited={d}\n", .{
        metrics.produced,
        metrics.normalized,
        metrics.duplicates,
        metrics.allowed,
        metrics.denied,
        metrics.audited,
    });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\n", .{ i, @tagName(h.state), h.pid });
    }

    try std.testing.expectEqual(@as(u64, event_count + policy_events), metrics.produced);
    try std.testing.expectEqual(@as(u64, event_count + policy_events), metrics.normalized);
    try std.testing.expectEqual(@as(u64, event_count + policy_events), metrics.audited);
    try std.testing.expectEqual(@as(u64, 0), metrics.duplicates);

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "minimal_setup_integration: harness → tkgate → spine → tkdisp → tkagnt → tkmodl → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    // Minimal agent topology: every agent request takes the spine (tkings →
    // tknorm → tkdedu → tkcase → tkpoly → tkaudt), and tkcase → tkdisp → tkagnt
    // → tkmodl → {tkaudt, tkagnt}, tkagnt → {tkaudt, tkdisp}, plus the metric
    // observer. The test harness publishes the requests on tkgate's input,
    // standing in for the terminal tile; tkgate feeds tkings.
    const names = [_]rt.tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkcase, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.tkdisp, tile_ids.tkagnt, tile_ids.tkmodl, tile_ids.metric, tile_ids.tkgate, tile_ids.tkport };
    const event_count: u64 = 8;
    const metrics = try runAgentRequests(topologies.agentProcess(1), &names, event_count);

    try std.testing.expectEqual(event_count, metrics.produced);
    try std.testing.expectEqual(@as(u64, 0), metrics.ingest_invalid);
    // `allowed` sums tkpoly's and tkmodl's: each request is allowed by both.
    try std.testing.expectEqual(2 * event_count, metrics.allowed);
    try std.testing.expectEqual(@as(u64, 0), metrics.denied);
    try std.testing.expectEqual(3 * event_count + 2, metrics.audited);
    try std.testing.expectEqual(event_count, metrics.forwarded);
    // tkcase forwards each event to tkpoly only (CNC slot 0);
    // tkdisp receives events from tkpoly (CNC slot 1), not from tkcase.
    try std.testing.expectEqual(event_count, metrics.agent_dispatched);
}

test "minimal_setup_integration: agent topology + tkagnt → tktool → tkadpt → tkaudt" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // tktool and tkadpt are idle placeholders (tk_pass_stem.c): tkagnt issues
    // no tool request yet, so they boot, consume nothing and stop with the run.
    const names = [_]rt.tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkcase, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.tkdisp, tile_ids.tkagnt, tile_ids.tkmodl, tile_ids.metric, tile_ids.tkgate, tile_ids.tkport, tile_ids.tktool, tile_ids.tkadpt };
    const event_count: u64 = 8;
    const metrics = try runAgentRequests(topologies.minimalWithToolProcess(), &names, event_count);

    try std.testing.expectEqual(3 * event_count + 2, metrics.audited);
    try std.testing.expectEqual(event_count, metrics.agent_dispatched);
    try std.testing.expectEqual(@as(u64, 0), metrics.tool_consumed);
    try std.testing.expectEqual(@as(u64, 0), metrics.adapter_consumed);
}

/// Runs `topo`, whose tiles are `names` in order and which has one tkmodl
/// serving the `low` tier from captured responses, over `event_count` agent
/// requests the harness publishes on tkgate's input. Checks one child process
/// per tile, parented by the supervisor, and that every tile stops. Returns
/// the metrics once every terminal result is audited: per request, the
/// spine's policy decision, one tkmodl record and one agent record; plus the
/// case's creation and completion records from tkcase.
fn runAgentRequests(topo: rt.topology.Topology, names: []const rt.tile.TileId, event_count: u64) !Supervisor.ProcessMetricSnapshot {
    try std.testing.expectEqual(names.len, topo.tiles.len);
    for (names, topo.tiles) |want, t| try std.testing.expectEqualStrings(want.slice(), t.name.slice());

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    var ws_buf: [16]u8 = undefined;
    const source = mrs.ModelRequestSource{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scratch = try a.alloc(u8, mrs.scratchBytes(source.shape) + 64);
    const contents = try a.alloc(supervisor_mod.model_instances.FixtureContent, source.shape.fixtures);
    for (contents, 0..) |*c, i| {
        const buf = try a.alloc(u8, mrs.scratchBytes(source.shape));
        const n = mrs.fillResponse(buf, .llm, i, source.shape);
        c.* = .{ .key = mrs.fixtureKey(i), .bytes = buf[0..n] };
    }
    const model_configs = [_]supervisor_mod.model_instances.InstanceConfig{
        .{ .kind_id = 0, .tier = .low, .config = mrs.fixtureConfig(.llm, source.shape, scratch), .contents = contents },
    };
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
        .model_configs = &model_configs,
        .dispatch_template = source,
        .agent_prompts = try mrs.prompts(source.shape, a),
        .agent_tier = .low,
    });
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    // The harness writes into the shared workspace, so it stops before the run.
    var harness: Harness = .{};
    try harness.start(std.testing.allocator, &sup, .{ .agent_requests = source }, event_count);
    errdefer harness.finish();

    try expectOneChildPerTile(&sup);

    var poll: u32 = 0;
    var metrics = sup.snapshotProcessMetrics();
    while (poll < 1200) : (poll += 1) {
        metrics = sup.snapshotProcessMetrics();
        if (metrics.produced >= event_count and metrics.audited >= 3 * event_count + 2) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] metrics: produced={d} allowed={d} denied={d} audited={d} dispatched={d}\n", .{
        metrics.produced,
        metrics.allowed,
        metrics.denied,
        metrics.audited,
        metrics.agent_dispatched,
    });

    harness.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    return metrics;
}

// ---------------------------------------------------------------------------
// tkcase, tkrepl and tkdiag in isolation: the smallest topology each tile
// starts in, over the synthetic order stream.
// ---------------------------------------------------------------------------

/// Every tile runs in its own child process, parented by the supervisor.
fn expectOneChildPerTile(sup: *Supervisor) !void {
    try std.testing.expectEqual(sup.topo.tiles.len, sup.monitor().len);
    const supervisor_pid = c_abi.sandbox.getpid();
    var seen_pids: [rt.topology_spec.max_tiles]std.process.Child.Id = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;
        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }
}

/// Runs `topo` over `event_count` synthetic orders until `done` holds for its
/// metrics (or the poll bound passes), stops it, checks that every tile
/// stopped, and returns the metrics read before the stop.
fn runOrders(
    topo: rt.topology.Topology,
    event_count: u64,
    comptime done: fn (Supervisor.ProcessMetricSnapshot) bool,
) !Supervisor.ProcessMetricSnapshot {
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = path_buf[0..len],
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    }, .{});
    errdefer {
        feed.finish();
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    }

    try expectOneChildPerTile(&sup);

    var poll: u32 = 0;
    while (poll < 400 and !done(sup.snapshotProcessMetrics())) : (poll += 1) util.process.sleepNanos(5 * std.time.ns_per_ms);
    const metrics = sup.snapshotProcessMetrics();

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    return metrics;
}

/// Events on the spine of the order runs below: the orders and the policy.
const order_count: u64 = 8;
const spine_events: u64 = order_count + policy_events;
/// tkcase's case creation and completion records.
const case_records: u64 = 2;

test "minimal_setup_integration: tkings → tknorm → tkdedu → tkcase → tkpoly → tkaudt + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const topo = topologies.minimalWithCaseProcess();
    const names = [_]rt.tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkcase, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.metric, tile_ids.tkport };
    try std.testing.expectEqual(names.len, topo.tiles.len);
    for (names, topo.tiles) |want, t| try std.testing.expectEqualStrings(want.slice(), t.name.slice());

    const metrics = try runOrders(topo, order_count, struct {
        fn done(m: Supervisor.ProcessMetricSnapshot) bool {
            return m.audited >= spine_events + case_records;
        }
    }.done);
    // tkcase attached every event to the run's case and forwarded it to
    // tkpoly, and audited the case's creation and completion.
    try std.testing.expectEqual(spine_events, metrics.produced);
    try std.testing.expectEqual(spine_events, metrics.forwarded);
    try std.testing.expectEqual(spine_events + case_records, metrics.audited);
}

test "minimal_setup_integration: tkcase → tkrepl → tkaudt replay side-channel + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const topo = topologies.minimalWithReplProcess();
    const names = [_]rt.tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkcase, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.metric, tile_ids.tkport, tile_ids.tkrepl };
    try std.testing.expectEqual(names.len, topo.tiles.len);
    for (names, topo.tiles) |want, t| try std.testing.expectEqualStrings(want.slice(), t.name.slice());

    const metrics = try runOrders(topo, order_count, struct {
        fn done(m: Supervisor.ProcessMetricSnapshot) bool {
            return m.replay_checked >= 1 and m.audited >= spine_events + case_records + 1;
        }
    }.done);
    // tkrepl replayed the closed case's capsule, found it matching, and
    // tkaudt committed the one verdict record.
    try std.testing.expectEqual(spine_events, metrics.forwarded);
    try std.testing.expectEqual(@as(u64, 1), metrics.replay_checked);
    try std.testing.expectEqual(@as(u64, 1), metrics.replay_match);
    try std.testing.expectEqual(spine_events + case_records + 1, metrics.audited);
}

test "minimal_setup_integration: tkings → tkaudt, both → tkdiag + metric observer" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const topo = topologies.minimalWithDiagProcess();
    const names = [_]rt.tile.TileId{ tile_ids.tkings, tile_ids.tkaudt, tile_ids.metric, tile_ids.tkdiag };
    try std.testing.expectEqual(names.len, topo.tiles.len);
    for (names, topo.tiles) |want, t| try std.testing.expectEqualStrings(want.slice(), t.name.slice());

    // No tkpoly: no policy event, so the spine carries the orders alone.
    const metrics = try runOrders(topo, order_count, struct {
        fn done(m: Supervisor.ProcessMetricSnapshot) bool {
            return m.audited >= order_count and m.diag_fragments_accepted >= 2 * order_count;
        }
    }.done);
    // One diagnostic fragment per event from each of tkings and tkaudt, none
    // rejected, and no tile counted as crashed.
    try std.testing.expectEqual(order_count, metrics.audited);
    try std.testing.expectEqual(@as(u64, 2), metrics.diag_tiles_reporting);
    try std.testing.expectEqual(2 * order_count, metrics.diag_fragments_accepted);
    try std.testing.expectEqual(@as(u64, 0), metrics.diag_fragments_rejected);
    try std.testing.expectEqual(@as(u64, 0), metrics.diag_crash_count);
}

// ---------------------------------------------------------------------------
// MNT-10: no tile is mandatory, the metric tile included. Every non-metric
// tile gets its metrics object from fd_topob_tile whether or not a metric
// tile exists, so a topology without one must run to completion.
// ---------------------------------------------------------------------------

/// `topo` without its tiles named `removed`: the remaining descriptors keep
/// their order and are renumbered, and every channel to or from a removed tile
/// is dropped.
fn withoutTile(
    topo: rt.topology.Topology,
    removed: rt.tile.TileId,
    tiles_buf: []rt.tile.TileDescriptor,
    channels_buf: []rt.link.Channel,
) rt.topology.Topology {
    var new_idx: [rt.topology_spec.max_tiles]u32 = undefined;
    var tile_cnt: usize = 0;
    for (topo.tiles, 0..) |t, i| {
        if (t.name.eql(removed)) {
            new_idx[i] = std.math.maxInt(u32);
            continue;
        }
        tiles_buf[tile_cnt] = t;
        tiles_buf[tile_cnt].id = tile_cnt;
        new_idx[i] = @intCast(tile_cnt);
        tile_cnt += 1;
    }
    var channel_cnt: usize = 0;
    for (topo.channels) |ch| {
        var c = ch;
        if (new_idx[ch.dst_idx] == std.math.maxInt(u32)) continue;
        c.dst_idx = new_idx[ch.dst_idx];
        if (ch.hasProducerTile()) {
            if (new_idx[ch.src_idx] == std.math.maxInt(u32)) continue;
            c.src_idx = new_idx[ch.src_idx];
        }
        channels_buf[channel_cnt] = c;
        channel_cnt += 1;
    }
    return .{ .tiles = tiles_buf[0..tile_cnt], .channels = channels_buf[0..channel_cnt] };
}

/// Runs `topo` over `event_count` orders (with duplicate injection when
/// asked) until the supervisor reports the run complete, and returns its
/// metrics. Fails if the run does not complete within the bound or any tile
/// crashed.
fn runToCompletion(topo: rt.topology.Topology, event_count: u64, opts: ingest.OrderOptions) !Supervisor.ProcessMetricSnapshot {
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);

    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = path_buf[0..len],
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
        // Liveness is not under test here, and the default 100 ms stale bound
        // marks a tile stale whenever a host with fewer CPUs than busy-polling
        // tiles (a 4-vCPU Windows ARM VM) leaves it unscheduled that long. The
        // completion bound below still catches a hung run.
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
    }, opts);
    defer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    const max_polls: u32 = 2000; // 10 s at 5 ms per poll
    var poll: u32 = 0;
    while (poll < max_polls and !sup.runComplete()) : (poll += 1) util.process.sleepNanos(5 * std.time.ns_per_ms);
    try std.testing.expect(sup.runComplete());
    try std.testing.expect(!sup.hasCrashed());
    for (sup.monitor()) |h| try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    return sup.snapshotProcessMetrics();
}

test "minimal_setup_integration: tkings → tkaudt runs to completion with no metric tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tiles_buf: [rt.topology_spec.max_tiles]rt.tile.TileDescriptor = undefined;
    var channels_buf: [rt.topology_spec.max_channels]rt.link.Channel = undefined;
    const topo = withoutTile(topologies.minimalProcess(), tile_ids.metric, &tiles_buf, &channels_buf);
    try std.testing.expectEqual(@as(usize, 2), topo.tiles.len);

    const event_count: u64 = 8;
    const metrics = try runToCompletion(topo, event_count, .{});
    try std.testing.expectEqual(event_count, metrics.produced);
    try std.testing.expectEqual(event_count, metrics.audited);
}

test "minimal_setup_integration: the event spine runs to completion with no metric tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tiles_buf: [rt.topology_spec.max_tiles]rt.tile.TileDescriptor = undefined;
    var channels_buf: [rt.topology_spec.max_channels]rt.link.Channel = undefined;
    const full = topologies.eventSpineProcess();
    const topo = withoutTile(full, tile_ids.metric, &tiles_buf, &channels_buf);
    try std.testing.expectEqual(full.tiles.len - 1, topo.tiles.len);
    for (topo.tiles) |t| try std.testing.expect(!t.name.eql(tile_ids.metric));

    // The same decisions as the full pipeline (test_process_pipeline.zig):
    // offset 3 duplicates offset 1, offset 7 exceeds the policy limit.
    const event_count: u64 = 32;
    const metrics = try runToCompletion(topo, event_count, .{ .duplicate = .{ .offset = 3, .source = 1 } });
    try std.testing.expectEqual(event_count + policy_events, metrics.produced);
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);
    try std.testing.expectEqual(@as(u64, 1), metrics.duplicates);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 30), metrics.allowed);
}
