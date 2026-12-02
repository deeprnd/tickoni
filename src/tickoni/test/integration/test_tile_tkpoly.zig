/// Process integration contracts for tkpoly's fd_stem lifecycle and policy
/// decisions. The tests read tile identity from the configured topology.
const std = @import("std");
const c_abi = @import("c_abi");
const rt = @import("runtime");
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const capenv = @import("capability").envelope;
const topologies = @import("topologies");
const util = @import("util");

const Supervisor = supervisor_mod.Supervisor;
const ProcessConfig = supervisor_mod.ProcessConfig;

/// One run: the supervisor's configuration plus the producer's test-only
/// order injection. The harness feeds tkings (its only source); no tile is
/// configured to generate events.
const RunConfig = struct {
    run_dir: []const u8,
    manifest: rt.manifest.Manifest,
    event_count: u64 = 10_000,
    policy_limit_cents: i64 = 100_000,
    workspace_name: ?[]const u8 = null,
    tile_exe_path: ?[]const u8 = null,
    metric_port: u16 = 7999,
    duplicate: ?@import("tiles").DuplicateConfig = null,
    inject_malformed: bool = false,

    fn process(self: RunConfig) ProcessConfig {
        return .{
            .run_dir = self.run_dir,
            .manifest = self.manifest,
            .event_count = self.event_count,
            .workspace_name = self.workspace_name,
            .tile_exe_path = self.tile_exe_path,
            .metric_port = self.metric_port,
        };
    }

    fn orders(self: RunConfig) ingest.OrderOptions {
        return .{
            .duplicate = self.duplicate,
            .inject_malformed = self.inject_malformed,
            .policy_limit_cents = self.policy_limit_cents,
        };
    }
};

/// The harness creates the trading order policy (`policy_admin`,
/// `policy_limit_cents`, 5% per ticker, 20% per sector) ahead of the orders,
/// so it is the first source offset and audit record and every order's own
/// index is one higher on the chain.
const policy_events: u64 = 1;

const max_polls: u32 = 400;
const poll_interval_ns: u64 = 5 * std.time.ns_per_ms;
fn policyTileIndex(sup: *const Supervisor) usize {
    for (sup.topo.tiles, 0..) |tile, i| {
        if (tile.name.eql(rt.tile_ids.tkpoly)) return i;
    }
    unreachable; // Every fixture in this file configures tkpoly.
}
const tkpoly_id = [_]u8{ 't', 'k', 'p', 'o', 'l', 'y' };
const tknorm_id = [_]u8{ 't', 'k', 'n', 'o', 'r', 'm' };
const tkdedu_id = [_]u8{ 't', 'k', 'd', 'e', 'd', 'u' };

fn auditScratch(sup: *Supervisor) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const tile_id = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, "tkaudt"), 0);
    if (tile_id == c_abi.topob.not_found) return error.AuditTileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, tile_id));
}

fn waitForAudit(sup: *Supervisor, event_count: u64) void {
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count) return;
        util.process.sleepNanos(poll_interval_ns);
    }
}

fn startPipeline(sup: *Supervisor, feed: *Harness, run_dir: []const u8, config: RunConfig) !void {
    var workspace_buf: [16]u8 = undefined;
    var run_config = config;
    run_config.run_dir = run_dir;
    run_config.tile_exe_path = "build/zig-out/bin/tickoni-supervisor";
    run_config.workspace_name = util.nextWorkspaceName(&workspace_buf);
    run_config.metric_port = util.nextMetricPort();
    try ingest.startOrderRun(sup, feed, run_config.process(), run_config.orders());
}

fn assertNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |handle| try std.testing.expect(handle.state != .crashed);
}

/// The C normalizer's stable source-event hash of stream offset `offset`,
/// from the synthetic stream's mirror (`tiles.stableEventHash`, kept equal to
/// tknorm by c_abi/tknorm.zig's parity test), so the audit assertion detects a
/// missing or substituted source hash.
fn expectedSourceHash(config: RunConfig, offset: u64) u64 {
    const tiles = @import("tiles");
    return tiles.stableEventHash(tiles.syntheticOrderIntent(.{
        .event_count = config.event_count,
        .policy_limit_cents = ingest.default_policy_limit_cents,
        .duplicate = config.duplicate,
    }, offset));
}

fn expectRecord(
    sup: *Supervisor,
    config: RunConfig,
    index: usize,
    outcome: u8,
    producer: [6]u8,
) !void {
    // `index` is the order's index in the synthetic stream; its audit record
    // follows the policy create record(s).
    const record = index + policy_events;
    const scratch = try auditScratch(sup);
    try std.testing.expectEqual(@as(u64, record), c_abi.tkaudit.recordSeq(scratch, record));
    try std.testing.expectEqual(@as(u64, record), c_abi.tkaudit.recordSourceOffset(scratch, record));
    try std.testing.expectEqual(outcome, c_abi.tkaudit.recordOutcome(scratch, record));
    try std.testing.expectEqual(expectedSourceHash(config, index), c_abi.tkaudit.recordSourceEventHash(scratch, record));

    var actual_producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(scratch, record, &actual_producer);
    try std.testing.expectEqualSlices(u8, &producer, &actual_producer);

    try std.testing.expectEqual(
        c_abi.tkaudit.recordHash(scratch, record - 1),
        c_abi.tkaudit.recordPrevHash(scratch, record),
    );
    try std.testing.expect(c_abi.tkaudit.recordHash(scratch, record) != 0);
}

test "tkpoly_integration: equality at the signed limit allows" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 1 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 0), metrics.denied);
    try std.testing.expectEqual(@as(u64, 2), metrics.audited);
    try assertNoCrash(&sup);
    try std.testing.expectEqual(@as(usize, 2), c_abi.tkaudit.recordCount(try auditScratch(&sup)));
    try expectRecord(&sup, config, 0, c_abi.tkaudit.POLICY_ALLOW, tkpoly_id);
}

test "tkpoly_integration: signed amount above limit denies" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 1, .policy_limit_cents = 999 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 2), metrics.audited);
    try assertNoCrash(&sup);
    try expectRecord(&sup, config, 0, c_abi.tkaudit.POLICY_DENY, tkpoly_id);
}

test "tkpoly_integration: malformed decision has precedence and keeps tknorm attribution" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 1,
        .inject_malformed = true,
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 0), metrics.denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.invalid);
    try std.testing.expectEqual(@as(u64, 2), metrics.audited);
    try assertNoCrash(&sup);
    try expectRecord(&sup, config, 0, c_abi.tkaudit.POLICY_MALFORMED_DROP, tknorm_id);
}

