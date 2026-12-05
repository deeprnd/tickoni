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

/// The harness creates the trading policy ahead of the orders: the spine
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

    const topo = topologies.eventSpineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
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

    const supervisor_pid = c_abi.sandbox.getpid();

    var seen_pids: [16]std.process.Child.Id = undefined;
    // Numeric PIDs, read while the children are alive: on Windows the child
    // id is a handle that stopProcess releases, so it names no PID afterwards.
    var seen_diag_pids: [16]u32 = undefined;
    for (sup.monitor(), 0..) |h, i| {
        const child_id = h.pid orelse return error.MissingPid;
        for (seen_pids[0..i]) |other| try std.testing.expect(other != child_id);
        seen_pids[i] = child_id;
        seen_diag_pids[i] = c_abi.os.processDiagnosticPid(child_id);

        const ppid = try c_abi.os.parentPid(@intCast(seen_diag_pids[i]));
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
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    try std.testing.expectEqual(event_count + policy_events, metrics.produced);
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }

    // Every child opened its named append file before topology rebuild, so
    // each file has both its pre-boot Zig line and fd_log's boot messages.
    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const test_id = (try rt.integration_log.inheritedId(&test_id_buf)) orelse return error.MissingTestId;
    var file_path_buf: [rt.integration_log.path_cap]u8 = undefined;
    for (topo.tiles, 0..) |tile, i| {
        const file_path = try rt.integration_log.path(&file_path_buf, test_id, .{ .tile = .{ .id = tile.name.slice(), .kind_id = tile.kind_id } }, seen_diag_pids[i]);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file_path, std.testing.allocator, .limited(4 * 1024 * 1024));
        defer std.testing.allocator.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "launch spec loaded before Firedancer boot") != null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "fd_log: --log-path") != null);
    }
    const own_path = try rt.integration_log.path(&file_path_buf, test_id, .@"test", @intCast(supervisor_pid));
    const own = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, own_path, std.testing.allocator, .limited(4 * 1024 * 1024));
    defer std.testing.allocator.free(own);
    try std.testing.expect(std.mem.indexOf(u8, own, "[supervisor]") != null);
    try std.testing.expect(std.mem.indexOf(u8, own, "fd_log: --log-path") != null);
}

// One tick rate per run (tile-orchestration.md): the supervisor measures it
// once and every tile adopts it from its launch spec instead of measuring its
// own. The supervisor runs in this process, so its measurement is this
// process's fd_tempo_tick_per_ns.
test "process_topology_integration: every tile adopts the supervisor's tick rate from its launch spec" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.eventSpineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const event_count: u64 = 4;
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
    // Every tile has looped, so each logged its adopted rate before booting.
    try stem_liveness.waitAudited(&sup, event_count + policy_events);

    // The PID each tile names its log with, as the supervisor recorded it at
    // spawn. On Windows the child id is a handle released once the tile is
    // reaped (a source tile can exit before teardown), so it names no PID.
    var tile_pids: [rt.topology_spec.max_tiles]u32 = undefined;
    for (sup.process_state.?.children[0..topo.tiles.len], 0..) |record, i| tile_pids[i] = @intCast(record.numeric_pid);
    // Reap every tile so each log is complete and no child handle is live.
    feed.finish();
    try sup.stopProcess();

    var supervisor_rate: rt.launch_spec.TickRate = undefined;
    supervisor_rate.mu = c_abi.tempo.tickPerNs(&supervisor_rate.sigma);
    try std.testing.expect(supervisor_rate.isValid());
    var line_buf: rt.launch_spec.TickRate.AdoptedLine = undefined;
    const adopted_line = supervisor_rate.adoptedLine(&line_buf);

    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const test_id = (try rt.integration_log.inheritedId(&test_id_buf)) orelse return error.MissingTestId;
    var spec_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var log_path_buf: [rt.integration_log.path_cap]u8 = undefined;
    for (topo.tiles, tile_pids[0..topo.tiles.len], 0..) |tile, pid, i| {
        const spec_path = try std.fmt.bufPrint(&spec_path_buf, "{s}/tile_{d}.spec", .{ run_dir, i });
        const spec = try rt.launch_spec.LaunchSpec.readFromFile(std.testing.io, std.Io.Dir.cwd(), spec_path);
        try std.testing.expectEqual(supervisor_rate, spec.tick_per_ns);

        try std.testing.expect(pid != 0);
        const log_path = try rt.integration_log.path(&log_path_buf, test_id, .{ .tile = .{ .id = tile.name.slice(), .kind_id = tile.kind_id } }, pid);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, log_path, std.testing.allocator, .limited(4 * 1024 * 1024));
        defer std.testing.allocator.free(bytes);
        if (std.mem.indexOf(u8, bytes, adopted_line) == null) {
            std.debug.print("tile {s}#{d} log has no \"{s}\"\n", .{ tile.name.slice(), tile.kind_id, adopted_line });
            return error.TickRateNotAdopted;
        }
    }
}

test "process_topology_integration: supervisor marks a truly stuck tile stale while blocked consumers keep heartbeating" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.eventSpineProcess();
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
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 16,
        .heartbeat_interval_ns = 50 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 1 * std.time.ns_per_s,
        .faults = &.{.{ .tile = .{ .name = tile_ids.tkings }, .stuck_after_heartbeats = 0 }},
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = port,
    }, .{});
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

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
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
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

    const topo = topologies.eventSpineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    const tkrepl_idx = sup.positionOf(.{ .name = tile_ids.tkrepl }).?;

    const port = util.nextMetricPort();
    const event_count: u64 = 16;
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .faults = &.{.{ .tile = .{ .name = tile_ids.tkrepl }, .crash_after_heartbeats = 1 }},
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
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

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

/// Kills tile `idx` of an idle eventSpineProcess() and returns after the
/// supervisor reports it. `start-process` (main.zig) prints exactly these
/// lines: the state change while it samples, the crashed tiles after it stops.
fn expectKilledTileReported(idx: usize) !void {
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    const topo = topologies.eventSpineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();
    var ws_buf: [16]u8 = undefined;
    // Idle (event_count 0): every tile loops until it is killed or halted.
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 0,
        .heartbeat_stale_after_ns = stem_liveness.stale_after_ns,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    });
    var stopped = false;
    defer if (!stopped) sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    try stem_liveness.expectStemTilesAlive(&sup);

    var last_state: [topologies.eventSpineProcess().tiles.len]rt.tile.TileState = undefined;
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
    try sup.stopProcess();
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

test "process_topology_integration: a killed last tile (tkport) is reported by name and cause, during the run and after the stop" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const topo = topologies.eventSpineProcess();
    const last = topo.tiles.len - 1;
    try std.testing.expectEqualStrings(tile_ids.tkport.slice(), topo.tiles[last].name.slice());
    try expectKilledTileReported(last);
}

test "process_topology_integration: process mode refuses to start with a missing workspace name" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const base = topologies.eventSpineProcess();
    var channels: [4]rt.topology.Channel = undefined;
    @memcpy(&channels, base.channels[0..4]);
    channels[0].workspace_name = .{};
    const topo = rt.topology.Topology{ .tiles = base.tiles, .channels = &channels };

    // Supervisor.init() runs topo.validate()'s structural checks first (see
    // Supervisor.init()'s doc comment), so a missing workspace name fails
    // closed here rather than needing a tile to reach startProcess first.
    try std.testing.expectError(error.ChannelWorkspaceNameMissing, Supervisor.init(std.testing.allocator, topo));
}
