/// Park/wake performance measurements (plan Task 2, items 1+4; Task 7).
///
/// Records the numbers the park/wake change was measured against on the
/// bounded-backoff idle loop, and that Task 7 re-measures with tiles parking
/// (doc/execution/plans/stem-idle-park-wake.md):
///
///   * idle cost: a full event-spine run idle for 10 s. Per-tile CPU time
///     comes from the OS process stats (c_abi.os_stats), the wake counters
///     from each tile's wake object in the shared workspace: an idle parked
///     tile wakes about once per 10 ms park timeout.
///   * first-event latency: the time from publishing one event into an idle
///     spine until tkaudt audits it, both after a 1 s quiet spell and with
///     events at fixed 10 ms gaps.
///   * saturated throughput: events per second draining a back-to-back run.
///
/// These are baselines, not guards: the test prints the numbers and asserts
/// only that the run completed and every tile stopped cleanly. Task 7
/// re-runs this and compares. Linux-only like the rest of the perf lane.
const std = @import("std");
const rt = @import("runtime");
const tile_ids = rt.tile_ids;
const supervisor_mod = @import("supervisor");
const util = @import("util");
const topologies = @import("topologies");
const ingest = @import("ingest_harness");
const c_abi = @import("c_abi");

const Supervisor = supervisor_mod.Supervisor;
const TkEvent = ingest.TkEvent;

/// The idle window the plan names: 10 s.
const idle_window_ns: u64 = 10 * std.time.ns_per_s;
/// The quiet spell before the measured first event.
const quiet_spell_ns: u64 = 1 * std.time.ns_per_s;
/// Fixed gap between events in the paced first-event-latency sample.
const paced_gap_ns: u64 = 10 * std.time.ns_per_ms;
/// Events in the saturated-throughput run: enough that the drain, timed from
/// the first audited event to the last, is long against the 5 ms poll.
const saturate_event_count: u64 = 4096;
/// Events published at 10 ms gaps in the paced latency sample.
const paced_event_count: u64 = 20;

/// Boot margin: a time-sliced host boots every tile process well within it
/// (stem_liveness uses 10 s; this run has no staleness clock to race).
const boot_timeout_ns: i64 = 10 * std.time.ns_per_s;
const poll_ns: u64 = 5 * std.time.ns_per_ms;
/// Tight poll for the latency samples: the measurement is the spine crossing,
/// so the poll step must stay far below it.
const latency_poll_ns: u64 = 20 * std.time.ns_per_us;
/// Latency give-up bound. A parked tile is woken by its producer, so a spine
/// crossing lands in microseconds-to-milliseconds; 5 s is a stall detector,
/// not a performance bound.
const latency_timeout_ns: i64 = 5 * std.time.ns_per_s;

/// A tile's wake object (shim/tk_wake.h). Read-only here: the test process
/// never parks or rings, it only reports.
const WakeCounters = c_abi.wake.Wake;

const tile_exe = "build/zig-out/bin/tickoni-supervisor";

/// The caller owns `ws_buf`: `nextWorkspaceName` returns a slice into it, and
/// the config outlives this helper's frame.
fn processConfig(run_dir: []const u8, event_count: u64, ws_buf: []u8) supervisor_mod.ProcessConfig {
    return .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = tile_exe,
        .metric_port = util.nextMetricPort(),
        .workspace_name = util.nextWorkspaceName(ws_buf),
    };
}

/// The Firedancer tile index of the descriptor tile at `idx`, or null. The
/// pod key behind the wake object is keyed by Firedancer tile index, which
/// differs from the descriptor index when topo_build reorders tiles.
fn fdIdxOf(sup: *const Supervisor, idx: usize) ?usize {
    const topo = sup.getTopo() orelse return null;
    const tile = sup.topo.tiles[idx];
    var name_buf: [8]u8 = undefined;
    const fd_idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, tile.name.slice()), tile.kind_id);
    if (fd_idx == c_abi.topob.not_found) return null;
    return fd_idx;
}