test "tkpoly_integration: duplicate has precedence over an amount denial" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 2,
        .policy_limit_cents = 999,
        .duplicate = .{ .offset = 1, .source = 0 },
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.duplicates);
    try std.testing.expectEqual(@as(u64, 3), metrics.audited);
    try assertNoCrash(&sup);
    try expectRecord(&sup, config, 0, c_abi.tkaudit.POLICY_DENY, tkpoly_id);
    try expectRecord(&sup, config, 1, c_abi.tkaudit.POLICY_DUPLICATE_DROP, tkdedu_id);
}

test "tkpoly_integration: combined branch evidence preserves sequence and chain" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 8,
        .duplicate = .{ .offset = 3, .source = 1 },
        .inject_malformed = true,
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 5), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.duplicates);
    try std.testing.expectEqual(@as(u64, 1), metrics.invalid);
    try std.testing.expectEqual(@as(u64, 9), metrics.audited);
    try assertNoCrash(&sup);
    try std.testing.expectEqual(@as(usize, 9), c_abi.tkaudit.recordCount(try auditScratch(&sup)));

    for (0..8) |index| {
        const outcome: u8 = switch (index) {
            3 => c_abi.tkaudit.POLICY_DUPLICATE_DROP,
            5 => c_abi.tkaudit.POLICY_MALFORMED_DROP,
            7 => c_abi.tkaudit.POLICY_DENY,
            else => c_abi.tkaudit.POLICY_ALLOW,
        };
        const producer = if (index == 5) tknorm_id else if (index == 3) tkdedu_id else tkpoly_id;
        try expectRecord(&sup, config, index, outcome, producer);
    }
}

// Expected-red before the Phase 6 dispatcher cutover.  The generic policy
// callback has consumed and audited the bounded input, but remains running
// until the supervisor publishes CNC HALT.  Do not skip this test: when
// tkpoly is routed through its stem descriptor, the assertion must pass
// unchanged.
test "tkpoly_integration: positive event count naturally stops tkpoly after final publication" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 1 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);
    try std.testing.expectEqual(@as(u64, 2), sup.snapshotProcessMetrics().audited);
    try expectRecord(&sup, config, 0, c_abi.tkaudit.POLICY_ALLOW, tkpoly_id);

    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// P4.2 — The policy create event reaches the policy child.
// N=4, limit=1001: offsets 0/1 (amount 1000/1001) allowed, offsets 2/3 (amount
// 1002/1003) denied.  Proves the harness's policy create event reaches a real
// child process and that tkpoly applies the limit it carries.
test "tkpoly_integration: non-default limit in child allows 1000/1001 denies 1002/1003" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 4, .policy_limit_cents = 1_001 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 2), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 2), metrics.denied);
    try std.testing.expectEqual(@as(u64, 5), metrics.audited);
    try assertNoCrash(&sup);

    // Verify exact outcome per offset: 0→allow, 1→allow, 2→deny, 3→deny.
    try expectRecord(&sup, config, 0, c_abi.tkaudit.POLICY_ALLOW, tkpoly_id);
    try expectRecord(&sup, config, 1, c_abi.tkaudit.POLICY_ALLOW, tkpoly_id);
    try expectRecord(&sup, config, 2, c_abi.tkaudit.POLICY_DENY, tkpoly_id);
    try expectRecord(&sup, config, 3, c_abi.tkaudit.POLICY_DENY, tkpoly_id);
}

// P4.4 — Prove configuration does not leak between runs.
// Reuse one workspace name after clean teardown with limits 1001 and 999.
// First run: 2 allowed/2 denied. Second run: 0 allowed/4 denied, with zero
// carried counters or limit state.
test "tkpoly_integration: configuration does not leak between runs" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const workspace_name = "wkinvest"; // fixed workspace for both runs

    // --- Run 1: limit=1001, N=4 → 2 allowed / 2 denied ---
    const config1 = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 4,
        .policy_limit_cents = 1_001,
        .workspace_name = workspace_name,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .metric_port = util.nextMetricPort(),
    };

    var sup1 = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup1, &feed, config1.process(), config1.orders());
    waitForAudit(&sup1, config1.event_count + policy_events);

    const metrics1 = sup1.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 2), metrics1.allowed);
    try std.testing.expectEqual(@as(u64, 2), metrics1.denied);
    try std.testing.expectEqual(@as(u64, 5), metrics1.audited);
    try assertNoCrash(&sup1);

    // Full teardown: stop, deinit, clean up
    feed.finish();
    sup1.stopProcess() catch |err| @panic(@errorName(err));
    sup1.deinit();

    // --- Run 2: limit=999, N=4 → 0 allowed / 4 denied ---
    // Reuse the same workspace name. The limit setter must be reset to 999,
    // not carried over from the previous run's 1001.
    const config2 = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 4,
        .policy_limit_cents = 999,
        .workspace_name = workspace_name,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .metric_port = util.nextMetricPort(),
    };

    var sup2 = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    var feed2: Harness = .{};
    defer feed2.finish();
    try ingest.startOrderRun(&sup2, &feed2, config2.process(), config2.orders());
    waitForAudit(&sup2, config2.event_count + policy_events);

    const metrics2 = sup2.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics2.allowed);
    try std.testing.expectEqual(@as(u64, 4), metrics2.denied);
    try std.testing.expectEqual(@as(u64, 5), metrics2.audited);
    // The second run's create was applied, not refused as "exists": the first
    // run's policy (and version) did not carry over.
    try std.testing.expectEqual(@as(u64, 1), metrics2.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 0), metrics2.policy_updates_denied);
    try std.testing.expectEqual(@as(u64, 1), metrics2.policy_version);
    try std.testing.expectEqual(@as(u64, 999), metrics2.policyLimitCents(.usd));
    try assertNoCrash(&sup2);

    feed2.finish();
    sup2.stopProcess() catch |err| @panic(@errorName(err));
    sup2.deinit();
}

