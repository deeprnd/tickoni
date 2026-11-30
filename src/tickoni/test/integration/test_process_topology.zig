/// v2.14.S1 M6 portable process topology proof: real child-process
/// separation, crash attribution by tile identity, stale classification, and
/// the process-mode fail-closed configuration checks. Parent-PID validation
/// uses the cross-platform c_abi.os.parentPid() which resolves via /proc
/// on Linux, sysctl on macOS, and CreateToolhelp32Snapshot on Windows.
const std = @import("std");
const rt = @import("runtime");
const tile_ids = rt.tile_ids;
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const topologies = @import("topologies");
const util = @import("util");
const stem_liveness = @import("stem_liveness");

/// The harness creates the payment policy ahead of the payments: the spine
/// carries one more event than `event_count`.
const policy_events: u64 = 1;

const Supervisor = supervisor_mod.Supervisor;

test "process_topology_integration: every tile is a distinct OS process parented by the supervisor" {
    // Temporarily skipped to unblock minimal_setup isolation test
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
    }, .{});

    const supervisor_pid = c_abi.sandbox.getpid();

    var seen_pids: [16]std.process.Child.Id = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;

        const ppid = try c_abi.os.parentPid(@intCast(c_abi.os.processDiagnosticPid(child_id)));
        try std.testing.expectEqual(supervisor_pid, ppid);
    }

    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    const metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] metrics: produced={d} audited={d}\n", .{ metrics.produced, metrics.audited });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\n", .{ i, @tagName(h.state), h.pid });
    }

    feed.finish();
    sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
    try std.testing.expectEqual(event_count + policy_events, metrics.produced);
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "process_topology_integration: supervisor marks a truly stuck tile stale while blocked consumers keep heartbeating" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    // CI macOS runners show materially higher scheduling jitter than local
    // Linux, so this lane needs a real heartbeat window rather than a
    // near-zero threshold. The contract under test is topology-health
    // classification (only the intentionally frozen upstream tile goes stale),
    // not sub-100ms reaction time.
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = 16,
        .heartbeat_interval_ns = 50 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 1 * std.time.ns_per_s,
        .stuck_tile_idx = 0,
        .stuck_after_heartbeats = 0,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
    }, .{});
    errdefer sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});

    const max_polls: u32 = 600;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        const hb_val = if (sup.process_state.?.cncs[0]) |c| c_abi.cnc.heartbeatQuery(c) else 0;
        const sig_val = if (sup.process_state.?.cncs[0]) |c| c_abi.cnc.signalQuery(c) else 0;
        std.debug.print("[test] poll {d}: tile0 state={s} sig={d} hb_ns={d}\n", .{ poll, @tagName(sup.monitor()[0].state), sig_val, hb_val });
        if (sup.monitor()[0].state == rt.tile.TileState.stale) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    try std.testing.expectEqual(rt.tile.TileState.stale, sup.monitor()[0].state);
    try std.testing.expectEqual(rt.tile.CrashReason.stale, sup.monitor()[0].crashed_because);
    try std.testing.expect(sup.monitor()[0].isAlive());

    for (sup.monitor(), 0..) |h, i| {
        if (i == 0) continue;
        const state_name = @tagName(h.state);
        const sig_val = if (sup.process_state.?.cncs[i]) |c| c_abi.cnc.signalQuery(c) else 0;
        const hb_val = if (sup.process_state.?.cncs[i]) |c| c_abi.cnc.heartbeatQuery(c) else 0;
        const live = if (sup.monitor()[i].pid) |pid| @as(u64, @intCast(c_abi.os.processToken(pid))) else 0;
        std.debug.print("[test] tile {d}: state={s} sig={d} hb_ms={d} pid={d}\n", .{ i, state_name, sig_val, hb_val, live });
        try std.testing.expect(h.state != rt.tile.TileState.stale);
    }

    feed.finish();
    sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
    // After stopProcess, stale tiles are treated as cleanly stopped rather
    // than crashed — the stale classification happened before shutdown, and
    // the tile's crash/termination during stopProcess is a consequence of the
    // shutdown sequence, not a real crash.
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

test "process_topology_integration: a self-exiting tile is reported crashed via exit_code, not signal" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    const tkrepl_idx = 5;
    var crash_after_heartbeats = std.mem.zeroes([8]u32);
    crash_after_heartbeats[tkrepl_idx] = 1;
    try std.testing.expectEqualStrings(tile_ids.tkrepl.slice(), topo.tiles[tkrepl_idx].name.slice());

    const port = util.nextMetricPort();
    const event_count: u64 = 16;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .crash_after_heartbeats = &crash_after_heartbeats,
        .heartbeat_interval_ns = 10 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
    }, .{});

    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    const metrics = sup.snapshotProcessMetrics();

    feed.finish();
    sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});

    try std.testing.expectEqual(rt.tile.TileState.crashed, sup.monitor()[tkrepl_idx].state);
    try std.testing.expectEqual(rt.tile.CrashReason.exit_code, sup.monitor()[tkrepl_idx].crashed_because);
    try std.testing.expectEqual(@as(u8, 1), sup.monitor()[tkrepl_idx].exit_code);

    var exit_crash_count: usize = 0;
    for (sup.monitor(), 0..) |h, i| {
        if (h.crashed_because == .exit_code) exit_crash_count += 1;
        if (i == tkrepl_idx) continue;
        try std.testing.expect(h.state != .crashed);
        try std.testing.expect(h.crashed_because != .signal);
        try std.testing.expect(h.crashed_because != .exit_code);
    }
    try std.testing.expectEqual(@as(usize, 1), exit_crash_count);
    try std.testing.expectEqual(event_count + policy_events, metrics.produced);
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);
}

