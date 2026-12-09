/// CNC liveness of every stem tile in the event spine process topology, with real child
/// processes (tknorm, tkdedu, tkpoly, tkaudt and tkdiag are stem tiles here, and
/// so is metric, which runs fd_metric_tile.c's stem loop; tkings and tkrepl stay
/// on the generic path and are not examined).
/// The full investment workflow, which adds tkmodl, tkagnt, tkdisp, tkcase,
/// tktool and tkadpt, is covered in test_tile_tkagnt.zig with the same
/// assertions from stem_liveness.zig.
///
/// The run uses `event_count = 0`, which disables every event gate: no event
/// flows, no tile finishes, and each stem tile idles in its loop until the
/// supervisor's HALT. That isolates liveness from throughput: what is proved
/// is that an idle stem loop still reaches CNC `RUN` and keeps its heartbeat
/// advancing from housekeeping, and that a tile frozen with SIGSTOP stops
/// advancing it and is classified stale by the supervisor, as a generic-path
/// tile is. Nothing here reads a `.running` state as progress.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const topologies = @import("topologies");
const util = @import("util");
const stem_liveness = @import("stem_liveness");

const Supervisor = supervisor_mod.Supervisor;

fn startIdlePipeline(sup: *Supervisor, run_dir: []const u8) !void {
    var workspace_buf: [16]u8 = undefined;
    // Idle (event_count 0): no events, so no producer on tkings's input.
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 0,
        .heartbeat_stale_after_ns = stem_liveness.stale_after_ns,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&workspace_buf),
        .metric_port = util.nextMetricPort(),
    });
}

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |handle| try std.testing.expect(handle.state != .crashed);
}

test "stem_heartbeat: every stem tile reaches CNC RUN and advances its heartbeat while idle" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);

    try stem_liveness.expectStemTilesAlive(&sup);
    try stem_liveness.expectNoStemTileStale(&sup);
    try expectNoCrash(&sup);
}

test "stem_heartbeat: a frozen tkdiag is classified stale and no other stem tile is" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    // The audit finding: an observer stem tile with no heartbeat could not be
    // told apart from a healthy one. tkdiag does nothing but spin, so a
    // stopped process is the only way it can stop making progress.
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);
    try stem_liveness.expectStemTilesAlive(&sup);

    try stem_liveness.expectFrozenTileGoesStaleAlone(&sup, stem_liveness.indexOf(&sup, rt.tile_ids.tkdiag));
    try expectNoCrash(&sup);
}

/// Window over which an idle tile's CPU use is measured. Long against the
/// Windows GetProcessTimes granularity (a timer tick, about 15.6 ms).
const idle_window_ns: u64 = 2 * std.time.ns_per_s;
/// Upper bound on the CPU an idle stem tile may use over the window, as a
/// fraction of one core: 1/5. An idle tile that spins uses a whole core on an
/// idle host and still about a third of one when nine spinning tiles share
/// four cores. One that sleeps uses a few percent (tile-orchestration.md,
/// "Deviation: Park/Wake Instead of Pure Spin").
const idle_cpu_max_num: u64 = 1;
const idle_cpu_max_den: u64 = 5;
const max_tiles = 16;

fn tileCpuNanos(sup: *const Supervisor, idx: usize) !u64 {
    const id = sup.monitor()[idx].pid orelse return error.NoChildPid;
    return c_abi.os_stats.processCpuNanos(util.os_api.processDiagnosticPid(id));
}