// P5.5 — Malformed-only runs self-exit: the tile counts the malformed event
// as processed (not allowed or denied) and reaches .stopped without external
// CNC HALT.
test "tkpoly_integration: malformed-only self-exit" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 1,
        .inject_malformed = true,
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 2), metrics.audited);
    try std.testing.expectEqual(@as(u64, 0), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 0), metrics.denied);
    try assertNoCrash(&sup);

    // Verify self-exit: the policy tile reaches .stopped without HALT.
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// P5.5 — Duplicate-final runs self-exit: the tile counts the duplicate as
// processed (not allowed or denied) and reaches .stopped without external CNC
// HALT.
test "tkpoly_integration: duplicate-final self-exit" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 2,
        .duplicate = .{ .offset = 1, .source = 0 },
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 3), metrics.audited);
    try std.testing.expectEqual(@as(u64, 1), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 0), metrics.denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.duplicates);
    try assertNoCrash(&sup);

    // Verify self-exit: the policy tile reaches .stopped without HALT.
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// P5.5 — Large event count proves bounded credit turnover across depth-64
// dcache reuse: N=128 publishes twice the link depth, so the output dcache
// wraps at `fd_dcache_compact_next` and every chunk is reused.
//
// The fixture (runtime.zig:syntheticOrderIntent) generates
// amount_cents = 1000 + offset, except offset 7, which is always
// policy_limit_cents + 1.  At the default limit (100_000) that makes offset
// 7 the only event above the limit: 127 allowed, 1 denied, 128 audited.
// The limit is deliberately left at its default here — overriding it to
// 1000 would put offsets 1..127 above the limit and turn this into a
// mass-denial case, which exercises the same transport but hides the
// allow path's chunk reuse.
test "tkpoly_integration: bounded credit turnover N=128" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 128,
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 127), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 0), metrics.duplicates);
    try std.testing.expectEqual(@as(u64, 0), metrics.invalid);
    try std.testing.expectEqual(@as(u64, 129), metrics.audited);
    try assertNoCrash(&sup);
}

// P6.2 — With a positive event count, tkpoly reaches .stopped on its own
// after the final publication, with no CNC HALT from the supervisor.
test "tkpoly_integration: positive event count naturally stops tkpoly at N=1" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 1 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(u64, 2), sup.snapshotProcessMetrics().audited);
    try std.testing.expectEqual(@as(usize, 2), c_abi.tkaudit.recordCount(scratch));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, c_abi.tkaudit.recordOutcome(scratch, policy_events));

    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// P5.6 — Preserve administrative HALT: event_count=0 leaves exhaustion
// disabled so the tile stays alive indefinitely.  It honors CNC HALT and
// stops cleanly without forced termination.
//
// P6.2 — that the supervisor selects the stem dispatcher for tkpoly is asserted in
// supervisor.zig's tileArgv tests, on every platform.
test "tkpoly_integration: administrative HALT with zero event count" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 0,
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);

    // Wait for the pipeline to start — policy tile should be running.
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .running or sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
        poll += 1;
    }
    if (poll >= max_polls) {
        return error.PolicyTileStartTimeout;
    }

    // Verify policy tile is alive (not crashed).
    const poly_state = sup.monitor()[policyTileIndex(&sup)].state;
    try std.testing.expect(poly_state != .crashed);

    // Send CNC HALT — verifies SHOULD_SHUTDOWN honors HALT.
    feed.finish();
    sup.stopProcess() catch |err| @panic(@errorName(err));

    // Policy must reach .stopped cleanly (not crashed).
    const final_state = sup.monitor()[policyTileIndex(&sup)].state;
    try std.testing.expectEqual(rt.tile.TileState.stopped, final_state);
}

// P6.4 — Prove final counters survive child reaping.  After the policy tile
// reaches .stopped naturally, call snapshotProcessMetrics() and read scratch
// to verify that CNC counter snapshots and audit-record counts are identical
// and consistent with the event-count budget.
//
// Verifies for every completed integration case:
//   1. processed=N  (allowed+denied+duplicates+invalid = event_count)
//   2. scratch record counts match CNC allowed/denied counters
//   3. CNC audited = event_count
//   4. no policy crash
test "tkpoly_integration: final counters survive child reaping" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // N=8 with mix: offset 0,1,2,4,6 allowed; offset 3 duplicate; offset 5 malformed; offset 7 deny
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = 8,
        .duplicate = .{ .offset = 3, .source = 1 },
        .inject_malformed = true,
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    // Wait for tkpoly to reach .stopped naturally.
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }

    // --- Read final CNC snapshots AFTER the child has reached .stopped ---
    const snap = sup.snapshotProcessMetrics();

    // --- 1. processed = event_count ---
    const processed = snap.allowed + snap.denied + snap.duplicates + snap.invalid;
    try std.testing.expectEqual(@as(u64, config.event_count), processed);

    // --- 2. scratch record counts match CNC counters ---
    const scratch = try auditScratch(&sup);
    const scratch_count = c_abi.tkaudit.recordCount(scratch);
    try std.testing.expectEqual(@as(usize, config.event_count + policy_events), scratch_count);

    // Count scratch outcomes by type.
    var scratch_allowed: usize = 0;
    var scratch_denied: usize = 0;
    var scratch_dups: usize = 0;
    var scratch_malformed: usize = 0;
    // The first record is the policy create; count the orders' only.
    for (policy_events..scratch_count) |i| {
        const outcome = c_abi.tkaudit.recordOutcome(scratch, @intCast(i));
        if (outcome == c_abi.tkaudit.POLICY_ALLOW) scratch_allowed += 1;
        if (outcome == c_abi.tkaudit.POLICY_DENY) scratch_denied += 1;
        if (outcome == c_abi.tkaudit.POLICY_DUPLICATE_DROP) scratch_dups += 1;
        if (outcome == c_abi.tkaudit.POLICY_MALFORMED_DROP) scratch_malformed += 1;
    }

    // CNC allowed/denied must match scratch counts.
    try std.testing.expectEqual(@as(u64, @intCast(scratch_allowed)), snap.allowed);
    try std.testing.expectEqual(@as(u64, @intCast(scratch_denied)), snap.denied);

    // --- 3. CNC audited = event_count ---
    try std.testing.expectEqual(@as(u64, config.event_count + policy_events), snap.audited);

    // --- 4. no policy crash ---
    try assertNoCrash(&sup);
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// P6.4 — Same reaping proof but with a single-event allow case (the simplest
// fixture). Proves even minimal runs preserve counters after child exit.
test "tkpoly_integration: final counters survive reaping — single allow" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 1 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    // Wait for tkpoly to reach .stopped.
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }

    // Read final CNC snapshot after child exit.
    const snap = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), snap.allowed);
    try std.testing.expectEqual(@as(u64, 0), snap.denied);
    try std.testing.expectEqual(@as(u64, 2), snap.audited);

    // Verify scratch matches.
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, 2), c_abi.tkaudit.recordCount(scratch));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, c_abi.tkaudit.recordOutcome(scratch, policy_events));

    // No crash, state is stopped.
    try assertNoCrash(&sup);
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// P6.4 — Reaping proof with a single-event deny case.
test "tkpoly_integration: final counters survive reaping — single deny" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const config = RunConfig{ .run_dir = run_dir, .manifest = rt.manifest.testing, .event_count = 1, .policy_limit_cents = 999 };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startPipeline(&sup, &feed, run_dir, config);
    waitForAudit(&sup, config.event_count + policy_events);

    // Wait for tkpoly to reach .stopped.
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.refreshProcessHealth();
        if (sup.monitor()[policyTileIndex(&sup)].state == .stopped) break;
        util.process.sleepNanos(poll_interval_ns);
    }

    // Read final CNC snapshot after child exit.
    const snap = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), snap.allowed);
    try std.testing.expectEqual(@as(u64, 1), snap.denied);
    try std.testing.expectEqual(@as(u64, 2), snap.audited);

    // Verify scratch matches.
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, 2), c_abi.tkaudit.recordCount(scratch));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DENY, c_abi.tkaudit.recordOutcome(scratch, policy_events));

    // No crash, state is stopped.
    try assertNoCrash(&sup);
    try std.testing.expectEqual(rt.tile.TileState.stopped, sup.monitor()[policyTileIndex(&sup)].state);
}