/// Reads one tile's wake counters from its wake object in the shared
/// workspace. Null when the tile has no wake object (a topology bug: Task 4
/// gives every tile exactly one).
fn wakeCountersOf(sup: *const Supervisor, idx: usize) ?*const WakeCounters {
    const fd_idx = fdIdxOf(sup, idx) orelse return null;
    const topo = sup.getTopo() orelse return null;
    const obj_id = c_abi.topob.topoWakeObj(topo, fd_idx);
    if (obj_id == c_abi.topob.not_found) return null;
    const laddr = c_abi.topob.topoObjLaddr(topo, obj_id);
    return @ptrCast(@alignCast(laddr));
}

/// Per-tile CPU nanoseconds from the OS process stats. Null when the tile
/// has no live child (it already exited or never started).
fn cpuNanosOf(sup: *const Supervisor, idx: usize) ?u64 {
    const pid = sup.monitor()[idx].pid orelse return null;
    const numeric = util.os_api.processDiagnosticPid(pid);
    return c_abi.os_stats.processCpuNanos(numeric) catch null;
}

/// Waits until every tile process is up (a child pid exists and the tile is
/// not crashed). Fails by name on a crash or at the deadline.
fn waitBooted(sup: *Supervisor) !void {
    const deadline = util.process.monotonicNanos() + boot_timeout_ns;
    for (sup.topo.tiles, 0..) |tile, idx| {
        while (true) {
            const h = sup.monitor()[idx];
            if (h.state == .crashed) {
                std.debug.print("idle_park_baseline: {s} crashed during boot\n", .{tile.name.slice()});
                return error.TileCrashedDuringBoot;
            }
            if (h.pid != null) break;
            if (util.process.monotonicNanos() >= deadline) {
                std.debug.print("idle_park_baseline: {s} never started (state={s})\n", .{ tile.name.slice(), @tagName(h.state) });
                return error.BootTimeout;
            }
            util.process.sleepNanos(poll_ns);
        }
    }
}

/// Joins the externally fed link and publishes one event, as a producer tile
/// would. Returns the producer so the caller can keep publishing.
fn joinProducer(sup: *Supervisor) !rt.link.Producer {
    const wksp = sup.mainWorkspace() orelse return error.NoProcessState;
    const handles = try sup.linkHandles(try ingest.ingestInputChannel(sup.topo));
    return try rt.link.Producer.join(wksp, handles);
}

fn publishEvent(producer: *rt.link.Producer, ev: *const TkEvent, backpressure: *std.atomic.Value(u64), stop: *const std.atomic.Value(bool)) !void {
    const whole = c_abi.multipart.ctlBits(true, true);
    try producer.publishFragment(std.mem.asBytes(ev), 0, whole, backpressure, stop, null);
}

/// Waits until the run has audited at least `expected` events, returning the
/// nanoseconds between `start_ns` and the crossing. Fails at the deadline
/// instead of returning with fewer events audited.
fn waitAuditedFrom(sup: *Supervisor, expected: u64, start_ns: i64) !u64 {
    const deadline = util.process.monotonicNanos() + latency_timeout_ns;
    while (true) {
        if (sup.snapshotProcessMetrics().audited >= expected) {
            return @intCast(util.process.monotonicNanos() - start_ns);
        }
        if (util.process.monotonicNanos() >= deadline) return error.LatencyTimeout;
        util.process.sleepNanos(latency_poll_ns);
    }
}