test "stem_heartbeat: an idle stem tile sleeps instead of spinning on a core" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);
    // Every stem tile is in its loop (RUN, heartbeat moving) before measuring.
    try stem_liveness.expectStemTilesAlive(&sup);

    const tile_cnt = sup.monitor().len;
    try std.testing.expect(tile_cnt <= max_tiles);
    var before: [max_tiles]u64 = undefined;
    for (0..tile_cnt) |idx| {
        if (stem_liveness.isStem(idx, &sup)) before[idx] = try tileCpuNanos(&sup, idx);
    }
    const t0 = util.process.monotonicNanos();
    util.process.sleepNanos(idle_window_ns);
    const wall_ns: u64 = @intCast(util.process.monotonicNanos() - t0);

    // Every tile is reported before failing, so one run shows all offenders.
    var spinning: usize = 0;
    for (0..tile_cnt) |idx| {
        if (!stem_liveness.isStem(idx, &sup)) continue;
        const used_ns = try tileCpuNanos(&sup, idx) - before[idx];
        const spins = used_ns * idle_cpu_max_den > wall_ns * idle_cpu_max_num;
        if (spins) spinning += 1;
        std.debug.print("stem_heartbeat: idle {s} used {d} ms of CPU in {d} ms{s}\n", .{
            sup.topo.tiles[idx].name.slice(), used_ns / std.time.ns_per_ms,
            wall_ns / std.time.ns_per_ms,     if (spins) " (spinning)" else "",
        });
    }
    if (spinning != 0) return error.IdleStemTileSpins;
    try expectNoCrash(&sup);
}

test "stem_heartbeat: a sleeping idle stem tile keeps its heartbeat for the whole idle window" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    // The idle sleep must not cost a tile its liveness: polled for the whole
    // window, no idle stem tile is ever classified stale. The liveness
    // threshold (1 s), not the 100 ms default, so a host scheduler stall (a VM
    // pausing its vCPUs) is not read as a stale tile; a healthy idle tile
    // heartbeats about every STEM_LAZY (tile-orchestration.md, "Staleness
    // budget"). Spinning instead of sleeping is caught by the CPU test above.
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);
    try stem_liveness.expectStemTilesAlive(&sup);

    const t0 = util.process.monotonicNanos();
    while (@as(u64, @intCast(util.process.monotonicNanos() - t0)) < idle_window_ns) {
        try stem_liveness.expectNoStemTileStale(&sup);
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }
    try expectNoCrash(&sup);
}

test "stem_heartbeat: every stem tile of the pipeline is classified stale when frozen" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);
    try stem_liveness.expectStemTilesAlive(&sup);

    try stem_liveness.expectEveryFrozenStemTileGoesStale(&sup);
    try expectNoCrash(&sup);
}

/// Deadline for the ingress tile to park before the publish. Task 5's park
/// timeout is 10 ms (decision D4), so a parked topology reaches `sleeping`
/// within milliseconds of boot; the deadline only has to catch a slow boot,
/// and on today's code (no tile parks) it is the failure path.
const park_wait_ns: u64 = 5 * std.time.ns_per_s;
/// Deadline for the parked tile to wake on the ring and consume the fragment.
/// A futex wake lands in microseconds; this is a stall detector.
const wake_wait_ns: u64 = 2 * std.time.ns_per_s;

test "stem_heartbeat: an idle topology parks: wake counters advance while every heartbeat stays fresh" {
    // Plan Task 2 item 3 (an idle topology parks): over the window, every
    // stem tile's park and timeout counters advance, every heartbeat stays
    // fresh, and a SIGSTOP-frozen tile is still classified stale. All three
    // are asserted inside stem_liveness.expectIdleTopologyParks.
    //
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);

    try stem_liveness.expectIdleTopologyParks(&sup);
    try expectNoCrash(&sup);
}