// Replay stability — the same authenticated input and the same signed policy
// limit must produce the same hash-chained audit records run after run.  No
// process-local timing or allocation order may leak into outcomes, source-event
// hashes, or the chain.
const replay_event_count: usize = 8;
const chain_len: usize = replay_event_count + policy_events;

/// One audit record's replay-relevant fields.
const ChainEntry = struct {
    seq: u64,
    source_offset: u64,
    outcome: u8,
    source_event_hash: u64,
    prev_hash: u64,
    hash: u64,
};

/// Runs the full pipeline once and returns its audit chain.  The caller fixes
/// `config.workspace_name`, so repeated calls reuse one workspace, like the
/// "configuration does not leak between runs" test.
fn runAndCaptureChain(run_dir: []const u8, config: RunConfig) ![chain_len]ChainEntry {
    var run_config = config;
    run_config.run_dir = run_dir;
    run_config.tile_exe_path = "build/zig-out/bin/tickoni-supervisor";
    run_config.metric_port = util.nextMetricPort();

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, run_config.process(), run_config.orders());
    waitForAudit(&sup, replay_event_count + policy_events);

    try assertNoCrash(&sup);
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(chain_len, c_abi.tkaudit.recordCount(scratch));

    var chain: [chain_len]ChainEntry = undefined;
    for (&chain, 0..) |*entry, i| {
        entry.* = .{
            .seq = c_abi.tkaudit.recordSeq(scratch, i),
            .source_offset = c_abi.tkaudit.recordSourceOffset(scratch, i),
            .outcome = c_abi.tkaudit.recordOutcome(scratch, i),
            .source_event_hash = c_abi.tkaudit.recordSourceEventHash(scratch, i),
            .prev_hash = c_abi.tkaudit.recordPrevHash(scratch, i),
            .hash = c_abi.tkaudit.recordHash(scratch, i),
        };
    }
    return chain;
}

test "tkpoly_integration: identical input yields an identical audit chain across runs" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    // Every decision branch in one run: allow, deny (offset 7), duplicate
    // (offset 3 repeats offset 1), and malformed (offset 5).
    var workspace_buf: [16]u8 = undefined;
    const config = RunConfig{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = replay_event_count,
        .duplicate = .{ .offset = 3, .source = 1 },
        .inject_malformed = true,
        .workspace_name = util.nextWorkspaceName(&workspace_buf),
    };

    const first = try runAndCaptureChain(run_dir, config);
    const second = try runAndCaptureChain(run_dir, config);

    // The chain must be well-formed in its own right (not trivially equal
    // because both runs are empty or zeroed).
    try std.testing.expectEqual(@as(u64, 0), first[0].prev_hash);
    for (first, 0..) |entry, i| {
        try std.testing.expectEqual(@as(u64, i), entry.seq);
        try std.testing.expect(entry.hash != 0);
        if (i > 0) try std.testing.expectEqual(first[i - 1].hash, entry.prev_hash);
    }
    // The first record is the policy create; order `i` is record `i + 1`.
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, first[0].outcome);
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DENY, first[7 + policy_events].outcome);
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DUPLICATE_DROP, first[3 + policy_events].outcome);
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_MALFORMED_DROP, first[5 + policy_events].outcome);

    // Replay stability: field-for-field identical, including the hash chain.
    for (first, second, 0..) |a, b, i| {
        std.testing.expectEqual(a, b) catch |err| {
            std.debug.print("audit chain diverged between runs at record {d}\n", .{i});
            return err;
        };
    }
}

// ---------------------------------------------------------------------------
// Policy CRUD (plans/v2.NN-sXX-tkpoly-policy-crud.md).
//
// tkpoly holds no trading order policy at start, and changes it only through an
// allowed policy update event.  These runs feed explicit event lists: the
// harness stands in for the terminal, publishing through tkgate.
// ---------------------------------------------------------------------------

const TkEvent = ingest.TkEvent;
const tkpoly_api = c_abi.tkpoly;

/// Order `offset` of the synthetic stream: notional 1000 + offset (offset 7
/// aside), a buy unless offset % 4 == 3.
fn order(offset: u64) TkEvent {
    return ingest.orderEvent(.{ .event_count = 1_000 }, offset);
}

/// The concentration caps a create or update carries (the plan's 5% and 20%);
/// a delete carries none.
fn capsFor(op: u8) struct { ticker: u16, sector: u16 } {
    if (op == tkpoly_api.op_delete) return .{ .ticker = 0, .sector = 0 };
    return .{ .ticker = ingest.default_max_ticker_bps, .sector = ingest.default_max_sector_bps };
}

/// Policy update number `n` (its own idempotency key and trace).
fn policyEvent(n: u64, op: u8, limit_cents: i64) TkEvent {
    return policyEventAs(n, op, tkpoly_api.role_admin, limit_cents);
}

fn policyEventAs(n: u64, op: u8, role: u8, limit_cents: i64) TkEvent {
    const caps = capsFor(op);
    return ingest.policyUpdateEvent(.{
        .op = op,
        .actor_role = role,
        .max_order_notional_cents = limit_cents,
        .max_ticker_bps = caps.ticker,
        .max_sector_bps = caps.sector,
        .idempotency_key = ingest.policy_key_base + n,
    }, 1_000 + n);
}

/// A sell of `notional_cents` in `cur`, with offset `offset`'s identity. A
/// sell asks tkport nothing, so these exercise the per-order notional limit of
/// each currency alone (tkport's stub holds USD accounts only).
fn sellIn(offset: u64, cur: ingest.Currency, notional_cents: i64) TkEvent {
    var ev = order(offset);
    ev.body.order_intent.currency = cur.wire();
    ev.body.order_intent.notional_cents = notional_cents;
    ev.body.order_intent.side = tkpoly_api.side_sell;
    return ev;
}

