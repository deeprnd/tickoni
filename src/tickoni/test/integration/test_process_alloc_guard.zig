/// SEC-20 post-initialization allocation guard proof. Every process-mode
/// test runs its tiles under the guard (src/app/tickoni/alloc_guard.zig);
/// a passing suite only means something if the guard actually fires. Here
/// one tile commits a single post-init violation of each kind right after
/// the guard arms, and must die by abort() while the rest of the run is
/// unaffected. Runs on every OS: the guard is linked into every test build.
const std = @import("std");
const rt = @import("runtime");
const tile_ids = rt.tile_ids;
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const topologies = @import("topologies");
const util = @import("util");

const Supervisor = supervisor_mod.Supervisor;
const SelfTest = rt.launch_spec.AllocGuardSelfTest;

/// The harness creates the trading policy ahead of the orders: the spine
/// carries one more event than `event_count`.
const policy_events: u64 = 1;

/// tkrepl is off the event spine, so the run completes without it.
const victim: rt.tile.TileIdentity = .{ .name = tile_ids.tkrepl };

fn expectGuardKillsTile(mode: SelfTest) !void {
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.eventSpineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();
    const victim_idx = sup.positionOf(victim).?;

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
        .faults = &.{.{ .tile = victim, .alloc_guard_self_test = mode }},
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

    const victim_handle = sup.monitor()[victim_idx];
    try std.testing.expectEqual(rt.tile.TileState.crashed, victim_handle.state);
    // The guard aborts the process; how an abort looks is the OS's
    // (util.process_api.abortObservation).
    const expected_observation: rt.tile.ProcessObservation, const expected_reason: rt.tile.CrashReason = switch (util.process_api.abortObservation()) {
        .exited => |code| .{ .{ .exited = code }, .exit_code },
        .signaled => |signal| .{ .{ .signaled = signal }, .signal },
        .stopped => unreachable,
    };
    try std.testing.expectEqual(expected_reason, victim_handle.crashed_because);
    try std.testing.expectEqual(expected_observation, victim_handle.observation.?);
    for (sup.monitor(), 0..) |h, i| {
        if (i == victim_idx) continue;
        try std.testing.expect(h.state != .crashed);
    }
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);
}

test "alloc_guard: a post-init libc malloc aborts the tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    try expectGuardKillsTile(.libc_malloc);
}

test "alloc_guard: a post-init mmap aborts the tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    try expectGuardKillsTile(.mmap);
}

test "alloc_guard: a post-init Zig allocation aborts the tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    try expectGuardKillsTile(.zig_allocator);
}
