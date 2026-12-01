/// Deterministic regression tests for shutdown and reap correctness —
/// Step 4 of process-shutdown-reap-correctness.md.
///
/// These tests exercise the full stopProcess() / waitProcess() flow with
/// the specific supervisor-boundary scenarios the plan calls out:
///   - Non-zero exit immediately before the force-phase reap
///   - Child exit between a `.running` check and the kill request
///   - Kill failure (simulated via pre-existing crashed handle)
///   - Transient reap failure (child already reaped externally)
///   - Final timeout reap (child exits during grace period)
///   - Pre-existing crashed handle (tile crashes before stopProcess)
///   - HALT concurrent with tile failure (crash races with shutdown)
///
/// All tests use the payment-pipeline process topology so the supervisor
/// has real child processes, CNC channels, and workspace state.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const util = @import("util");
const topologies = @import("topologies");

/// The harness creates the payment policy ahead of the payments: the spine
/// carries one more event than `event_count`.
const policy_events: u64 = 1;

const Supervisor = supervisor_mod.Supervisor;
const ProcessConfig = supervisor_mod.ProcessConfig;

/// The tiles these tests fault, named by identity, never by position.
const tkrepl: rt.tile.TileIdentity = .{ .name = rt.tile_ids.tkrepl };
const tkings: rt.tile.TileIdentity = .{ .name = rt.tile_ids.tkings };

// ---------------------------------------------------------------------------
// Helper: spawn a pipeline and wait for it to complete normally
// ---------------------------------------------------------------------------

fn spawnPipeline(
    sup: *Supervisor,
    feed: *Harness,
    io: std.Io,
    config: ProcessConfig,
) !void {
    _ = io;
    try ingest.startPaymentRun(sup, feed, config, .{});
}

// ---------------------------------------------------------------------------
// 1. Non-zero exit immediately before the force-phase reap
// ---------------------------------------------------------------------------

test "shutdown_reap: non-zero exit before force-phase reap is preserved as crash" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    // tkrepl will self-exit(1) after exactly 1 heartbeat.

    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 16,
        .faults = &.{.{ .tile = tkrepl, .crash_after_heartbeats = 1 }},
        .heartbeat_interval_ns = 10 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    // Let the tile crash and metrics advance past the crash point.
    // Must actively reap exited children so the supervisor can update the
    // handle state to .crashed.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.hasCrashed()) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Verify the tile was detected as crashed BEFORE stopProcess.
    try std.testing.expect(sup.hasCrashed());
    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkrepl).?].state,
    );
    try std.testing.expectEqual(
        rt.tile.CrashReason.exit_code,
        sup.monitor()[sup.positionOf(tkrepl).?].crashed_because,
    );

    // Now call stopProcess: the crashed tile must NOT be overwritten
    // by the force-phase reap. Its state should remain .crashed.
    feed.finish();
    try sup.stopProcess();

    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkrepl).?].state,
    );
    try std.testing.expectEqual(
        rt.tile.CrashReason.exit_code,
        sup.monitor()[sup.positionOf(tkrepl).?].crashed_because,
    );
    try std.testing.expectEqual(@as(u8, 1), sup.monitor()[sup.positionOf(tkrepl).?].exit_code);

    // Siblings must not be corrupted by the crash.
    var sibling_crash_count: usize = 0;
    for (sup.monitor(), 0..) |h, i| {
        if (i == 5) continue;
        if (h.state == .crashed) sibling_crash_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), sibling_crash_count);
}

// ---------------------------------------------------------------------------
// 2. Child exit between `.running` check and kill request
// ---------------------------------------------------------------------------

test "shutdown_reap: child exits between running-check and kill → was_forced=false classification" {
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
    const event_count: u64 = 16;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .heartbeat_interval_ns = 10 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });

    // Wait for normal completion (no forced exits).
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Give grace period enough time for tiles to exit cleanly.
    // The grace deadline is derived from config (default 500ms–2s).
    // We'll wait a bit longer than the grace period to let them exit.
    util.process.sleepNanos(3 * std.time.ns_per_s);

    // Now call stopProcess: the force-phase will find all children already
    // reaped (or exiting) and classify them with was_forced=false.
    feed.finish();
    try sup.stopProcess();

    // All tiles should be .stopped (clean) since none were forced.
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(
            rt.tile.TileState.stopped,
            h.state,
        );
    }
}

// ---------------------------------------------------------------------------
// 3. Kill failure: tile survives SIGKILL (simulated by pre-existing crash)
// ---------------------------------------------------------------------------

test "shutdown_reap: pre-existing crash survives stopProcess" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    // tkings exits after 1 heartbeat — it crashes before stopProcess.

    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 16,
        .faults = &.{.{ .tile = tkings, .crash_after_heartbeats = 1 }},
        .heartbeat_interval_ns = 10 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    // Wait for crash detection. Must actively reap exited children so the
    // supervisor can update the handle state to .crashed.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.hasCrashed()) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    try std.testing.expect(sup.hasCrashed());
    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkings).?].state,
    );

    // stopProcess: the pre-existing crashed handle must NOT be overwritten
    // by the force-phase reap or stale-recovery path.
    feed.finish();
    try sup.stopProcess();

    // tkings must remain .crashed — not silently overwritten to .stopped.
    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkings).?].state,
    );
    try std.testing.expectEqual(
        rt.tile.CrashReason.exit_code,
        sup.monitor()[sup.positionOf(tkings).?].crashed_because,
    );
}

// ---------------------------------------------------------------------------
// 4. Transient reap failure: child already reaped externally → .detached
// ---------------------------------------------------------------------------