/// Measurement 1: idle cost. Starts a full event-spine run with no events,
/// lets it idle for the window, and reports per-tile CPU time and wake
/// counters. The run is torn down with the supervisor's HALT.
fn measureIdleCost(run_dir: []const u8) !void {
    var sup = try Supervisor.init(std.testing.allocator, topologies.eventSpineProcess());
    defer sup.deinit();

    var ws_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, processConfig(run_dir, 0, &ws_buf));
    try waitBooted(&sup);

    // A settle gap so boot-time CPU (workspace joins, first frames) is not
    // charged to the idle window.
    util.process.sleepNanos(quiet_spell_ns);

    var cpu_before: [64]?u64 = undefined;
    var wake_before: [64]?WakeCounters = undefined;
    for (&cpu_before) |*slot| slot.* = null;
    for (&wake_before) |*slot| slot.* = null;
    const tile_cnt = sup.topo.tiles.len;
    std.debug.assert(tile_cnt <= cpu_before.len);
    for (0..tile_cnt) |idx| {
        cpu_before[idx] = cpuNanosOf(&sup, idx);
        if (wakeCountersOf(&sup, idx)) |w| wake_before[idx] = w.*;
    }

    const window_start = util.process.monotonicNanos();
    util.process.sleepNanos(idle_window_ns);
    const window_end = util.process.monotonicNanos();
    const window_ns: u64 = @intCast(window_end - window_start);

    std.debug.print("\n=== idle cost: {d}-tile event spine, {d} ms window ===\n", .{ tile_cnt, window_ns / std.time.ns_per_ms });
    var total_cpu_ns: u64 = 0;
    for (sup.topo.tiles, 0..) |tile, idx| {
        const after = cpuNanosOf(&sup, idx);
        const before = cpu_before[idx];
        var line_buf: [256]u8 = undefined;
        if (after != null and before != null) {
            const used = after.? -% before.?;
            total_cpu_ns += used;
            const pct = @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(window_ns)) * 100.0;
            const line = std.fmt.bufPrint(&line_buf, "  {s:<8} cpu={d:>10} us  ({d:.2}% of one core)\n", .{ tile.name.slice(), used / 1000, pct }) catch unreachable;
            std.debug.print("{s}", .{line});
        } else {
            const line = std.fmt.bufPrint(&line_buf, "  {s:<8} cpu=n/a (no child pid or stats)\n", .{tile.name.slice()}) catch unreachable;
            std.debug.print("{s}", .{line});
        }
        if (wakeCountersOf(&sup, idx)) |w| {
            const pb = if (wake_before[idx]) |b| b.park_cnt else 0;
            const rb = if (wake_before[idx]) |b| b.rung_cnt else 0;
            const tb = if (wake_before[idx]) |b| b.timeout_cnt else 0;
            const wline = std.fmt.bufPrint(&line_buf, "           wake: park=+{d} rung=+{d} timeout=+{d} (per {d} ms)\n", .{ w.park_cnt - pb, w.rung_cnt - rb, w.timeout_cnt - tb, window_ns / std.time.ns_per_ms }) catch unreachable;
            std.debug.print("{s}", .{wline});
        } else {
            std.debug.print("           wake: no wake object (topology bug)\n", .{});
        }
    }
    const total_pct = @as(f64, @floatFromInt(total_cpu_ns)) / @as(f64, @floatFromInt(window_ns)) * 100.0;
    std.debug.print("  TOTAL      cpu={d:>10} us  ({d:.2}% of one core aggregate)\n", .{ total_cpu_ns / 1000, total_pct });
    const wakeups = totalWakeups(&sup, &wake_before);
    const per_s = @as(f64, @floatFromInt(wakeups)) / (@as(f64, @floatFromInt(window_ns)) / 1e9);
    std.debug.print("  wake-ups: {d} in the window = {d:.0}/s total, {d:.0}/s per tile\n", .{ wakeups, per_s, per_s / @as(f64, @floatFromInt(tile_cnt)) });

    // Every tile must still be alive and uncrashed at HALT: an idle tile that
    // died or wedged would invalidate the whole measurement.
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    sup.stopProcess() catch @panic("unresolved child");
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
}