/// An admin policy update for `cur`'s policy.
fn policyEventIn(n: u64, op: u8, cur: ingest.Currency, limit_cents: i64) TkEvent {
    const caps = capsFor(op);
    return ingest.policyUpdateEvent(.{
        .op = op,
        .currency = cur,
        .max_order_notional_cents = limit_cents,
        .max_ticker_bps = caps.ticker,
        .max_sector_bps = caps.sector,
        .idempotency_key = ingest.policy_key_base + n,
    }, 1_000 + n);
}

/// No currency has a policy.
fn expectNoPolicy(metrics: Supervisor.ProcessMetricSnapshot) !void {
    for (c_abi.currency.all) |cur| {
        try std.testing.expect(!metrics.policyPresent(cur));
        try std.testing.expectEqual(@as(u64, 0), metrics.policyLimitCents(cur));
    }
}

fn startEvents(sup: *Supervisor, feed: *Harness, run_dir: []const u8, events: []const TkEvent) !void {
    var workspace_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = events.len,
        .workspace_name = util.nextWorkspaceName(&workspace_buf),
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .metric_port = util.nextMetricPort(),
    });
    try feed.start(std.testing.allocator, sup, .{ .events = events }, 0);
}

fn expectPolicyRecord(
    sup: *Supervisor,
    index: usize,
    outcome: u8,
    rule_id: u32,
    classification: []const u8,
    failed_dim: []const u8,
) !void {
    const scratch = try auditScratch(sup);
    var dim_buf: [33]u8 = undefined;
    var cls_buf: [33]u8 = undefined;
    try std.testing.expectEqual(outcome, c_abi.tkaudit.recordOutcome(scratch, index));
    try std.testing.expectEqual(rule_id, c_abi.tkaudit.recordRuleId(scratch, index));
    try std.testing.expectEqualStrings(classification, c_abi.tkaudit.recordClassificationCode(scratch, index, &cls_buf));
    try std.testing.expectEqualStrings(failed_dim, c_abi.tkaudit.recordFailedScopeDim(scratch, index, &dim_buf));
    var producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(scratch, index, &producer);
    try std.testing.expectEqualSlices(u8, &tkpoly_id, &producer);
}

test "tkpoly_policy: with no policy every order is denied" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const events = [_]TkEvent{ order(0), order(1), order(2) };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 3), metrics.denied);
    try std.testing.expectEqual(@as(u64, 3), metrics.audited);
    try expectNoPolicy(metrics);
    try std.testing.expectEqual(@as(u64, 0), metrics.policyLimitCents(.usd));
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_version);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_applied);
    try assertNoCrash(&sup);
    // An order records its sector (gics_sector) and the dimension that denied
    // it: here the missing policy. Orders 0 and 1 are NVDA and MSFT, order 2 JPM.
    const sectors = [_][]const u8{ @tagName(gics.Sector.information_technology), @tagName(gics.Sector.information_technology), @tagName(gics.Sector.financials) };
    for (sectors, 0..) |sector, i| try expectPolicyRecord(&sup, i, c_abi.tkaudit.POLICY_DENY, 0, sector, "policy");
}

test "tkpoly_policy: create sets the limit the next orders are held to" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // Amounts 1000, 1001, 1002 against a limit of 1001.
    const events = [_]TkEvent{
        policyEvent(0, tkpoly_api.op_create, 1_001),
        order(0),
        order(1),
        order(2),
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 2), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_denied);
    try std.testing.expect(metrics.policyPresent(.usd));
    try std.testing.expectEqual(@as(u64, 1_001), metrics.policyLimitCents(.usd));
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_version);
    try assertNoCrash(&sup);
    try expectPolicyRecord(&sup, 0, c_abi.tkaudit.POLICY_ALLOW, 1, "policy_update.create", "");
    // Order 2 (JPM, 1002 cents) is above the per-order limit.
    try expectPolicyRecord(&sup, 3, c_abi.tkaudit.POLICY_DENY, 1, "financials", "notional_per_order");
}

test "tkpoly_policy: update changes the limit and delete returns tkpoly to deny-all" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const events = [_]TkEvent{
        policyEvent(0, tkpoly_api.op_create, 1_000),
        order(1), // 1001 > 1000: deny
        policyEvent(1, tkpoly_api.op_update, 1_500),
        order(2), // 1002 <= 1500: allow
        policyEvent(2, tkpoly_api.op_delete, 0),
        order(3), // no policy: deny
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 2), metrics.denied);
    try std.testing.expectEqual(@as(u64, 3), metrics.policy_updates_applied);
    try expectNoPolicy(metrics);
    try std.testing.expectEqual(@as(u64, 0), metrics.policyLimitCents(.usd));
    try std.testing.expectEqual(@as(u64, 3), metrics.policy_version);
    try assertNoCrash(&sup);
    try expectPolicyRecord(&sup, 0, c_abi.tkaudit.POLICY_ALLOW, 1, "policy_update.create", "");
    try expectPolicyRecord(&sup, 2, c_abi.tkaudit.POLICY_ALLOW, 2, "policy_update.update", "");
    try expectPolicyRecord(&sup, 4, c_abi.tkaudit.POLICY_ALLOW, 3, "policy_update.delete", "");
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DENY, c_abi.tkaudit.recordOutcome(scratch, 1));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, c_abi.tkaudit.recordOutcome(scratch, 3));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DENY, c_abi.tkaudit.recordOutcome(scratch, 5));
}

test "tkpoly_policy: only the policy_admin role may change the policy" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // Every other known role reaches tkpoly and is denied there. An absent or
    // unknown role never gets this far: tkgate refuses it (test_tile_tkgate.zig).
    const events = [_]TkEvent{
        policyEventAs(0, tkpoly_api.op_create, ingest.ActorRole.payment_exception_investigator.code(), 100_000),
        policyEventAs(1, tkpoly_api.op_create, ingest.ActorRole.reconciliation_investigator.code(), 100_000),
        policyEventAs(2, tkpoly_api.op_create, ingest.ActorRole.trading_ops_reviewer.code(), 100_000),
        order(0), // still no policy
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 3), metrics.policy_updates_denied);
    try expectNoPolicy(metrics);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_version);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try std.testing.expectEqual(@as(u64, 0), metrics.allowed);
    try assertNoCrash(&sup);
    for (0..3) |i| try expectPolicyRecord(&sup, i, c_abi.tkaudit.POLICY_DENY, 0, "policy_update.create", "actor_role");
}