test "stem_heartbeat: an external publish wakes a parked tile and the fragment is consumed" {
    // Plan Task 2 item 3 (cross-process wake-up): an external link.Producer
    // publishes into a parked tile; the tile's rung_cnt advances and the
    // fragment is consumed (tkgate forwards it to tkings).
    //
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startIdlePipeline(&sup, run_dir);
    try stem_liveness.expectStemTilesAlive(&sup);

    // The externally fed link enters tkgate, the ingress tile (the harness's
    // ingestInputChannel), which idles and parks like every other stem tile.
    // Join the producer before the park wait so the publish path after the
    // ring is as short as possible.
    const wksp = sup.mainWorkspace() orelse return error.NoProcessState;
    const handles = try sup.linkHandles(try ingest.ingestInputChannel(sup.topo));
    var producer = try rt.link.Producer.join(wksp, handles);
    // leave() touches the shared workspace, so it runs before the supervisor
    // defer below unmaps it (defers run in reverse order).
    defer producer.leave();

    const ingress_idx = stem_liveness.indexOf(&sup, rt.tile_ids.tkgate);
    const wake = stem_liveness.wakeOf(&sup, ingress_idx) orelse return error.NoWakeObject;

    // Wait for the tile to park: tk_wake_ring only lands on a waiter while
    // the owner is parked (sleeping == 1), so publishing before that would
    // prove nothing about the wake path.
    const t0 = util.process.monotonicNanos();
    while (wake.sleeping == 0) {
        if (@as(u64, @intCast(util.process.monotonicNanos() - t0)) >= park_wait_ns) return error.TileNeverParked;
        util.process.sleepNanos(1 * std.time.ns_per_ms);
    }

    const rung_before = wake.rung_cnt;
    const published_before = sup.snapshotProcessMetrics().api_published;

    // One valid event into the parked tile's input, as the harness publishes:
    // whole-fragment control bits, event signature 0 (TK_LINK_SIG_EVENT).
    const ev = ingest.policyUpdateEvent(.{
        .op = c_abi.tkpoly.op_create,
        .max_order_notional_cents = ingest.default_policy_limit_cents,
        .max_ticker_bps = ingest.default_max_ticker_bps,
        .max_sector_bps = 0,
    }, 0);
    var backpressure: std.atomic.Value(u64) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);
    const whole = c_abi.multipart.ctlBits(true, true);
    try producer.publishFragment(std.mem.asBytes(&ev), 0, whole, &backpressure, &stop, null);

    // The producer's ring (Task 6) wakes the parked tile: rung_cnt advances.
    const t1 = util.process.monotonicNanos();
    while (wake.rung_cnt == rung_before) {
        if (@as(u64, @intCast(util.process.monotonicNanos() - t1)) >= wake_wait_ns) return error.ParkedTileNotRung;
        util.process.sleepNanos(200 * std.time.ns_per_us);
    }

    // The fragment is consumed: tkgate forwarded it to tkings.
    const t2 = util.process.monotonicNanos();
    while (sup.snapshotProcessMetrics().api_published <= published_before) {
        if (@as(u64, @intCast(util.process.monotonicNanos() - t2)) >= wake_wait_ns) return error.FragmentNotConsumed;
        util.process.sleepNanos(200 * std.time.ns_per_us);
    }

    try expectNoCrash(&sup);
}

/// The lost wake-up stress test runs the spine with a 1 s park timeout (plan,
/// Task 2 item 3), so a wake-up the handshake loses shows as a delay of about
/// a second, far from any scheduling jitter. The HALT test uses 3 s, so a HALT
/// the supervisor does not ring keeps tiles alive past the supervisor's stop
/// grace (at most 2 s). An idle parked tile heartbeats once per timeout, so
/// each run's stale threshold sits well above its timeout.
const stress_park_timeout_ns: u64 = 1 * std.time.ns_per_s;
const halt_park_timeout_ns: u64 = 3 * std.time.ns_per_s;

fn startLongParkPipeline(sup: *Supervisor, run_dir: []const u8, park_timeout_ns: u64) !void {
    var workspace_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 0,
        .heartbeat_stale_after_ns = 4 * park_timeout_ns,
        .park_timeout_ns = park_timeout_ns,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&workspace_buf),
        .metric_port = util.nextMetricPort(),
    });
}

/// Waits until every stem tile has parked at least once and is parked now.
fn waitEveryStemTileParked(sup: *Supervisor) !void {
    const t0 = util.process.monotonicNanos();
    for (0..sup.monitor().len) |idx| {
        if (!stem_liveness.isStem(idx, sup)) continue;
        const w = stem_liveness.wakeOf(sup, idx) orelse return error.NoWakeObject;
        while (@atomicLoad(u64, &w.park_cnt, .acquire) == 0 or @atomicLoad(u32, &w.sleeping, .acquire) == 0) {
            if (@as(u64, @intCast(util.process.monotonicNanos() - t0)) >= park_wait_ns) return error.TileNeverParked;
            util.process.sleepNanos(1 * std.time.ns_per_ms);
        }
    }
}

