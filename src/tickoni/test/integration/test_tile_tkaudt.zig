/// Phase 3 Step 3.1: Audit record allocation in scratch.
///
/// This test verifies that the scratch-allocated audit records pointer and
/// AUDIT_INITIAL_HASH-based prev_hash initialization don't break the tkaudt tile.
/// It exercises the same process-mode topology as test_minimal_setup.zig
/// but is dedicated to Step 3.1 so we can iterate on audit record building
/// (Step 3.2+) without regressing the allocation itself.
///
/// Assertions:
///   - tkaudt tile boots and runs without crashing
///   - audited counter increments to event_count (counting stub works)
///   - pipeline completes and shuts down cleanly
///
/// Phase 3 Step 3.3: Hash chain verification.
///
/// This test verifies that the audit records built by the tkaudt tile form
/// a continuous hash chain: prev_hash[k] == record_hash[k-1] for k >= 1,
/// and prev_hash[0] == AUDIT_INITIAL_HASH.
///
/// The tile writes records into its shared scratch allocation during
/// DURING_FRAG. The supervisor maps that allocation in the same Tango
/// workspace, so this test reads it while the tile is still running. This
/// verifies the records the stem tile actually produced without adding an
/// export path or file I/O.
///
/// Assertions:
///   - scratch contains exactly event_count records
///   - prev_hash[0] == AUDIT_INITIAL_HASH
///   - prev_hash[k] == record_hash[k-1] for k >= 1
///   - all record hashes are non-zero
///   - pipeline completes and shuts down cleanly
///
const std = @import("std");
const builtin = @import("builtin");
const c_abi = @import("c_abi");
const runtime = @import("runtime");
const rt = runtime;
const tile_ids = runtime.tile_ids;
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const capenv = @import("capability").envelope;
const Harness = ingest.Harness;
const topologies = @import("topologies");
const util = @import("util");

const Supervisor = supervisor_mod.Supervisor;

/// Maximum polls before giving up waiting for the pipeline to complete.
const MAX_POLL: u32 = 400;

/// Poll interval: 5 ms.
const POLL_INTERVAL: u64 = 5 * std.time.ns_per_ms;

/// Default event count.
const DEFAULT_EVENT_COUNT: u64 = 8;

/// Expected number of tiles in the minimal topology: tkings, tkaudt, metric.
const EXPECTED_TILE_COUNT: usize = 3;

/// Maximum records the in-memory buffer can hold.
const MAX_BUFFER_RECORDS: usize = 256;

// ===========================================================================
// Shared-scratch audit record access
// ===========================================================================
//
// The tkaudt tile writes records into its scratch allocation, which the
// supervisor maps in the same Tango workspace. Reads go through the C field
// accessors in tk_audit_stem.c (exposed via c_abi.tkaudit): that file owns
// tk_audit_ctx_t and AuditEvent, so nothing here mirrors a C struct. An
// earlier version of this test hand-wrote extern structs for the context,
// header and payload — including hand-placed padding — which duplicated the
// translate-c `audit_schema` binding and would silently misread the records
// if any C field moved.

/// Scratch base for the tkaudt tile, or an error if the tile is absent.
fn auditScratch(sup: *Supervisor) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const tile_id = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, tile_ids.tkaudt.slice()), 0);
    if (tile_id == c_abi.topob.not_found) return error.AuditTileNotFound;

    const tile_obj_id = c_abi.topob.topoTileObjId(topo, tile_id);
    return c_abi.topob.topoObjLaddr(topo, tile_obj_id);
}

/// Number of records tkaudt has committed to the hash chain.
fn auditRecordCount(sup: *Supervisor) !usize {
    const scratch = try auditScratch(sup);
    const count = c_abi.tkaudit.recordCount(scratch);
    if (count > MAX_BUFFER_RECORDS) return error.AuditRecordCapacityExceeded;
    return count;
}

// ===========================================================================
// Test: audit record allocation (Step 3.1) — tile boots and counts
// ===========================================================================

test "tkaudt_integration: Audit record allocation and counting stub" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalProcess();
    try std.testing.expectEqual(EXPECTED_TILE_COUNT, topo.tiles.len);

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();

    const event_count: u64 = DEFAULT_EVENT_COUNT;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    // Wait for tkaudt to finish auditing.
    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] Step 3.1: produced={d} audited={d}\\n", .{
        metrics.produced,
        metrics.audited,
    });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\\n", .{ i, @tagName(h.state), h.pid });
    }

    // Step 3.1 assertions:
    // 1. tkaudt tile processed all events (counting stub works).
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(u64, event_count), metrics.produced);

    // 2. No tile crashed.
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    feed.finish();
    sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