test "tkpoly_policy: create needs no policy, update and delete need one" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const events = [_]TkEvent{
        policyEvent(0, tkpoly_api.op_update, 1_000), // absent
        policyEvent(1, tkpoly_api.op_delete, 0), // absent
        policyEvent(2, tkpoly_api.op_create, 1_000), // applied
        policyEvent(3, tkpoly_api.op_create, 2_000), // exists: denied, limit unchanged
        order(1), // 1001 > 1000: deny
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 3), metrics.policy_updates_denied);
    try std.testing.expectEqual(@as(u64, 1_000), metrics.policyLimitCents(.usd));
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_version);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try assertNoCrash(&sup);
    try expectPolicyRecord(&sup, 0, c_abi.tkaudit.POLICY_DENY, 0, "policy_update.update", "policy_absent");
    try expectPolicyRecord(&sup, 1, c_abi.tkaudit.POLICY_DENY, 0, "policy_update.delete", "policy_absent");
    try expectPolicyRecord(&sup, 2, c_abi.tkaudit.POLICY_ALLOW, 1, "policy_update.create", "");
    try expectPolicyRecord(&sup, 3, c_abi.tkaudit.POLICY_DENY, 1, "policy_update.create", "policy_exists");
}

test "tkpoly_policy: a repeated policy update is dropped as a duplicate and applied once" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const create = policyEvent(0, tkpoly_api.op_create, 1_000);
    const events = [_]TkEvent{ create, create };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.duplicates);
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_version);
    try assertNoCrash(&sup);
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, c_abi.tkaudit.recordOutcome(scratch, 0));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DUPLICATE_DROP, c_abi.tkaudit.recordOutcome(scratch, 1));
}

test "tkpoly_policy: a malformed policy update is dropped by tknorm and changes nothing" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const events = [_]TkEvent{
        policyEvent(0, tkpoly_api.op_create, 0), // a create needs a positive limit
        policyEvent(1, tkpoly_api.op_create, -5),
        policyEvent(2, 9, 1_000), // unknown operation
        order(0),
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 3), metrics.invalid);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_denied);
    try expectNoPolicy(metrics);
    try std.testing.expectEqual(@as(u64, 1), metrics.denied);
    try assertNoCrash(&sup);
    const scratch = try auditScratch(&sup);
    for (0..3) |i| {
        try std.testing.expectEqual(c_abi.tkaudit.POLICY_MALFORMED_DROP, c_abi.tkaudit.recordOutcome(scratch, i));
        var producer: [6]u8 = undefined;
        c_abi.tkaudit.recordDecidedBy(scratch, i, &producer);
        try std.testing.expectEqualSlices(u8, &tknorm_id, &producer);
    }
}

test "tkpoly_policy: a producer cannot pre-decide the result tkpoly stamps" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // A non-admin update that claims it was already applied at version 9.
    var forged = policyEventAs(0, tkpoly_api.op_create, ingest.ActorRole.payment_exception_investigator.code(), 1_000);
    forged.body.policy_update.result = tkpoly_api.result_applied;
    forged.body.policy_update.applied_version = 9;
    const events = [_]TkEvent{ forged, order(0) };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_updates_denied);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_version);
    try assertNoCrash(&sup);
    try expectPolicyRecord(&sup, 0, c_abi.tkaudit.POLICY_DENY, 0, "policy_update.create", "actor_role");
}

test "tkpoly_policy: each currency is held to its own limit (SEC-23)" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // A policy update in an unsupported currency (code 0): tknorm drops it.
    var no_currency = policyEventIn(4, tkpoly_api.op_create, .gbp, 1_000);
    no_currency.body.policy_update.currency = 0;
    const events = [_]TkEvent{
        policyEventIn(0, tkpoly_api.op_create, .usd, 1_001),
        policyEventIn(1, tkpoly_api.op_create, .eur, 1_500),
        sellIn(0, .usd, 1_000), // 2: allow, within USD
        sellIn(1, .eur, 1_400), // 3: allow under EUR, though above the USD limit
        sellIn(2, .gbp, 1), // 4: deny, no GBP policy
        sellIn(3, .usd, 1_400), // 5: deny, the EUR limit does not apply to USD
        policyEventIn(2, tkpoly_api.op_update, .eur, 1_002),
        sellIn(4, .eur, 1_400), // 7: deny under the new EUR limit
        policyEventIn(3, tkpoly_api.op_delete, .usd, 0),
        sellIn(5, .usd, 1), // 9: deny, USD policy deleted
        sellIn(6, .eur, 1_000), // 10: allow, EUR untouched by the USD delete
        no_currency, // 11: malformed at tknorm, changes nothing
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 3), metrics.allowed);
    try std.testing.expectEqual(@as(u64, 4), metrics.denied);
    try std.testing.expectEqual(@as(u64, 1), metrics.invalid);
    try std.testing.expectEqual(@as(u64, 4), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 0), metrics.policy_updates_denied);
    try std.testing.expectEqual(@as(u64, 4), metrics.policy_version);
    // Per-currency gauges: only EUR still holds a policy.
    for (c_abi.currency.all) |cur| {
        const want: u64 = if (cur == .eur) 1_002 else 0;
        try std.testing.expectEqual(want, metrics.policyLimitCents(cur));
        try std.testing.expectEqual(cur == .eur, metrics.policyPresent(cur));
    }
    try assertNoCrash(&sup);
    try expectPolicyRecord(&sup, 0, c_abi.tkaudit.POLICY_ALLOW, 1, "policy_update.create", "");
    try expectPolicyRecord(&sup, 1, c_abi.tkaudit.POLICY_ALLOW, 2, "policy_update.create", "");
    try expectPolicyRecord(&sup, 6, c_abi.tkaudit.POLICY_ALLOW, 3, "policy_update.update", "");
    try expectPolicyRecord(&sup, 8, c_abi.tkaudit.POLICY_ALLOW, 4, "policy_update.delete", "");
    const scratch = try auditScratch(&sup);
    const want = [_]struct { idx: usize, outcome: u8 }{
        .{ .idx = 2, .outcome = c_abi.tkaudit.POLICY_ALLOW },
        .{ .idx = 3, .outcome = c_abi.tkaudit.POLICY_ALLOW },
        .{ .idx = 4, .outcome = c_abi.tkaudit.POLICY_DENY },
        .{ .idx = 5, .outcome = c_abi.tkaudit.POLICY_DENY },
        .{ .idx = 7, .outcome = c_abi.tkaudit.POLICY_DENY },
        .{ .idx = 9, .outcome = c_abi.tkaudit.POLICY_DENY },
        .{ .idx = 10, .outcome = c_abi.tkaudit.POLICY_ALLOW },
        .{ .idx = 11, .outcome = c_abi.tkaudit.POLICY_MALFORMED_DROP },
    };
    for (want) |w| try std.testing.expectEqual(w.outcome, c_abi.tkaudit.recordOutcome(scratch, w.idx));
}