/// Wake-ups (rung plus timed out) of every tile over the window.
fn totalWakeups(sup: *const Supervisor, wake_before: *const [64]?WakeCounters) u64 {
    var total: u64 = 0;
    for (sup.topo.tiles, 0..) |_, idx| {
        if (wakeCountersOf(sup, idx)) |w| {
            const rb = if (wake_before[idx]) |b| b.rung_cnt else 0;
            const tb = if (wake_before[idx]) |b| b.timeout_cnt else 0;
            total += (w.rung_cnt - rb) + (w.timeout_cnt - tb);
        }
    }
    return total;
}

/// Measurement 2: first-event latency. Starts the spine, lets it go quiet,
/// then publishes one event and measures publish-to-audited. Sampled twice:
/// after a 1 s quiet spell, and across events at fixed 10 ms gaps.
fn measureFirstEventLatency(run_dir: []const u8) !void {
    var sup = try Supervisor.init(std.testing.allocator, topologies.eventSpineProcess());
    defer sup.deinit();

    // event_count 0 disables the event gates: tiles idle until HALT, so the
    // run stays alive across the quiet spell and the paced sample.
    var ws_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, processConfig(run_dir, 0, &ws_buf));
    try waitBooted(&sup);

    var producer = try joinProducer(&sup);
    var backpressure: std.atomic.Value(u64) = .init(0);
    var stop: std.atomic.Value(bool) = .init(false);
    // leave() touches the shared workspace, so it must run before stopProcess
    // unmaps it: no defer here.

    // The policy create is the spine's first event and tkpoly needs it before
    // any order is allowed; it is not a latency sample.
    const policy = ingest.policyUpdateEvent(.{
        .op = c_abi.tkpoly.op_create,
        .max_order_notional_cents = ingest.default_policy_limit_cents,
        .max_ticker_bps = ingest.default_max_ticker_bps,
        .max_sector_bps = 0,
    }, 0);
    const policy_start = util.process.monotonicNanos();
    try publishEvent(&producer, &policy, &backpressure, &stop);
    _ = try waitAuditedFrom(&sup, 1, policy_start);

    // Sample A: one event after a 1 s quiet spell.
    util.process.sleepNanos(quiet_spell_ns);
    const order_a = ingest.orderEvent(.{ .event_count = 1, .policy_limit_cents = ingest.default_policy_limit_cents }, 0);
    const start_a = util.process.monotonicNanos();
    try publishEvent(&producer, &order_a, &backpressure, &stop);
    const latency_a = try waitAuditedFrom(&sup, 2, start_a);

    // Sample B: events at fixed 10 ms gaps. Each publish is timestamped and
    // the audited crossing measured, so the spine crossing per event is the
    // quantity, not the gap.
    var latencies_b: [paced_event_count]u64 = undefined;
    var expected: u64 = 2;
    for (&latencies_b) |*sample| {
        const order = ingest.orderEvent(.{ .event_count = paced_event_count, .policy_limit_cents = ingest.default_policy_limit_cents }, expected);
        const start_b = util.process.monotonicNanos();
        try publishEvent(&producer, &order, &backpressure, &stop);
        sample.* = try waitAuditedFrom(&sup, expected + 1, start_b);
        expected += 1;
        util.process.sleepNanos(paced_gap_ns);
    }

    var sorted = latencies_b;
    std.sort.pdq(u64, &sorted, {}, std.sort.asc(u64));
    const median_b = sorted[sorted.len / 2];
    const max_b = sorted[sorted.len - 1];

    std.debug.print("\n=== first-event latency (event spine, publish-to-audited) ===\n", .{});
    var buf: [256]u8 = undefined;
    const line_a = std.fmt.bufPrint(&buf, "  after 1 s quiet spell: {d} us\n", .{latency_a / 1000}) catch unreachable;
    std.debug.print("{s}", .{line_a});
    const line_b = std.fmt.bufPrint(&buf, "  at 10 ms gaps ({d} events): median={d} us max={d} us\n", .{ paced_event_count, median_b / 1000, max_b / 1000 }) catch unreachable;
    std.debug.print("{s}", .{line_b});

    stop.store(true, .release);
    // leave() touches the shared workspace, so it runs before stopProcess
    // unmaps it.
    producer.leave();
    sup.stopProcess() catch @panic("unresolved child");
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
}

