/// v2.14.S1 M6 / Release Gate fixture/replay parity (T14): CPU placement is a
/// scheduling policy, not a correctness dimension — floating, explicit
/// shared-core, and explicit exclusive-core runs of the same deterministic
/// input must all reach identical final pipeline metrics through the real
/// supervisor. "Fixture and replay results match under both exclusive-core and
/// shared-core configs" (Release Gate) requires the exclusive-core leg
/// specifically; floating is the third leg proving the baseline itself.
const std = @import("std");
const rt = @import("runtime");
const tile_ids = rt.tile_ids;
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const util = @import("util");
const topologies = @import("topologies");

/// The harness creates the trading policy ahead of the orders: the spine
/// carries one more event than `event_count`.
const policy_events: u64 = 1;

const Supervisor = supervisor_mod.Supervisor;

/// Same 10 tiles as topologies.eventSpineProcess(), except tkpoly and
/// tkaudt both declare an explicit shared placement on CPU 0 — a different
/// pair than test_process_cpu_placement.zig pins, so this test's coverage
/// is not just a duplicate of M5's.
const shared_core_tiles = [_]rt.topology.TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkpoly, .cpu_placement = .{ .shared = 0 } },
    .{ .id = 4, .name = tile_ids.tkaudt, .cpu_placement = .{ .shared = 0 } },
    .{ .id = 5, .name = tile_ids.tkrepl },
    .{ .id = 6, .name = tile_ids.metric },
    .{ .id = 7, .name = tile_ids.tkdiag },
    .{ .id = 8, .name = tile_ids.tkgate },
    .{ .id = 9, .name = tile_ids.tkport },
};

/// Same 10 tiles, tkpoly and tkaudt each pinned to their own exclusive CPU
/// (0 and 1 — distinct ids, since two tiles cannot both declare `exclusive`
/// on the same CPU). Same tile pair as shared_core_tiles for a like-for-like
/// comparison of placement mode, not tile identity.
const exclusive_core_tiles = [_]rt.topology.TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkpoly, .cpu_placement = .{ .exclusive = 0 } },
    .{ .id = 4, .name = tile_ids.tkaudt, .cpu_placement = .{ .exclusive = 1 } },
    .{ .id = 5, .name = tile_ids.tkrepl },
    .{ .id = 6, .name = tile_ids.metric },
    .{ .id = 7, .name = tile_ids.tkdiag },
    .{ .id = 8, .name = tile_ids.tkgate },
    .{ .id = 9, .name = tile_ids.tkport },
};

const event_count: u64 = 24;

fn runToCompletion(io: std.Io, topo: rt.topology.Topology, run_dir: []const u8, workspace_name: []const u8) !Supervisor.ProcessMetricSnapshot {
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    const port = util.nextMetricPort();
    _ = io;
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

    const max_polls: u32 = 400; // 2s bound at 5ms per poll
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // The metric observer has a separate workspace/bootstrap path and may
    // reach its stem loop after the deterministic pipeline finishes. Verify it
    // became live for this run, but do not compare its loop count across CPU
    // placements: that count is scheduler-dependent.
    const max_metric_ready_polls: u32 = 400;
    var metric_ready_poll: u32 = 0;
    while (metric_ready_poll < max_metric_ready_polls) : (metric_ready_poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.metric_boot_timestamp >= 1_000_000_000_000_000_000 and snap.metric_snapshots > 0) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expect(metrics.metric_boot_timestamp >= 1_000_000_000_000_000_000);
    try std.testing.expect(metrics.metric_snapshots > 0);
    feed.finish();
    try sup.stopProcess();

    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
    return metrics;
}