// ===========================================================================
// Test: hash chain verification (Step 3.3)
// ===========================================================================

test "tkaudt_integration: Hash chain verification" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalProcess();
    try std.testing.expectEqual(EXPECTED_TILE_COUNT, topo.tiles.len);

    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();
    var stopped = false;
    defer if (!stopped) sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    const event_count: u64 = DEFAULT_EVENT_COUNT;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    // Wait for tkaudt to finish auditing.
    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    std.debug.print("[test] Step 3.3: produced={d} audited={d}\\n", .{
        metrics.produced,
        metrics.audited,
    });
    for (sup.monitor(), 0..) |h, i| {
        std.debug.print("[test] tile {d}: state={s} pid={any}\\n", .{ i, @tagName(h.state), h.pid });
    }

    // Step 3.3 assertions:
    // 1. tkaudt tile processed all events.
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(u64, event_count), metrics.produced);

    // 2. No tile crashed.
    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    // 3. Verify the hash chain in the shared scratch allocation before
    // shutdown releases the workspace.
    const scratch = try auditScratch(&sup);
    const record_count = try auditRecordCount(&sup);
    try std.testing.expectEqual(@as(usize, event_count), record_count);

    // AUDIT_INITIAL_HASH = 0 (identity seed, from audit_consts.h).
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordPrevHash(scratch, 0));

    var k: usize = 1;
    while (k < record_count) : (k += 1) {
        try std.testing.expectEqual(
            c_abi.tkaudit.recordHash(scratch, k - 1),
            c_abi.tkaudit.recordPrevHash(scratch, k),
        );
    }

    var i: usize = 0;
    while (i < record_count) : (i += 1) {
        try std.testing.expect(c_abi.tkaudit.recordHash(scratch, i) != 0);
        try std.testing.expectEqual(@as(u64, i), c_abi.tkaudit.recordSeq(scratch, i));
        try std.testing.expectEqual(c_abi.tkaudit.AUDIT_SCHEMA_VERSION, c_abi.tkaudit.recordSchemaVersion(scratch, i));
        // This topology has no tkpoly decision, so none of its records has
        // a decided request envelope.
        try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordCapabilityEnvelope(scratch, i));
    }

    // 4. The stem tile remains running until the supervisor sends HALT.
    feed.finish();
    try sup.stopProcess();
    stopped = true;
    for (sup.monitor()) |h| {
        try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
    }
}

// Contract regression: AFTER_FRAG is tkaudt's commit point, so the final
// event is appended to the hash chain even though SHOULD_SHUTDOWN breaks the
// stem loop at its top. event_count = 1 makes the only event the final one,
// and also pins the committed-record count against the counters: a record
// committed in DURING_FRAG for a fragment fd_stem later abandons would show
// up here as records.len exceeding audited.
//
// See the fd_stem Callback Contract in doc/execution/contribution/tickoni.md.
test "tkaudt_integration: the final event is committed (event_count = 1)" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalProcess();
    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();
    var stopped = false;
    defer if (!stopped) sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    const event_count: u64 = 1;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.produced);
    try std.testing.expectEqual(@as(u64, 1), metrics.audited);

    // Exactly one record is committed, and it is a well-formed chain head.
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, 1), try auditRecordCount(&sup));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordPrevHash(scratch, 0));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordSeq(scratch, 0));
    try std.testing.expect(c_abi.tkaudit.recordHash(scratch, 0) != 0);

    for (sup.monitor()) |h| {
        try std.testing.expect(h.state != .crashed);
    }

    feed.finish();
    try sup.stopProcess();
    stopped = true;
}

// Contract regression: the committed record count must equal the audited
// counter exactly. Both advance together in AFTER_FRAG, so a drift between
// them means a record was appended without its counter, or a counter was
// bumped for a fragment that produced no record.
test "tkaudt_integration: committed record count matches the audited counter" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.minimalProcess();
    var sup = try Supervisor.initForTest(std.testing.allocator, topo);
    defer sup.deinit();
    var stopped = false;
    defer if (!stopped) sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    const event_count: u64 = DEFAULT_EVENT_COUNT;
    const metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = metric_port,
    }, .{});

    const max_polls: u32 = MAX_POLL;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        const snap = sup.snapshotProcessMetrics();
        if (snap.audited >= event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }

    const metrics = sup.snapshotProcessMetrics();
    const record_count = try auditRecordCount(&sup);

    try std.testing.expectEqual(@as(u64, event_count), metrics.produced);
    try std.testing.expectEqual(@as(u64, event_count), metrics.audited);
    try std.testing.expectEqual(@as(usize, event_count), record_count);
    try std.testing.expectEqual(@as(usize, @intCast(metrics.audited)), record_count);

    feed.finish();
    try sup.stopProcess();
    stopped = true;
}