test "tkpoly_policy: a policy update is decided on the event-level role alone (D6)" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    // The body carries no role (the byte that held one until wire version 3
    // is gone): a non-admin update whose body padding says admin is denied,
    // and an admin update whose padding says otherwise is applied.
    var forged = policyEventAs(0, tkpoly_api.op_create, ingest.ActorRole.trading_ops_reviewer.code(), 1_000);
    forged.body.policy_update._pad0 = tkpoly_api.role_admin;
    var admin = policyEvent(1, tkpoly_api.op_create, 1_000);
    admin.body.policy_update._pad0 = ingest.ActorRole.trading_ops_reviewer.code();
    const events = [_]TkEvent{ forged, admin };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_updates_applied);
    try std.testing.expectEqual(@as(u64, 1), metrics.policy_updates_denied);
    try assertNoCrash(&sup);
    try expectPolicyRecord(&sup, 0, c_abi.tkaudit.POLICY_DENY, 0, "policy_update.create", "actor_role");
    try expectPolicyRecord(&sup, 1, c_abi.tkaudit.POLICY_ALLOW, 1, "policy_update.create", "");
}

// ---------------------------------------------------------------------------
// Capability envelope (capability-envelope-story.md, step 4): tkpoly stamps the
// id of each decided event's request envelope; the expected ids come from the
// Zig mirror (schema/capability/envelope.zig), not from the C under test.
// ---------------------------------------------------------------------------

/// An agent request with a complete scope, as the terminal would send it.
fn agentRequest(n: u64) TkEvent {
    var ev = std.mem.zeroes(TkEvent);
    ev.version = c_abi.tkgate.event_wire_version;
    ev.kind = ingest.kind_agent_request;
    ev.source = 1; // TK_EVENT_SOURCE_TKGATE
    ev.trace_id = c_abi.trace_id.fromInt(5_000 + n);
    ev.idempotency_key = 1_000_000 + n;
    const r = &ev.body.agent_request;
    r.version = c_abi.tkagnt.wire_version;
    r.request_type = c_abi.tkagnt.request_chat;
    r.prompt_ref.prompt_len = 16;
    r.prompt_ref.prompt_hash = 0x1234;
    const sc = &r.scope;
    sc.version = c_abi.tkmodl.wire_version;
    sc.actor_id = 2_001;
    sc.account_id = 3_001;
    setText(&sc.capability, "trading_order.propose");
    setText(&sc.actor_role, "ops_reviewer");
    setText(&sc.workflow, "trading_control");
    setText(&sc.policy_version, "v1");
    setText(&sc.budget_id, "budget.fixture");
    setText(&sc.model_id, "fixture.ai_infra");
    setText(&sc.capability_envelope_id, "capenv.label"); // a label, not hashed
    return ev;
}

fn setText(dst: []u8, text: []const u8) void {
    @memset(dst, 0);
    @memcpy(dst[0..text.len], text);
}

test "tkpoly_envelope: each decided order, agent request and policy update carries its envelope id; drops carry none" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var malformed = sellIn(3, .usd, 700);
    malformed.body.order_intent.malformed = 1;
    const events = [_]TkEvent{
        policyEventIn(0, tkpoly_api.op_create, .usd, 1_000), // 0: under trading_order.v0
        sellIn(0, .usd, 900), // 1: allow, under trading_order.v1
        sellIn(1, .usd, 1_100), // 2: deny, under trading_order.v1
        agentRequest(0), // 3: allow
        sellIn(0, .usd, 900), // 4: a duplicate of 1
        malformed, // 5: dropped by tknorm
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);
    try assertNoCrash(&sup);
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, events.len), c_abi.tkaudit.recordCount(scratch));

    var pv: [32]u8 = undefined;
    const policy_id = capenv.id(.{
        .capability = "policy.modify",
        .actor_id = ingest.terminal_actor_id,
        .actor_role = "policy_admin",
        .workflow = "policy_administration",
        .case_id = 0,
        .run_id = 0,
        .environment = rt.manifest.testing.environment,
        .policy_version = capenv.orderPolicyVersion(&pv, 0),
        .scope = .{ .policy = .{ .op = tkpoly_api.op_create, .currency = ingest.Currency.usd.wire(), .max_order_notional_cents = 1_000, .max_ticker_bps = ingest.default_max_ticker_bps, .max_sector_bps = ingest.default_max_sector_bps } },
    });
    var order_ids: [2]u64 = undefined;
    for (&order_ids, 1..) |*want, i| {
        const ev = events[i];
        const o = &ev.body.order_intent;
        want.* = capenv.id(.{
            .capability = "trading_order.propose",
            .actor_id = ingest.terminal_actor_id,
            .actor_role = @tagName(ingest.order_role),
            .workflow = @tagName(ingest.order_workflow),
            .case_id = 0, // this topology has no tkcase
            .run_id = 0,
            .environment = rt.manifest.testing.environment,
            .policy_version = capenv.orderPolicyVersion(&pv, 1),
            .scope = .{ .order = .{ .account_id = o.account_id, .currency = o.currency, .side = o.side, .sector = o.sector, .industry = o.industry, .ticker = &o.ticker, .notional_cents = o.notional_cents } },
        });
    }
    const agent_id = capenv.id(.{
        .capability = "trading_order.propose",
        .actor_id = 2_001,
        .actor_role = "ops_reviewer",
        .workflow = "trading_control",
        .case_id = 0,
        .run_id = 3 + 1, // the run tkdisp would give source offset 3
        .environment = rt.manifest.testing.environment,
        .policy_version = "v1",
        .budget_id = "budget.fixture",
        .scope = .{ .model = .{ .account_id = 3_001, .model_id = "fixture.ai_infra" } },
    });

    const want = [_]struct { outcome: u8, id: u64 }{
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .id = policy_id },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .id = order_ids[0] },
        .{ .outcome = c_abi.tkaudit.POLICY_DENY, .id = order_ids[1] },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .id = agent_id },
        .{ .outcome = c_abi.tkaudit.POLICY_DUPLICATE_DROP, .id = 0 },
        .{ .outcome = c_abi.tkaudit.POLICY_MALFORMED_DROP, .id = 0 },
    };
    for (want, 0..) |w, i| {
        try std.testing.expectEqual(w.outcome, c_abi.tkaudit.recordOutcome(scratch, i));
        try std.testing.expectEqual(w.id, c_abi.tkaudit.recordCapabilityEnvelope(scratch, i));
    }
    // Distinct requests, distinct ids.
    try std.testing.expect(policy_id != order_ids[0] and order_ids[0] != order_ids[1] and order_ids[1] != agent_id);
}