test "process_fixture_parity: floating, shared-core, and exclusive-core CPU placement all reach identical pipeline metrics" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp_floating = util.tmpDir();
    var floating_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const floating_len = try tmp_floating.dir.realPath(std.testing.io, &floating_path_buf);
    const floating_run_dir = floating_path_buf[0..floating_len];

    var ws_buf: [16]u8 = undefined;
    const floating_metrics = try runToCompletion(std.testing.io, topologies.eventSpineProcess(), floating_run_dir, util.nextWorkspaceName(&ws_buf));

    var tmp_shared = util.tmpDir();
    var shared_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const shared_len = try tmp_shared.dir.realPath(std.testing.io, &shared_path_buf);
    const shared_run_dir = shared_path_buf[0..shared_len];

    const shared_topo = rt.topology.Topology{
        .tiles = &shared_core_tiles,
        .channels = topologies.eventSpineProcess().channels,
    };
    const shared_metrics = try runToCompletion(std.testing.io, shared_topo, shared_run_dir, util.nextWorkspaceName(&ws_buf));

    var tmp_exclusive = util.tmpDir();
    var exclusive_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exclusive_len = try tmp_exclusive.dir.realPath(std.testing.io, &exclusive_path_buf);
    const exclusive_run_dir = exclusive_path_buf[0..exclusive_len];

    const exclusive_topo = rt.topology.Topology{
        .tiles = &exclusive_core_tiles,
        .channels = topologies.eventSpineProcess().channels,
    };
    const exclusive_metrics = try runToCompletion(std.testing.io, exclusive_topo, exclusive_run_dir, util.nextWorkspaceName(&ws_buf));

    // CPU placement is a scheduling policy, not a correctness dimension: only
    // deterministic event-path counters must match. metric_snapshots counts
    // observer stem iterations, so it varies with child bootstrap and scheduler
    // timing; its liveness contract is covered by test_tile_metric.
    try std.testing.expectEqual(floating_metrics.produced, shared_metrics.produced);
    try std.testing.expectEqual(floating_metrics.normalized, shared_metrics.normalized);
    try std.testing.expectEqual(floating_metrics.invalid, shared_metrics.invalid);
    try std.testing.expectEqual(floating_metrics.duplicates, shared_metrics.duplicates);
    try std.testing.expectEqual(floating_metrics.allowed, shared_metrics.allowed);
    try std.testing.expectEqual(floating_metrics.denied, shared_metrics.denied);
    try std.testing.expectEqual(floating_metrics.audited, shared_metrics.audited);
    try std.testing.expectEqual(floating_metrics.replay_checked, shared_metrics.replay_checked);
    try std.testing.expectEqual(floating_metrics.replay_match, shared_metrics.replay_match);
    try std.testing.expectEqual(floating_metrics.diag_crash_count, shared_metrics.diag_crash_count);
    try std.testing.expectEqual(floating_metrics.diag_sandbox_count, shared_metrics.diag_sandbox_count);
    try std.testing.expectEqual(floating_metrics.produced, exclusive_metrics.produced);
    try std.testing.expectEqual(floating_metrics.normalized, exclusive_metrics.normalized);
    try std.testing.expectEqual(floating_metrics.invalid, exclusive_metrics.invalid);
    try std.testing.expectEqual(floating_metrics.duplicates, exclusive_metrics.duplicates);
    try std.testing.expectEqual(floating_metrics.allowed, exclusive_metrics.allowed);
    try std.testing.expectEqual(floating_metrics.denied, exclusive_metrics.denied);
    try std.testing.expectEqual(floating_metrics.audited, exclusive_metrics.audited);
    try std.testing.expectEqual(floating_metrics.replay_checked, exclusive_metrics.replay_checked);
    try std.testing.expectEqual(floating_metrics.replay_match, exclusive_metrics.replay_match);
    try std.testing.expectEqual(floating_metrics.diag_crash_count, exclusive_metrics.diag_crash_count);
    try std.testing.expectEqual(floating_metrics.diag_sandbox_count, exclusive_metrics.diag_sandbox_count);
    try std.testing.expectEqual(event_count + policy_events, floating_metrics.produced);
    try std.testing.expectEqual(event_count + policy_events, floating_metrics.audited);
}