// ===========================================================================
// Test: an order record names the policy it was decided under (MNT-02)
// ===========================================================================

/// The host platform tkaudt writes into every record's `platform_tier`:
/// `<os>-<arch>`, lower case.
fn hostPlatform() []const u8 {
    const os = switch (builtin.target.os.tag) {
        .linux => "linux",
        .macos => "macos",
        .windows => "windows",
        else => "unknown",
    };
    const arch = switch (builtin.target.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "arm64",
        else => "unknown",
    };
    return os ++ "-" ++ arch;
}

fn expectRecordPolicy(scratch: ?*anyopaque, idx: usize, version: u32, policy_version: []const u8) !void {
    try std.testing.expectEqual(version, c_abi.tkaudit.recordRuleId(scratch, idx));
    var ev: c_abi.tkaudit.CAuditEvent = undefined;
    c_abi.tkaudit.recordCopy(scratch, idx, &ev);
    try std.testing.expectEqualStrings(policy_version, std.mem.sliceTo(&ev.header.policy_version, 0));
    try std.testing.expectEqualStrings(hostPlatform(), std.mem.sliceTo(&ev.header.platform_tier, 0));
    try std.testing.expectEqualStrings("", std.mem.sliceTo(&ev.header.isolation_tier, 0));
}

test "tkaudt_integration: an order record names the trading order policy version it was decided under, and the host platform" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    const policy = ingest.policyUpdateEvent;
    const key = ingest.policy_key_base;
    const events = [_]ingest.TkEvent{
        ingest.orderEvent(.{ .event_count = 1_000 }, 0), // no policy yet: version 0
        policy(.{ .op = c_abi.tkpoly.op_create, .max_order_notional_cents = 100_000, .max_ticker_bps = ingest.default_max_ticker_bps, .max_sector_bps = ingest.default_max_sector_bps, .idempotency_key = key }, 1_000),
        ingest.orderEvent(.{ .event_count = 1_000 }, 1), // version 1
        policy(.{ .op = c_abi.tkpoly.op_update, .max_order_notional_cents = 200_000, .max_ticker_bps = ingest.default_max_ticker_bps, .max_sector_bps = ingest.default_max_sector_bps, .idempotency_key = key + 1 }, 1_001),
        ingest.orderEvent(.{ .event_count = 1_000 }, 2), // version 2
    };

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.eventSpineProcess());
    defer sup.deinit();
    var stopped = false;
    defer if (!stopped) sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    var ws_buf: [16]u8 = undefined;
    try sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = runtime.manifest.testing,
        .event_count = events.len,
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .metric_port = util.nextMetricPort(),
    });
    var feed: Harness = .{};
    defer feed.finish();
    try feed.start(std.testing.allocator, &sup, .{ .events = &events }, 0);

    var poll: u32 = 0;
    while (poll < MAX_POLL) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= events.len) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }
    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, events.len), metrics.audited);
    try std.testing.expectEqual(@as(u64, 2), metrics.policy_version);
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);

    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, events.len), try auditRecordCount(&sup));
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_DENY, c_abi.tkaudit.recordOutcome(scratch, 0));
    try expectRecordPolicy(scratch, 0, 0, "trading_order.v0");
    try expectRecordPolicy(scratch, 1, 1, "trading_order.v1"); // the create
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, c_abi.tkaudit.recordOutcome(scratch, 2));
    try expectRecordPolicy(scratch, 2, 1, "trading_order.v1");
    try expectRecordPolicy(scratch, 3, 2, "trading_order.v2"); // the update
    try std.testing.expectEqual(c_abi.tkaudit.POLICY_ALLOW, c_abi.tkaudit.recordOutcome(scratch, 4));
    try expectRecordPolicy(scratch, 4, 2, "trading_order.v2");

    // The audit header copies tkpoly's content id. Policy updates use the
    // version before the mutation; orders use the version they see.
    const versions = [_]u32{ 0, 0, 1, 1, 2 };
    for (events, versions, 0..) |ev, version, i| {
        var pv: [32]u8 = undefined;
        const common = capenv.Envelope{
            .capability = if (ev.kind == c_abi.tkpoly.kind_policy_update) "policy.modify" else "trading_order.propose",
            .actor_id = ev.actor_id,
            .actor_role = if (ev.kind == c_abi.tkpoly.kind_policy_update) "policy_admin" else "trading_ops_reviewer",
            .workflow = if (ev.kind == c_abi.tkpoly.kind_policy_update) "policy_administration" else "trading_control",
            .case_id = ev.case_id,
            .run_id = 0,
            .environment = runtime.manifest.testing.environment,
            .policy_version = capenv.orderPolicyVersion(&pv, version),
            .scope = if (ev.kind == c_abi.tkpoly.kind_policy_update)
                .{ .policy = .{ .op = ev.body.policy_update.op, .currency = ev.body.policy_update.currency, .max_order_notional_cents = ev.body.policy_update.max_order_notional_cents, .max_ticker_bps = ev.body.policy_update.max_ticker_bps, .max_sector_bps = ev.body.policy_update.max_sector_bps } }
            else
                .{ .order = .{ .account_id = ev.body.order_intent.account_id, .currency = ev.body.order_intent.currency, .side = ev.body.order_intent.side, .sector = ev.body.order_intent.sector, .industry = ev.body.order_intent.industry, .ticker = &ev.body.order_intent.ticker, .notional_cents = ev.body.order_intent.notional_cents } },
        };
        try std.testing.expectEqual(capenv.id(common), c_abi.tkaudit.recordCapabilityEnvelope(scratch, i));
    }

    feed.finish();
    try sup.stopProcess();
    stopped = true;
}