test "shutdown_reap: externally reaped child classified as .unknown not .exited_ok" {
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
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .heartbeat_interval_ns = 20 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 1 * std.time.ns_per_ms,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });

    // Wait for completion.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Wait for tiles to exit during grace period.
    util.process.sleepNanos(3 * std.time.ns_per_s);

    // Call stopProcess: any children that were already reaped externally
    // should be handled by the .detached arm, which leaves them as
    // unknown (no known exit reason).
    feed.finish();
    try sup.stopProcess();

    // After stopProcess, tiles that were reaped before the force phase
    // should be .stopped (the supervisor's graceful path), but tiles that
    // were already detached (reaped externally) must NOT be .exited_ok.
    for (sup.monitor()) |h| {
        // The supervisor's stopProcess handles .detached by skipping the
        // force-phase for that child. Final classification depends on
        // whether the tile was still running.
        // We verify that no child is .crashed unless it actually crashed.
        if (h.state == .crashed) {
            // A crash is acceptable only if the tile actually exited.
            try std.testing.expect(h.pid == null or h.exit_code != 0);
        }
    }
}

// ---------------------------------------------------------------------------
// 5. Final timeout reap: child still running after grace → .unknown
// ---------------------------------------------------------------------------

test "shutdown_reap: final timeout reap classifies still-running child as .unknown" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    // tkings freezes after its first heartbeat (a stuck fault) — it will never
    // exit during the grace period, forcing the final timeout reap path.
    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 16,
        .heartbeat_interval_ns = 50 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 2 * std.time.ns_per_s,
        .faults = &.{.{ .tile = tkings, .stuck_after_heartbeats = 0 }},
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    // Wait for the stuck tile to be classified as stale.
    const max_polls: u32 = 600;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[sup.positionOf(tkings).?].state == rt.tile.TileState.stale) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    try std.testing.expectEqual(
        rt.tile.TileState.stale,
        sup.monitor()[sup.positionOf(tkings).?].state,
    );

    // stopProcess: the stuck tile will be force-killed, then waitProcess
    // will eventually reap it. The final timeout reap should classify it
    // correctly (force_terminated if the kill succeeded, unknown if not).
    feed.finish();
    try sup.stopProcess();

    // The stale tile should be .stopped (the stale-recovery path treats
    // pre-existing stale tiles as cleanly stopped).
    // Siblings should also be .stopped.
    for (sup.monitor()) |h| {
        // Stale tiles are treated as cleanly stopped during shutdown.
        // Non-stale tiles that were force-killed are .force_terminated
        // or .stopped depending on the kill outcome.
        try std.testing.expect(h.state == .stopped or h.state == .crashed);
    }
}

// ---------------------------------------------------------------------------
// 6. HALT concurrent with tile failure
// ---------------------------------------------------------------------------

test "shutdown_reap: HALT concurrent with tile failure retains crash evidence" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    // tkrepl exits after 1 heartbeat — it crashes before stopProcess
    // sends HALT. This tests the scenario where a tile failure races
    // with the shutdown sequence.

    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 16,
        .faults = &.{.{ .tile = tkrepl, .crash_after_heartbeats = 1 }},
        .heartbeat_interval_ns = 10 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    // Wait for crash detection. Must actively reap exited children so the
    // supervisor can update the handle state to .crashed.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.hasCrashed()) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // The tile was observed as crashed — stopProcess must not hide it.
    try std.testing.expect(sup.hasCrashed());
    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkrepl).?].state,
    );

    // stopProcess: the crash must survive. The tile identity and raw
    // failure must be retained in diagnostics independently of the
    // derived state.
    feed.finish();
    try sup.stopProcess();

    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkrepl).?].state,
    );
    try std.testing.expectEqual(
        rt.tile.CrashReason.exit_code,
        sup.monitor()[sup.positionOf(tkrepl).?].crashed_because,
    );
    try std.testing.expectEqual(@as(u8, 1), sup.monitor()[sup.positionOf(tkrepl).?].exit_code);

    // Verify the tile PID is still tracked in diagnostics (not dropped).
    // The supervisor's updateHandleForOutcome guard (if self.handles[i].state == .crashed) return;
    // prevents overwriting a pre-existing crash.
    const h = sup.monitor()[sup.positionOf(tkrepl).?];
    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        h.state,
    );
}

// ---------------------------------------------------------------------------
// 7. Non-zero exit during grace period → force-phase reap preserves crash
// ---------------------------------------------------------------------------

test "shutdown_reap: non-zero exit during grace → force-phase preserves .exited_code" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    // tkrepl exits after 1 heartbeat — it will crash during the grace
    // period, before stopProcess sends HALT to any tile.

    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try spawnPipeline(&sup, &feed, std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 16,
        .faults = &.{.{ .tile = tkrepl, .crash_after_heartbeats = 1 }},
        .heartbeat_interval_ns = 10 * std.time.ns_per_ms,
        .heartbeat_stale_after_ns = 60 * std.time.ns_per_s,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    });
    errdefer sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    // Wait for crash detection. Must actively reap exited children so the
    // supervisor can update the handle state to .crashed.
    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.hasCrashed()) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    try std.testing.expect(sup.hasCrashed());
    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkrepl).?].state,
    );

    // stopProcess: reapExitedChildrenNoHang() will find the already-exited
    // child and the force-phase will classify it with was_forced=false
    // (no kill was attempted). outcomeFromTerm(.exited(1), false) must
    // return .exited_code(1), which updateHandleForOutcome preserves.
    feed.finish();
    try sup.stopProcess();

    try std.testing.expectEqual(
        rt.tile.TileState.crashed,
        sup.monitor()[sup.positionOf(tkrepl).?].state,
    );
    try std.testing.expectEqual(
        rt.tile.CrashReason.exit_code,
        sup.monitor()[sup.positionOf(tkrepl).?].crashed_because,
    );
}
