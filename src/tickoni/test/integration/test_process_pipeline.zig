/// v2.14.S1 M4 acceptance proof: process-mode event spine with a synthetic
/// order-intent fixture (real
/// supervisor-managed OS processes connected by Firedancer Tango shared
/// memory) produces the same decision counts as the thread-mode spike in
/// src/tickoni/tiles/event_spine/synthetic_orders.zig for the same synthetic
/// input. Runs through production-like Tickoni internals (real
/// fork+exec, real mcache/dcache/fseq/cnc); the only substitution is a
/// scratch FD_SHMEM_PATH directory instead of an operator-managed host
/// workspace, per doc/execution/testing-tickoni.md's integration-lane
/// rule. No huge pages or sudo required.
const std = @import("std");
const rt = @import("runtime");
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

test "event_spine_process_integration: synthetic orders match expected decision counts" {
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

    const port = util.nextMetricPort();
    const event_count: u64 = 32;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
        // Duplicate injection is opt-in (ProcessConfig.duplicate
        // defaults to null), so the duplicates == 1 expectation below has to
        // request it explicitly: offset 3 reuses offset 1's idempotency_key
        // and account_id, which gives them the same stableEventHash.
    }, .{ .duplicate = .{ .offset = 3, .source = 1 } });

    // Poll for the real completion signal (audited count reaches
    // event_count) instead of a fixed sleep: process-mode tiles keep
    // heartbeating after finishing their bounded work until asked to
    // halt, so there is no other "done" event to wait on here.
    const max_polls: u32 = 400; // 2s bound at 5ms per poll
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    const metrics = sup.snapshotProcessMetrics();

    // CRASH DETECTION: check for tile crashes BEFORE stopProcess(),
    // because stopProcess()'s stale-recovery path can reclassify real
    // crashes as clean .stopped states. If a tile crashed during the
    // poll window, we must fail the test here.
    if (sup.hasCrashed()) {
        std.debug.print("event_spine_process_integration: CRASH DETECTED\n", .{});
        for (sup.monitor()) |h| {
            if (h.state == .crashed) {
                std.debug.print(
                    "  tile {d} crashed: exit_code={d} reason={s}\n",
                    .{ h.tile_idx, h.exit_code, @tagName(h.crashed_because) },
                );
            }
        }
        // Dump per-tile log paths for diagnostics
        const logs_dir = try std.fmt.allocPrint(
            std.testing.allocator,
            "{s}/logs",
            .{run_dir},
        );
        defer std.testing.allocator.free(logs_dir);
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, logs_dir, .{});
        defer dir.close(std.testing.io);
        var iter = dir.iterate();
        while (try iter.next(std.testing.io)) |entry| {
            std.debug.print("  log: {s}\n", .{entry.name});
        }
        std.testing.allocator.free(logs_dir);
        std.debug.panic("TileCrashed", .{});
    }

    feed.finish();
    try sup.stopProcess();

    // Matches src/tickoni/tiles/event_spine/synthetic_orders.zig's
    // syntheticOrderIntent for event_count=32 with the default policy limit and
    // the duplicate injection requested above: offset 3 duplicates offset 1's
    // idempotency key, offset 7 exceeds the default policy_limit_cents.
    // 30 allowed + 1 denied + 1 duplicate = 32 audited. See the equivalent
    // thread-mode assertions in
    // src/app/tickoni/supervisor.zig's "Supervisor starts and stops
    // synthetic order fixture without crashes" test for the shared expectation
    // shape (there event_count=16; here 32 to also exercise the deny
    // case at offset 7).
    try std.testing.expectEqual(@as(u64, 32 + policy_events), metrics.produced);
    try std.testing.expectEqual(@as(u64, 32 + policy_events), metrics.normalized);
    try std.testing.expectEqual(@as(u64, 0), metrics.invalid);
    try std.testing.expectEqual(@as(u64, 1), metrics.duplicates);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 30), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 32 + policy_events), metrics.audited);

    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
}

test "event_spine_process_integration: stopProcess prefers clean exit over transient stale classification" {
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

    const port = util.nextMetricPort();
    const event_count: u64 = 8;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .heartbeat_interval_ns = 20 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 1 * std.time.ns_per_ms,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    util.process.sleepNanos(5 * std.time.ns_per_ms);

    // CRASH DETECTION: same pattern as above
    if (sup.hasCrashed()) {
        std.debug.print("stopProcess clean exit: CRASH DETECTED\n", .{});
        for (sup.monitor()) |h| {
            if (h.state == .crashed) {
                std.debug.print(
                    "  tile {d} crashed: exit_code={d} reason={s}\n",
                    .{ h.tile_idx, h.exit_code, @tagName(h.crashed_because) },
                );
            }
        }
        std.debug.panic("TileCrashed", .{});
    }

    feed.finish();
    try sup.stopProcess();

    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
}