// ===========================================================================
// Test: every record names the release and the manifest it ran under
// (doc/knowledge/version-identity.md, section 3)
// ===========================================================================

const identity_event_count: u64 = 4;

/// Runs tkings -> tkaudt under `manifest` and returns each record's hash, after
/// checking that every record carries this binary's release and that manifest.
fn auditUnder(manifest: runtime.manifest.Manifest) ![identity_event_count]u64 {
    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];

    var sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalProcess());
    defer sup.deinit();
    var stopped = false;
    defer if (!stopped) sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});

    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startOrderRun(&sup, &feed, .{
        .run_dir = run_dir,
        .manifest = manifest,
        .event_count = identity_event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    }, .{});

    var poll: u32 = 0;
    while (poll < MAX_POLL) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= identity_event_count) break;
        util.process.sleepNanos(POLL_INTERVAL);
    }
    const scratch = try auditScratch(&sup);
    try std.testing.expectEqual(@as(usize, identity_event_count), try auditRecordCount(&sup));

    var hashes: [identity_event_count]u64 = undefined;
    for (&hashes, 0..) |*h, i| {
        var ev: c_abi.tkaudit.CAuditEvent = undefined;
        c_abi.tkaudit.recordCopy(scratch, i, &ev);
        try std.testing.expectEqualStrings(runtime.release.version, std.mem.sliceTo(&ev.header.version, 0));
        try std.testing.expectEqualStrings(runtime.release.commit, std.mem.sliceTo(&ev.header.release_digest, 0));
        try std.testing.expectEqualSlices(u8, &manifest.id, &ev.header.manifest_id);
        h.* = c_abi.tkaudit.recordHash(scratch, i);
    }

    feed.finish();
    try sup.stopProcess();
    stopped = true;
    return hashes;
}

test "tkaudt_integration: every record names this release and the run's manifest, and the chain depends on both" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const same_a = try auditUnder(runtime.manifest.testing);
    const same_b = try auditUnder(runtime.manifest.testing);
    try std.testing.expectEqualSlices(u64, &same_a, &same_b);

    // A staging manifest that approves this very build: a different manifest
    // id, so every record hash differs from the development run's.
    var json_buf: [256]u8 = undefined;
    const json = try std.fmt.bufPrint(&json_buf, "{{\"manifest_schema\":1,\"environment\":\"staging\",\"release\":\"{s}\"}}", .{runtime.release.commit});
    const staging = try runtime.manifest.parse(std.testing.allocator, json, runtime.release.commit);
    const other = try auditUnder(staging);
    for (same_a, other) |a, b| try std.testing.expect(a != b);
}