test "tkpoly_envelope: identical input yields identical envelope ids across runs" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var ids: [2][3]u64 = undefined;
    for (&ids) |*run_ids| {
        var tmp = util.tmpDir();
        defer tmp.cleanup();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
        const events = [_]TkEvent{ policyEvent(0, tkpoly_api.op_create, 1_000), order(0), agentRequest(0) };

        var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
        defer sup.deinit();
        var feed: Harness = .{};
        try startEvents(&sup, &feed, run_dir, &events);
        waitForAudit(&sup, events.len);
        const scratch = try auditScratch(&sup);
        for (run_ids, 0..) |*id, i| id.* = c_abi.tkaudit.recordCapabilityEnvelope(scratch, i);
        feed.finish();
        try sup.stopProcess();
    }
    for (ids[0]) |id| try std.testing.expect(id != 0);
    try std.testing.expectEqualSlices(u64, &ids[0], &ids[1]);
}

// ---------------------------------------------------------------------------
// Concentration: tkpoly asks tkport for a buy's exposure and holds one ticker
// to 5% and one sector to 20% of the account's total value, post-trade
// (plans/payment-rehall-plan.md, D4, D5, D8). tkport's stub serves account
// 2001 (cash_rich): USD 50,000, nothing held, so 5% is 250_000 cents and 20%
// is 1_000_000.
// ---------------------------------------------------------------------------

const gics = c_abi.gics;

/// An order at stream offset `offset`'s identity, for `account`, of `notional`
/// in `ticker` (sector and industry as given), on `side`.
fn orderOf(offset: u64, account: u32, ticker: []const u8, industry: gics.Industry, notional: i64, side: u8) TkEvent {
    var ev = order(offset);
    const o = &ev.body.order_intent;
    o.account_id = account;
    o.notional_cents = notional;
    o.side = side;
    o.industry = industry.wire();
    o.sector = industry.sector().wire();
    @memset(&o.ticker, 0);
    @memcpy(o.ticker[0..ticker.len], ticker);
    return ev;
}

fn expectExposure(rec: *const c_abi.tkaudit.CAuditEvent, account_value: i64, ticker: i64, sector: i64) !void {
    try std.testing.expectEqual(account_value, rec.unnamed_0.policy_decision.account_value_cents);
    try std.testing.expectEqual(ticker, rec.unnamed_0.policy_decision.ticker_exposure_cents);
    try std.testing.expectEqual(sector, rec.unnamed_0.policy_decision.sector_exposure_cents);
}

test "tkpoly_concentration: buys are held to 5% per ticker and 20% per sector of the account, post-trade" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    const buy = tkpoly_api.side_buy;
    const sell = tkpoly_api.side_sell;
    const account: u32 = @import("tiles").synthetic_order_account_id;
    const events = [_]TkEvent{
        policyEvent(0, tkpoly_api.op_create, 1_000_000), // 0: notional cap above every order here
        orderOf(1, account, "NVDA", .semiconductors, 250_000, buy), // 1: allow, NVDA exactly 5%
        orderOf(2, account, "NVDA", .semiconductors, 1, buy), // 2: deny, NVDA one cent over 5%
        orderOf(3, account, "MSFT", .software, 250_000, buy), // 3: allow, IT at 500_000
        orderOf(4, account, "AAPL", .technology_hardware, 250_000, buy), // 4: allow, IT at 750_000
        orderOf(5, account, "ORCL", .software, 250_000, buy), // 5: allow, IT exactly 20%
        orderOf(6, account, "CSCO", .it_services, 1, buy), // 6: deny, IT one cent over 20%
        orderOf(7, account, "SPY", .multi_sector, 250_000, buy), // 7: allow, a fund has no sector cap
        orderOf(8, 42, "NVDA", .semiconductors, 1, buy), // 8: deny, tkport holds no account 42
        orderOf(9, account, "NVDA", .semiconductors, 900_000, sell), // 9: allow, sells pass
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer {
        sup.stopProcess() catch |err| @panic(@errorName(err));
        sup.deinit();
    }
    var feed: Harness = .{};
    defer feed.finish();
    try startEvents(&sup, &feed, run_dir, &events);
    waitForAudit(&sup, events.len);
    try assertNoCrash(&sup);
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, events.len), c_abi.tkaudit.recordCount(scratch));

    const want = [_]struct { outcome: u8, dim: []const u8, cls: []const u8 }{
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = "policy_update.create" },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_DENY, .dim = "ticker_concentration", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_DENY, .dim = "sector_concentration", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = @tagName(gics.Sector.multi_sector) },
        .{ .outcome = c_abi.tkaudit.POLICY_DENY, .dim = "portfolio_exposure", .cls = @tagName(gics.Sector.information_technology) },
        .{ .outcome = c_abi.tkaudit.POLICY_ALLOW, .dim = "", .cls = @tagName(gics.Sector.information_technology) },
    };
    for (want, 0..) |w, i| {
        var dim_buf: [33]u8 = undefined;
        var cls_buf: [33]u8 = undefined;
        try std.testing.expectEqual(w.outcome, c_abi.tkaudit.recordOutcome(scratch, i));
        try std.testing.expectEqualStrings(w.dim, c_abi.tkaudit.recordFailedScopeDim(scratch, i, &dim_buf));
        try std.testing.expectEqualStrings(w.cls, c_abi.tkaudit.recordClassificationCode(scratch, i, &cls_buf));
    }

    // The decision inputs are in the record: account value, then the
    // post-trade ticker and sector exposure tkpoly decided on.
    var rec: c_abi.tkaudit.CAuditEvent = undefined;
    c_abi.tkaudit.recordCopy(scratch, 1, &rec);
    try expectExposure(&rec, 5_000_000, 250_000, 250_000);
    c_abi.tkaudit.recordCopy(scratch, 2, &rec);
    try expectExposure(&rec, 5_000_000, 250_001, 0);
    c_abi.tkaudit.recordCopy(scratch, 5, &rec);
    try expectExposure(&rec, 5_000_000, 250_000, 1_000_000);
    c_abi.tkaudit.recordCopy(scratch, 6, &rec);
    try expectExposure(&rec, 5_000_000, 1, 1_000_001);
    c_abi.tkaudit.recordCopy(scratch, 7, &rec);
    try expectExposure(&rec, 5_000_000, 250_000, 0);
    c_abi.tkaudit.recordCopy(scratch, 8, &rec);
    try expectExposure(&rec, 0, 0, 0);
    // A sell asks tkport nothing and records no exposure.
    c_abi.tkaudit.recordCopy(scratch, 9, &rec);
    try expectExposure(&rec, 0, 0, 0);

    // tkport answered every buy that passed its precheck (the sell asked
    // nothing), and tkpoly refused no reply.
    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 8), metrics.port_answered);
    try std.testing.expectEqual(@as(u64, 1), metrics.port_unknown);
    try std.testing.expectEqual(@as(u64, 0), metrics.port_rejected);
}