/// Measurement 3: saturated throughput. Drains a back-to-back run and reports
/// events per second over the drain alone, from the first audited event to the
/// last, so process boot is not part of it. This is the number D3's 2%
/// regression budget is spent against in Task 7.
fn measureSaturatedThroughput(run_dir: []const u8) !void {
    var sup = try Supervisor.init(std.testing.allocator, topologies.eventSpineProcess());
    defer sup.deinit();

    var feed: ingest.Harness = .{};
    defer feed.finish();
    var ws_buf: [16]u8 = undefined;
    try ingest.startOrderRun(&sup, &feed, processConfig(run_dir, saturate_event_count, &ws_buf), .{ .policy_limit_cents = ingest.default_policy_limit_cents });

    const expected = saturate_event_count + 1; // the policy create rides along
    const max_polls: u32 = 12000;
    var poll: u32 = 0;
    var first_ns: ?i64 = null;
    var first_audited: u64 = 0;
    // Per-tile CPU over the drain: which tiles the drain keeps busy.
    var cpu_first: [64]?u64 = @splat(null);
    const tile_cnt = sup.topo.tiles.len;
    std.debug.assert(tile_cnt <= cpu_first.len);
    while (poll < max_polls) : (poll += 1) {
        const audited = sup.snapshotProcessMetrics().audited;
        if (first_ns == null and audited > 0) {
            first_ns = util.process.monotonicNanos();
            first_audited = audited;
            for (0..tile_cnt) |idx| cpu_first[idx] = cpuNanosOf(&sup, idx);
        }
        if (audited >= expected) break;
        util.process.sleepNanos(1 * std.time.ns_per_ms);
    }
    var cpu_drain: [64]?u64 = @splat(null);
    for (0..tile_cnt) |idx| {
        if (cpu_first[idx]) |before| {
            if (cpuNanosOf(&sup, idx)) |after| cpu_drain[idx] = after -% before;
        }
    }

    const metrics = sup.snapshotProcessMetrics();
    const start_ns = first_ns orelse return error.NothingAudited;
    const elapsed_ns = std.math.cast(u64, util.process.monotonicNanos() - start_ns) orelse return error.DurationOverflow;
    const drained = expected - first_audited;
    feed.finish();
    sup.stopProcess() catch @panic("unresolved child");

    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
        try std.testing.expectEqual(rt.tile.CrashReason.none, h.crashed_because);
    }
    try std.testing.expectEqual(expected, metrics.produced);
    try std.testing.expectEqual(expected, metrics.audited);

    const eps = @as(f64, @floatFromInt(drained)) / (@as(f64, @floatFromInt(elapsed_ns)) / 1e9);
    std.debug.print("\n=== saturated throughput (event spine, back-to-back, drain only) ===\n", .{});
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "  {d} events drained in {d} ms = {d:.1} events/s\n", .{ drained, elapsed_ns / std.time.ns_per_ms, eps }) catch unreachable;
    std.debug.print("{s}", .{line});
    for (sup.topo.tiles, 0..) |tile, idx| {
        const used = cpu_drain[idx] orelse continue;
        const pct = @as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(elapsed_ns)) * 100.0;
        const tline = std.fmt.bufPrint(&buf, "  {s:<8} cpu over the drain: {d:.1}% of one core\n", .{ tile.name.slice(), pct }) catch unreachable;
        std.debug.print("{s}", .{tline});
    }
}

test "idle_park_baseline: idle cost, first-event latency, saturated throughput" {
    // One test block, three sequential measurements: they share the host, and
    // parallel supervisors would race on metric ports and workspace names.
    var tmp = util.tmpDir();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    try measureIdleCost(run_dir);
    try measureFirstEventLatency(run_dir);
    try measureSaturatedThroughput(run_dir);
}