/// Fragments in the stress run, and the gap range between them (plan, Task 2
/// item 3): random gaps let a publish land in every phase of the consumer's
/// spin -> flush -> park cycle, including the window between marking itself
/// parked and waiting.
const stress_event_count: u64 = 1000;
const stress_gap_max_ns: u64 = 30 * std.time.ns_per_ms;
/// Every fragment must be audited within this of its publish. A lost wake-up
/// costs one 1 s park timeout at some hop; the spine crosses in about a
/// millisecond.
const stress_deadline_ns: u64 = 100 * std.time.ns_per_ms;
/// Fixed so a failure reproduces; printed with the result.
const stress_seed: u64 = 0x7469636b6f6e69;

test "stem_heartbeat: no wake-up is lost: 1000 sparse events each cross the spine well inside one park timeout" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    try startLongParkPipeline(&sup, run_dir, stress_park_timeout_ns);
    try stem_liveness.expectStemTilesAlive(&sup);

    const wksp = sup.mainWorkspace() orelse return error.NoProcessState;
    var producer = try rt.link.Producer.join(wksp, try sup.linkHandles(try ingest.ingestInputChannel(sup.topo)));
    defer producer.leave();
    var backpressure: std.atomic.Value(u64) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);
    const whole = c_abi.multipart.ctlBits(true, true);

    // tkpoly allows no order before the policy create; it is not a sample.
    const policy = ingest.policyUpdateEvent(.{
        .op = c_abi.tkpoly.op_create,
        .max_order_notional_cents = ingest.default_policy_limit_cents,
        .max_ticker_bps = ingest.default_max_ticker_bps,
        .max_sector_bps = 0,
    }, 0);
    try producer.publishFragment(std.mem.asBytes(&policy), 0, whole, &backpressure, &stop, null);
    try stem_liveness.waitAudited(&sup, 1);

    var prng = std.Random.DefaultPrng.init(stress_seed);
    const random = prng.random();
    var worst_ns: u64 = 0;
    var i: u64 = 0;
    while (i < stress_event_count) : (i += 1) {
        util.process.sleepNanos(random.uintAtMost(u64, stress_gap_max_ns));
        const order = ingest.orderEvent(.{ .event_count = stress_event_count, .policy_limit_cents = ingest.default_policy_limit_cents }, i + 1);
        const start = util.process.monotonicNanos();
        try producer.publishFragment(std.mem.asBytes(&order), 0, whole, &backpressure, &stop, null);
        while (sup.snapshotProcessMetrics().audited < i + 2) {
            const waited: u64 = @intCast(util.process.monotonicNanos() - start);
            if (waited >= stress_deadline_ns) {
                std.debug.print("stem_heartbeat: event {d} not audited within {d} ms (seed {x})\n", .{ i, stress_deadline_ns / std.time.ns_per_ms, stress_seed });
                return error.WakeUpLost;
            }
            util.process.sleepNanos(20 * std.time.ns_per_us);
        }
        worst_ns = @max(worst_ns, @as(u64, @intCast(util.process.monotonicNanos() - start)));
    }
    std.debug.print("stem_heartbeat: {d} sparse events, worst publish-to-audited {d} us (seed {x})\n", .{ stress_event_count, worst_ns / std.time.ns_per_us, stress_seed });
    try expectNoCrash(&sup);
}

/// HALT of a fully parked topology completes within this. Without the
/// supervisor's ring each tile would see HALT only at its next 3 s park
/// timeout, past the stop grace, and be force-terminated; with it, stopProcess
/// is bounded by process exit and the supervisor's 5 ms reap poll: 73 ms on
/// linux-x86 (Task 7). The bound leaves a wide margin for slower hosts.
const halt_parked_max_ns: u64 = 1 * std.time.ns_per_s;

test "stem_heartbeat: HALT of a fully parked topology completes promptly" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer sup.deinit();
    // No expectStemTilesAlive here: a tile parked for 3 s heartbeats less often
    // than its 2 s advance window. Parking itself proves each stem tile loops.
    try startLongParkPipeline(&sup, run_dir, halt_park_timeout_ns);
    try waitEveryStemTileParked(&sup);

    const t0 = util.process.monotonicNanos();
    try sup.stopProcess();
    const elapsed: u64 = @intCast(util.process.monotonicNanos() - t0);
    std.debug.print("stem_heartbeat: HALT of a parked topology took {d} us\n", .{elapsed / std.time.ns_per_us});

    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
    try std.testing.expect(elapsed < halt_parked_max_ns);
}