/// Kills tile `idx` of an idle paymentPipelineProcess() and returns after the
/// supervisor reports it. `start-process` (main.zig) prints exactly these
/// lines: the state change while it samples, the crashed tiles after it stops.
fn expectKilledTileReported(idx: usize) !void {
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();
    var ws_buf: [16]u8 = undefined;
    // Idle (event_count 0): every tile loops until it is killed or halted.
    try sup.startPaymentPipelineProcess(std.testing.io, .{
        .run_dir = run_dir,
        .event_count = 0,
        .heartbeat_stale_after_ns = stem_liveness.stale_after_ns,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    });
    var stopped = false;
    defer if (!stopped) sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
    try stem_liveness.expectStemTilesAlive(&sup);

    var last_state: [topologies.paymentPipelineProcess().tiles.len]rt.tile.TileState = undefined;
    for (sup.monitor(), &last_state) |h, *st| st.* = h.state;
    // The kill is a signal on POSIX and an exit code on Windows; the report
    // must name whichever one ended the tile.
    const action = switch (util.process_api.forceTerminate(sup.monitor()[idx].pid orelse return error.NoChildPid)) {
        .accepted => |a| a,
        .failed => return error.ProcessControlFailed,
    };

    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls and !sup.hasCrashed()) : (poll += 1) util.process.sleepNanos(5 * std.time.ns_per_ms);

    const name = topo.tiles[idx].name.slice();
    var buf: [1024]u8 = undefined;
    var expect_buf: [128]u8 = undefined;
    var cause_buf: [64]u8 = undefined;
    const cause = switch (action) {
        .signal => |sig| try std.fmt.bufPrint(&cause_buf, " crashed_because=signal signal={d}\n", .{sig}),
        .exit_code => |code| try std.fmt.bufPrint(&cause_buf, " crashed_because=exit_code exit_code={d}\n", .{code}),
    };

    // While sampling: one line, for the killed tile only, naming it and why.
    var changes: std.Io.Writer = .fixed(&buf);
    try sup.writeTileStateChanges(&last_state, &changes);
    const want_change = try std.fmt.bufPrint(&expect_buf, "  tile={s} idx={d} state=running->crashed{s}", .{ name, idx, cause });
    try std.testing.expectEqualStrings(want_change, changes.buffered());
    // Reported once: a second call with the updated states writes nothing.
    var again: std.Io.Writer = .fixed(&buf);
    try sup.writeTileStateChanges(&last_state, &again);
    try std.testing.expectEqual(@as(usize, 0), again.buffered().len);

    // After stopping: the crash outlives the stop, and only that tile is listed.
    stopped = true;
    try sup.stopProcess(std.testing.io);
    var after: std.Io.Writer = .fixed(&buf);
    try std.testing.expectEqual(@as(usize, 1), try sup.writeCrashedTiles(&after));
    const want_crashed = try std.fmt.bufPrint(&expect_buf, "  crashed: tile={s} idx={d} pid=", .{ name, idx });
    try std.testing.expect(std.mem.startsWith(u8, after.buffered(), want_crashed));
    try std.testing.expect(std.mem.endsWith(u8, after.buffered(), cause));
}

test "process_topology_integration: a killed first tile is reported by name and cause, during the run and after the stop" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    try expectKilledTileReported(0);
}

test "process_topology_integration: a killed last tile (tkgate) is reported by name and cause, during the run and after the stop" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const topo = topologies.paymentPipelineProcess();
    const last = topo.tiles.len - 1;
    try std.testing.expectEqualStrings(tile_ids.tkgate.slice(), topo.tiles[last].name.slice());
    try expectKilledTileReported(last);
}

test "process_topology_integration: process mode refuses to start a heap_dev-backed channel" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Same shape as paymentPipelineProcess() without its diagnostic links
    // (the spine, tkgate -> tkings and tkgate's input), but the first channel
    // is left at its heap_dev default instead of being declared tango_shm.
    const base = topologies.paymentPipelineProcess();
    const channels = try std.testing.allocator.alloc(rt.topology.Channel, base.channels.len);
    defer std.testing.allocator.free(channels);
    var n: usize = 0;
    for (base.channels) |ch| {
        if (base.tiles[ch.dst_idx].name.eql(rt.tile_ids.tkdiag)) continue;
        channels[n] = ch;
        n += 1;
    }
    try std.testing.expect(n < channels.len);
    channels[0].backing = .heap_dev;
    const topo = rt.topology.Topology{ .tiles = base.tiles, .channels = channels[0..n] };

    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    try std.testing.expectError(error.ProcessModeRequiresTangoShm, sup.startPaymentPipelineProcess(std.testing.io, .{
        .run_dir = run_dir,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .metric_port = port,
    }));
    for (sup.monitor()) |h| try std.testing.expect(h.pid == null);
}

test "process_topology_integration: process mode refuses to start with a missing workspace name" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const base = topologies.paymentPipelineProcess();
    var channels: [4]rt.topology.Channel = undefined;
    @memcpy(&channels, base.channels[0..4]);
    channels[0].workspace_name = .{};
    const topo = rt.topology.Topology{ .tiles = base.tiles, .channels = &channels };

    // Supervisor.init() now runs topo.validate()'s structural checks (see
    // Supervisor.init()'s doc comment), so a missing workspace name on a
    // tango_shm channel fails closed here rather than needing a tile to
    // reach startPaymentPipelineProcess first.
    try std.testing.expectError(error.ChannelWorkspaceNameMissing, Supervisor.init(std.testing.allocator, topo));
}
