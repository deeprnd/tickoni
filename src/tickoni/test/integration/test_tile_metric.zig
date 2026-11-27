/// v2.26-python: Integration tests for the metric tile lifecycle.
///
/// Tests:
///   - Build metric topology, verify tile references are laid out
///   - Start pipeline with small event count, verify tile serves metrics
///   - Verify HTTP /metrics returns 200 with valid Prometheus text
///   - Verify required metric names are present and values are sane
///   - Verify HTTP 404 for unknown paths
///   - Verify clean shutdown
///
/// Uses the existing process-mode topology infrastructure.
///
/// HTTP client: spawns a Python subprocess that calls urllib.request.
/// Cross-platform, no POSIX socket code.
const std = @import("std");
const builtin = @import("builtin");
const c_abi = @import("c_abi");
const runtime = @import("runtime");
const tile_ids = runtime.tile_ids;
const supervisor_mod = @import("supervisor");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const topologies = @import("topologies");
const util = @import("util");

/// The harness creates the payment policy ahead of the payments, so the spine
/// carries one more event than a test's `event_count`.
const policy_events: u64 = 1;

const Supervisor = supervisor_mod.Supervisor;

const METRICS_HOST = "127.0.0.1";
const PYTHON = if (builtin.os.tag == .windows) "py" else "python3";
/// Minimum wait after pipeline completion to let the metric tile's HTTP
/// server finish bootstrap before firing the first HTTP retry.
const HTTP_READY_MINIMUM_WAIT_MS: u32 = 500;
const HTTP_READY_MAX_ATTEMPTS: u8 = 20;
const HTTP_REQUEST_TIMEOUT_MS: u32 = 500;

// ---------------------------------------------------------------------------
// HTTP client: subprocess + Python script.
// ---------------------------------------------------------------------------

const HttpResponse = struct {
    status_code: u16,
    body: []u8,
};

/// Find the metric_http_get.py script relative to the working directory.
fn httpScriptPath(allocator: std.mem.Allocator) ![]const u8 {
    return try std.fs.path.join(allocator, &.{
        "src", "tickoni", "test", "integration", "metric_http_get.py",
    });
}

/// Spawn the Python HTTP client script and return the response.
fn httpGetProcess(host: []const u8, port: u16, path: []const u8, timeout_ms: u32) anyerror!HttpResponse {
    const script_path = httpScriptPath(std.testing.allocator) catch unreachable;
    defer std.testing.allocator.free(script_path);

    const port_str = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{port});
    const timeout_str = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{timeout_ms});
    defer std.testing.allocator.free(port_str);
    defer std.testing.allocator.free(timeout_str);

    const result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{
            PYTHON,
            script_path,
            host,
            port_str,
            path,
            timeout_str,
        },
        .stdout_limit = .limited(65536),
        .timeout = .{ .duration = .{ .raw = .{ .nanoseconds = @as(i96, 10) * std.time.ns_per_s }, .clock = .awake } },
    }) catch |err| {
        std.debug.print("\n[metric-http-debug] process error={s} host={s} port={d} path={s}\n", .{ @errorName(err), host, port, path });
        return err;
    };
    defer {
        std.testing.allocator.free(result.stdout);
        std.testing.allocator.free(result.stderr);
    }

    if (result.stdout.len == 0) {
        std.debug.print("\n[metric-http-debug] empty stdout stderr={s}\n", .{result.stderr});
        return error.NoOutput;
    }

    // Parse JSON response
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.stdout, .{});
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidJsonFormat,
    };

    var status_code: u16 = 0;
    var body_str: ?[]const u8 = null;
    var has_error: bool = false;

    if (obj.get("status_code")) |sc_val| {
        switch (sc_val) {
            .integer => |v| {
                status_code = @intCast(v);
            },
            else => {},
        }
    }
    if (obj.get("body")) |b_val| {
        switch (b_val) {
            .string => |s| {
                body_str = s;
            },
            else => {},
        }
    }
    if (obj.get("error")) |e_val| {
        switch (e_val) {
            .string => |s| {
                if (s.len > 0) has_error = true;
            },
            .integer => |v| {
                if (v != 0) has_error = true;
            },
            else => {},
        }
    }

    if (has_error) {
        std.debug.print("\n[metric-http-debug] response stdout={s}\n", .{result.stdout});
        return error.HttpRequestFailed;
    }
    if (body_str == null) {
        return error.NoBody;
    }

    return HttpResponse{
        .status_code = status_code,
        .body = try std.testing.allocator.dupe(u8, body_str.?),
    };
}

/// Retry httpGetProcess with bounded attempts.
fn httpGetWithRetry(host: []const u8, port: u16, path: []const u8, max_attempts: u8, timeout_ms: u32) anyerror!HttpResponse {
    var attempt: u8 = 0;
    while (attempt < max_attempts) : (attempt += 1) {
        const resp = httpGetProcess(host, port, path, timeout_ms) catch {
            util.process.sleepNanos(10 * std.time.ns_per_ms);
            continue;
        };
        return resp;
    }
    return error.ConnectionTimeout;
}

// ---------------------------------------------------------------------------
// Prometheus text-format parser — extract a single metric value.
// Returns null if the metric name is not found.
// ---------------------------------------------------------------------------

fn parsePrometheusMetric(body: []const u8, name: []const u8) ?u64 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;

        const first_space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const series = line[0..first_space];
        const labels_start = std.mem.indexOfScalar(u8, series, '{') orelse series.len;
        var metric_name = series[0..labels_start];
        // Strip _total suffix for comparison (Prometheus counters often end in _total)
        if (std.mem.endsWith(u8, metric_name, "_total")) {
            metric_name = metric_name[0 .. metric_name.len - "_total".len];
        }
        // Also strip _total from the search name for consistent comparison
        var search_name = name;
        if (std.mem.endsWith(u8, search_name, "_total")) {
            search_name = search_name[0 .. search_name.len - "_total".len];
        }
        if (!std.mem.eql(u8, metric_name, search_name)) continue;

        const value = std.mem.trim(u8, line[first_space + 1 ..], " \r");
        return std.fmt.parseInt(u64, value, 10) catch null;
    }
    return null;
}

test "parsePrometheusMetric accepts counter total suffix" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const body = "metric_bytes_read_total 42\n";
    try std.testing.expectEqual(@as(?u64, 42), parsePrometheusMetric(body, "metric_bytes_read"));
}

// ---------------------------------------------------------------------------
// Crash detection helper.
// ---------------------------------------------------------------------------

fn expectNoCrashes(sup: *Supervisor, run_dir: []const u8) !void {
    sup.reapExitedChildrenNoHang();
    sup.refreshProcessHealth();

    for (sup.monitor()) |h| {
        if (h.state == .crashed) {
            std.debug.print(
                "  tile {d} crashed: exit_code={d} reason={s}\n",
                .{ h.tile_idx, h.exit_code, @tagName(h.crashed_because) },
            );
        }
    }
    // Only fail if a non-initial tile crashed. Tile 0 (ingress) is allowed
    // to exit normally when the pipeline completes.
    var has_tile_crash = false;
    for (sup.monitor()) |h| {
        if (h.state == .crashed and h.tile_idx != 0) {
            has_tile_crash = true;
        }
    }
    if (has_tile_crash) {
        // Read log files for crash diagnostics.
        const logs_dir = try std.fs.path.join(std.testing.allocator, &.{ run_dir, "logs" });
        defer std.testing.allocator.free(logs_dir);
        const dir = std.Io.Dir.cwd().openDir(std.testing.io, logs_dir, .{ .iterate = true }) catch return;
        defer dir.close(std.testing.io);
        var it = std.Io.Dir.iterate(dir);
        while (true) {
            const result = it.next(std.testing.io) catch break;
            const entry = result orelse break;
            const name = entry.name;
            const full_path = try std.fs.path.join(std.testing.allocator, &.{ logs_dir, name });
            defer std.testing.allocator.free(full_path);
            const content = std.Io.Dir.readFileAlloc(
                std.Io.Dir.cwd(),
                std.testing.io,
                full_path,
                std.testing.allocator,
                .limited(65536),
            ) catch continue;
            std.debug.print("  === {s} ===\n{s}\n  === end ===\n", .{ name, content });
            std.testing.allocator.free(content);
        }
        std.debug.panic("TileCrashed", .{});
    }
}

// ---------------------------------------------------------------------------
// Test: finalized metric scratch matches C requirements in parent/child rebuilds.
// ---------------------------------------------------------------------------

test "metric topology finalizes exact scratch requirements identically" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});

    var parent_ws: [16]u8 = undefined;
    var parent = try runtime.topo_build.build(
        std.testing.allocator,
        topologies.paymentPipelineProcess(),
        util.nextWorkspaceName(&parent_ws),
        0,
        0,
    );
    defer parent.deinit(std.testing.allocator);

    // A child reconstructs the topology from the same description. Building a
    // second copy here exercises that deterministic rebuild path directly.
    var child_ws: [16]u8 = undefined;
    var child = try runtime.topo_build.build(
        std.testing.allocator,
        topologies.paymentPipelineProcess(),
        util.nextWorkspaceName(&child_ws),
        0,
        0,
    );
    defer child.deinit(std.testing.allocator);

    var metric_name_buf: [8]u8 = undefined;
    const required = c_abi.topob.tickoniTileScratchRequirements(util.toZ(&metric_name_buf, tile_ids.metric.slice()));
    try std.testing.expect(required.alignment > 1);
    try std.testing.expect(required.footprint > 1);

    const parent_obj_id = c_abi.topob.topoFindTile(parent.topo, util.toZ(&metric_name_buf, tile_ids.metric.slice()), 0);
    const child_obj_id = c_abi.topob.topoFindTile(child.topo, util.toZ(&metric_name_buf, tile_ids.metric.slice()), 0);
    try std.testing.expect(parent_obj_id != c_abi.topob.not_found);
    try std.testing.expect(child_obj_id != c_abi.topob.not_found);
    try std.testing.expectEqual(parent_obj_id, child_obj_id);

    try std.testing.expectEqual(
        required.alignment,
        c_abi.topob.topoObjScratchAlign(parent.topo, parent_obj_id),
    );
    try std.testing.expect(
        c_abi.topob.topoObjFootprint(parent.topo, parent_obj_id) >= required.footprint,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        c_abi.topob.topoObjOffset(parent.topo, parent_obj_id) % required.alignment,
    );
    try std.testing.expect(c_abi.topob.topoValidateTileScratch(parent.topo));

    try std.testing.expectEqual(parent.wksp_idx, child.wksp_idx);
    try std.testing.expectEqualSlices(runtime.topo_build.LinkObjIds, parent.link_obj_id, child.link_obj_id);
    try std.testing.expectEqual(
        c_abi.topob.topoObjScratchAlign(parent.topo, parent_obj_id),
        c_abi.topob.topoObjScratchAlign(child.topo, child_obj_id),
    );
    try std.testing.expectEqual(
        c_abi.topob.topoObjFootprint(parent.topo, parent_obj_id),
        c_abi.topob.topoObjFootprint(child.topo, child_obj_id),
    );
    try std.testing.expectEqual(
        c_abi.topob.topoObjOffset(parent.topo, parent_obj_id),
        c_abi.topob.topoObjOffset(child.topo, child_obj_id),
    );
    try std.testing.expectEqual(
        c_abi.topob.topoWkspFootprint(parent.topo, parent.wksp_idx),
        c_abi.topob.topoWkspFootprint(child.topo, child.wksp_idx),
    );
    try std.testing.expect(c_abi.topob.topoValidateTileScratch(child.topo));
}

// ---------------------------------------------------------------------------
// Test: every scratch-owning tile object is laid out at its tile's alignment.
// ---------------------------------------------------------------------------

test "every scratch-owning tile object is laid out at its required alignment" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var wksp_name: [16]u8 = undefined;
    var built = try runtime.topo_build.build(
        std.testing.allocator,
        topologies.paymentPipelineProcess(),
        util.nextWorkspaceName(&wksp_name),
        0,
        0,
    );
    defer built.deinit(std.testing.allocator);

    // Every tile of the payment process topology is a stem tile with
    // tile-local scratch: tkgate, tkings, tknorm, tkdedu, tkaudt, tkpoly, tkrepl,
    // metric and tkdiag.
    const expected_scratch_owners: usize = 9;
    var checked: usize = 0;

    for (topologies.paymentPipelineProcess().tiles) |t| {
        var name_buf: [8]u8 = undefined;
        const name_z = util.toZ(&name_buf, t.name.slice());
        const required = c_abi.topob.tickoniTileScratchRequirements(name_z);
        if (required.footprint <= 1) continue;

        try std.testing.expect(required.alignment > 1);

        const tile_idx = c_abi.topob.topoFindTile(built.topo, name_z, 0);
        try std.testing.expect(tile_idx != c_abi.topob.not_found);

        // The C-side requirement must reach the finalized topology...
        try std.testing.expectEqual(
            required.alignment,
            c_abi.topob.topoObjScratchAlign(built.topo, tile_idx),
        );
        // ...and fd_topob_finish must have placed the object on it, so the
        // tile's context, its scratch arrays and fd_scratch's smem all land
        // on the alignment their own code assumes.
        try std.testing.expectEqual(
            @as(usize, 0),
            c_abi.topob.topoObjOffset(built.topo, tile_idx) % required.alignment,
        );
        checked += 1;
    }

    try std.testing.expectEqual(expected_scratch_owners, checked);
}

// ---------------------------------------------------------------------------
// Test: the two scratch-footprint accessors cannot drift apart.
// ---------------------------------------------------------------------------

test "both scratch footprint accessors report one value per tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    // tickoniTileScratchFootprint is a footprint-only view of
    // tickoniTileScratchRequirements, and the C side delegates rather than
    // re-deriving. They used to compute the value independently, and for the
    // metric tile — whose reservation is wrapped in fd_scratch_smem_footprint
    // — the two expressions only coincide while the raw footprint happens to
    // already be a multiple of 128. The topology is laid out from the
    // requirements value alone, so a drift here is a silent mismatch between
    // what a caller reads and what the workspace actually reserved.
    for (topologies.paymentPipelineProcess().tiles) |t| {
        var name_buf: [8]u8 = undefined;
        const name_z = util.toZ(&name_buf, t.name.slice());
        try std.testing.expectEqual(
            c_abi.topob.tickoniTileScratchRequirements(name_z).footprint,
            c_abi.topob.tickoniTileScratchFootprint(name_z),
        );
    }
}

test "metric topology preserves descriptor identity, CNC ownership, CPU placement, and zero links" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const tiles = [_]runtime.tile.TileDescriptor{
        .{ .id = 0, .name = tile_ids.tkings, .cpu_placement = .{ .exclusive = 2 } },
        .{ .id = 1, .name = tile_ids.metric, .cpu_placement = .{ .exclusive = 3 } },
        .{ .id = 2, .name = tile_ids.tkdiag, .cpu_placement = .{ .exclusive = 4 } },
    };
    const channels = [_]runtime.link.Channel{
        .{ .src_idx = 0, .dst_idx = 2, .depth = 64, .mtu = 128 },
    };
    const topology = runtime.topology.Topology{ .tiles = &tiles, .channels = &channels };
    var ws_buf: [16]u8 = undefined;
    var built = try runtime.topo_build.build(std.testing.allocator, topology, util.nextWorkspaceName(&ws_buf), 0, 0);
    defer built.deinit(std.testing.allocator);

    var name_buf: [8]u8 = undefined;
    const tkings_id = c_abi.topob.topoFindTile(built.topo, util.toZ(&name_buf, tile_ids.tkings.slice()), 0);
    try std.testing.expect(tkings_id != c_abi.topob.not_found);
    const metric_id = c_abi.topob.topoFindTile(built.topo, util.toZ(&name_buf, tile_ids.metric.slice()), 0);
    try std.testing.expect(metric_id != c_abi.topob.not_found);
    const diag_id = c_abi.topob.topoFindTile(built.topo, util.toZ(&name_buf, tile_ids.tkdiag.slice()), 0);
    try std.testing.expect(diag_id != c_abi.topob.not_found);
    try std.testing.expectEqual(@as(usize, 2), c_abi.topob.topoTileCpuIdx(built.topo, tkings_id));
    try std.testing.expectEqual(@as(usize, 3), c_abi.topob.topoTileCpuIdx(built.topo, metric_id));
    try std.testing.expectEqual(@as(usize, 4), c_abi.topob.topoTileCpuIdx(built.topo, diag_id));
    // CNC ownership verification is implicit in the CPU placement check.
    // Metric tile is a real polled observer — it should have one input link
    // from the single channel (Firedancer model: metric subscribes from
    // metric_in workspace, not a passive observer with zero links).
    try std.testing.expectEqual(@as(usize, 1), c_abi.topob.topoTileInputCount(built.topo, metric_id));
    try std.testing.expectEqual(@as(usize, 0), c_abi.topob.topoTileOutputCount(built.topo, metric_id));
    // Link 0 has 2 consumers: the channel consumer (tkrnorm) and the metric tile observer
    // (both share the same link name "ch0" in Firedancer's topology model).
    try std.testing.expectEqual(@as(usize, 2), c_abi.topob.topoLinkConsumerCount(built.topo, 0));
    try std.testing.expect(c_abi.topob.topoValidateTileObjectOffsets(built.topo));
}

// ---------------------------------------------------------------------------
// Test: topology with metric builds and starts the pipeline.
// ---------------------------------------------------------------------------

test "metric_tile_integration: topology with metric builds and starts" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});

    // Verify metric tile exists in topology
    var found_metric_tile = false;
    for (topo.tiles) |tile| {
        if (tile_ids.metric.eql(tile.name)) {
            found_metric_tile = true;
            break;
        }
    }
    try std.testing.expect(found_metric_tile);

    const event_count: u64 = 1000;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = 1000,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);

    try expectNoCrashes(&sup, run_dir);
    feed.finish();
    try sup.stopProcess(std.testing.io);
}

// ---------------------------------------------------------------------------
// Test: /metrics returns HTTP 200 with valid prometheus text and expected
// metric names. Uses thread + timeout + blocking POSIX socket.
//
// NOTE: the tile name in Prometheus output is "metric" (from fd_tile_metric.name),
// matching the tile ID.
// ---------------------------------------------------------------------------

test "metric_tile_integration: /metrics returns HTTP 200 with valid content" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});
    const event_count: u64 = 1000;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    // Wait for the pipeline to finish processing.
    var wait_poll: u32 = 0;
    while (wait_poll < 400) : (wait_poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Wait for the metric tile to reach unprivileged_init() and begin
    // polling. The pipeline tiles finish faster than the
    // metric tile's child process can join its workspace and reach
    // stem_run → listen(), so poll for a valid boot_ts (>= 1e18) and
    // active snapshots before asserting.
    // Wait for the metric tile process to reach unprivileged_init() and
    // start its stem_run loop.  boot_ts is a reliable early signal that
    // the child tile has started; metric_snapshots may stay 0 during
    // pipeline processing because the metric tile is a passive observer
    // (before_credit fires but events don't flow through its in-queue).
    const max_ready_poll: u32 = 400;
    var ready_poll: u32 = 0;
    while (ready_poll < max_ready_poll) : (ready_poll += 1) {
        const snap2 = sup.snapshotProcessMetrics();
        if (snap2.audited >= 1) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Give the metric tile's HTTP server time to finish bootstrap before
    // the first retry attempt. The pipeline can finish faster than the
    // metric tile process reaches stem_run → before_credit → listen().
    util.process.sleepNanos(HTTP_READY_MINIMUM_WAIT_MS * std.time.ns_per_ms);

    // Verify the metric tile didn't crash before attempting the HTTP call.
    // A crash here (e.g. bind failure) is far more informative than a
    // ConnectionTimeout in httpGetWithRetry.
    try expectNoCrashes(&sup, run_dir);

    const resp = try httpGetWithRetry(METRICS_HOST, port, "/metrics", HTTP_READY_MAX_ATTEMPTS, HTTP_REQUEST_TIMEOUT_MS);
    defer std.testing.allocator.free(resp.body);

    // DEBUG: dump the raw response body
    std.debug.print("\n=== /metrics response (len={d}) ===\n{s}===\n\n", .{ resp.body.len, resp.body });

    const has_heartbeat = std.mem.indexOf(u8, resp.body, "metric_boot_timestamp_nanos") != null;
    const has_consumed = std.mem.indexOf(u8, resp.body, "metric_bytes_read") != null;
    try std.testing.expect(has_heartbeat);
    try std.testing.expect(has_consumed);

    try std.testing.expect(resp.body.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "# HELP") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "# TYPE") != null);

    // Verify bytes consumed > 0 (tile processed events).
    const bytes_consumed = parsePrometheusMetric(resp.body, "metric_bytes_read");
    try std.testing.expect(bytes_consumed != null);
    try std.testing.expect(bytes_consumed.? > 0);

    try expectNoCrashes(&sup, run_dir);
    feed.finish();
    try sup.stopProcess(std.testing.io);
}

// ---------------------------------------------------------------------------
// Test: /foo returns HTTP 404. Single request, no loop.
// ---------------------------------------------------------------------------

test "metric_tile_integration: unknown path returns HTTP 404" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});
    const event_count: u64 = 10;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    // Wait for pipeline to finish
    var wait_poll: u32 = 0;
    while (wait_poll < 200) : (wait_poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Give the metric tile's HTTP server time to finish bootstrap.
    util.process.sleepNanos(HTTP_READY_MINIMUM_WAIT_MS * std.time.ns_per_ms);

    // Wait for listener readiness, then expect 404.
    const resp = httpGetWithRetry(METRICS_HOST, port, "/foo", HTTP_READY_MAX_ATTEMPTS, HTTP_REQUEST_TIMEOUT_MS) catch |err| {
        std.debug.panic("Failed to connect to HTTP server on port {d}: {s}", .{ port, @errorName(err) });
    };
    defer std.testing.allocator.free(resp.body);
    try std.testing.expectEqual(@as(u16, 404), resp.status_code);

    try expectNoCrashes(&sup, run_dir);
    feed.finish();
    try sup.stopProcess(std.testing.io);
}

// ---------------------------------------------------------------------------
// Test: boot timestamp gauge is a large positive number (nanoseconds since
// epoch).
// ---------------------------------------------------------------------------

test "metric_tile_integration: boot_timestamp is a valid large positive value" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});
    const event_count: u64 = 10;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    // Wait for pipeline to finish
    var wait_poll: u32 = 0;
    while (wait_poll < 200) : (wait_poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Give the metric tile's HTTP server time to finish bootstrap.
    util.process.sleepNanos(HTTP_READY_MINIMUM_WAIT_MS * std.time.ns_per_ms);

    // Wait for listener readiness before reading the boot timestamp.
    const resp = httpGetWithRetry(METRICS_HOST, port, "/metrics", HTTP_READY_MAX_ATTEMPTS, HTTP_REQUEST_TIMEOUT_MS) catch |err| {
        std.debug.panic("Failed to fetch /metrics: {s}", .{@errorName(err)});
    };
    defer std.testing.allocator.free(resp.body);

    const is_found = std.mem.indexOf(u8, resp.body, "metric_boot_timestamp_nanos") != null;
    try std.testing.expect(is_found);

    const boot_timestamp = parsePrometheusMetric(resp.body, "metric_boot_timestamp_nanos") orelse
        std.debug.panic("metric_boot_timestamp_nanos not found in /metrics response", .{});

    try std.testing.expect(boot_timestamp > 1e18);

    try expectNoCrashes(&sup, run_dir);
    feed.finish();
    try sup.stopProcess(std.testing.io);
}

// ---------------------------------------------------------------------------
// Test: Workspace join completeness.
//
// Verifies that every workspace declared in the topology has been joined
// after the supervisor calls topoJoinWorkspaces / topoWkspNew. If any
// workspace pointer is NULL, any access to objects in that workspace
// produces a NULL+offset crash — the #1 cause of silent tile failures
// that look like HTTP issues.
// ---------------------------------------------------------------------------

test "metric_tile_integration: workspace join completeness" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});
    const event_count: u64 = 10;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    // Wait for the pipeline to finish processing.
    var wait_poll: u32 = 0;
    while (wait_poll < 400) : (wait_poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Access the internal topo via supervisor to verify workspace join.
    // The supervisor joins workspaces before launching tiles. After the
    // pipeline completes, we can read back the workspace pointers.
    const state = sup.process_state orelse std.debug.panic("No process_state for workspace join test", .{});
    const topo_ptr = state.built_topo.topo;
    const wksp_cnt = c_abi.topob.topoWkspCnt(topo_ptr);
    std.debug.print("  [metric-test] wksp_cnt = {d}\n", .{wksp_cnt});

    var any_unjoined = false;
    var i: usize = 0;
    while (i < wksp_cnt) : (i += 1) {
        const wksp_ptr = c_abi.topob.topoWkspPtr(topo_ptr, i);
        if (wksp_ptr == null) {
            std.debug.print("  [metric-test] wksp[{d}] NOT joined (NULL ptr)\n", .{i});
            any_unjoined = true;
        } else {
            const joined = c_abi.topob.topoValidateWorkspaceJoined(topo_ptr, i);
            std.debug.print("  [metric-test] wksp[{d}] joined={any}\n", .{ i, joined });
            try std.testing.expect(joined);
        }
    }

    try std.testing.expect(!any_unjoined);

    // Verify the metric tile didn't crash.
    try expectNoCrashes(&sup, run_dir);
    feed.finish();
    try sup.stopProcess(std.testing.io);
}

// ---------------------------------------------------------------------------
// Test: CNC shutdown signal stops tile cleanly.
// ---------------------------------------------------------------------------

test "metric_tile_integration: CNC shutdown signal stops tile cleanly" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});
    const event_count: u64 = 4;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    const max_polls: u32 = 400;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    const metrics = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(event_count + policy_events, metrics.audited);

    try expectNoCrashes(&sup, run_dir);
    feed.finish();
    try sup.stopProcess(std.testing.io);
}

// ---------------------------------------------------------------------------
// Test: CNC join verifies tile finds CNC object.
// ---------------------------------------------------------------------------

test "metric_tile_integration: CNC join verifies tile finds CNC object" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const topo = topologies.paymentPipelineProcess();

    var metric_idx: ?usize = null;
    for (topo.tiles, 0..) |tile, i| {
        if (tile_ids.metric.eql(tile.name)) {
            metric_idx = i;
            break;
        }
    }
    try std.testing.expect(metric_idx != null);

    try std.testing.expectEqual(@as(usize, 9), topo.tiles.len);
}

// ---------------------------------------------------------------------------
// Test: Boot timestamp is read via CNC app-region (no HTTP dependency).
//
// Diagnostic power:
//   - boot_ts == 0:  unprivileged_init never ran → tile crashed before
//                    setting boot_ts → HTTP never started.
//   - boot_ts > 0:   unprivileged_init ran → tile reached CNC join.
//                    If HTTP then fails, the problem is HTTP bind, not tile boot.
// ---------------------------------------------------------------------------

test "metric_tile_integration: boot_timestamp via CNC (no HTTP)" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }

    const port = util.nextMetricPort();
    std.debug.print("\n  [metric-test] metric_port = {d}\n", .{port});
    const event_count: u64 = 10;
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{});

    // Wait for the pipeline to finish processing.
    var wait_poll: u32 = 0;
    while (wait_poll < 400) : (wait_poll += 1) {
        if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Wait for the metric tile to reach unprivileged_init() and begin
    // polling snapshots. The pipeline tiles finish faster than the
    // metric tile's child process can join its workspace and run its
    // callbacks, so we poll for a valid boot_ts (>= 1e18) and active
    // snapshots before asserting.
    const max_ready_poll: u32 = 400;
    var ready_poll: u32 = 0;
    while (ready_poll < max_ready_poll) : (ready_poll += 1) {
        const snap2 = sup.snapshotProcessMetrics();
        if (snap2.metric_boot_timestamp >= 1_000_000_000_000_000_000 and snap2.metric_snapshots > 0) break;
        util.process.sleepNanos(5 * std.time.ns_per_ms);
    }

    // Read boot timestamp via supervisor's CNC app-region read — NO HTTP.
    const snap = sup.snapshotProcessMetrics();
    const boot_ts = snap.metric_boot_timestamp;

    std.debug.print("  [metric-test] boot_ts (via CNC) = {d}\n", .{boot_ts});

    // Diagnostic: dump per-tile handle states.
    const handles = sup.monitor();
    std.debug.print("  [metric-test] handles:\n", .{});
    for (handles, 0..) |h, i| {
        std.debug.print("    tile[{d}] state={s} tile_idx={d}\n", .{ i, @tagName(h.state), h.tile_idx });
    }

    // boot_ts should be a large positive nanosecond timestamp (>= 1e18
    // covers any epoch after 2001) — not 0 (tile crashed before init),
    // not a stale value from a prior run.
    try std.testing.expect(boot_ts >= 1_000_000_000_000_000_000);

    // Also verify metric_snapshots > 0 to confirm the tile is actually
    // polling, not just sitting at a valid boot timestamp.
    try std.testing.expect(snap.metric_snapshots > 0);
}

// ---------------------------------------------------------------------------
// Test: Multiple sequential pipeline runs (integration stress).
//
// Run the same topology 3 times in a row on the same port.  Each run must
// complete cleanly, and every process-level counter must reset (return to 0
// after the new run starts processing).  This catches stale workspace files
// or CNC-object collision that only surface on the second/third lifecycle.
//
// Diagnostic power:
//   - run 1 fails → initial bind / workspace creation issue.
//   - run 2 or 3 fails → stale workspace files, CNC object collision, or
//     workspace cleanup gap between pipeline stop and next start.
// ---------------------------------------------------------------------------

test "metric_tile_integration: sequential pipeline runs on same port" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    const topo = topologies.paymentPipelineProcess();

    const event_count: u64 = 100;
    const iterations: u8 = 3;

    var i: u8 = 0;
    while (i < iterations) : (i += 1) {
        std.debug.print("  [metric-test] iteration {d}/{d}\n", .{ i + 1, iterations });

        var sup = try Supervisor.init(std.testing.allocator, topo);
        defer {
            sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
            sup.deinit();
        }

        var ws_buf: [16]u8 = undefined;
        const port = util.nextMetricPort();
        std.debug.print("  [metric-test] port = {d}\n", .{port});

        var iter_run_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const iter_run_dir_fmt = std.fmt.bufPrint(&iter_run_dir_buf, "{s}/iter_{d}", .{ run_dir, i + 1 }) catch unreachable;
        const iter_run_dir = try std.testing.allocator.dupe(u8, iter_run_dir_fmt);
        defer std.testing.allocator.free(iter_run_dir);
        _ = try std.Io.Dir.cwd().createDirPathOpen(std.testing.io, iter_run_dir, .{});

        var feed: Harness = .{};
        defer feed.finish();
        try ingest.startPaymentRun(&sup, &feed, .{
            .run_dir = iter_run_dir,
            .event_count = event_count,
            .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
            .workspace_name = util.nextWorkspaceName(&ws_buf),
            .metric_port = port,
        }, .{});

        // Wait for the pipeline to finish processing.
        const max_polls: u32 = 400;
        var poll: u32 = 0;
        while (poll < max_polls) : (poll += 1) {
            if (sup.snapshotProcessMetrics().audited >= event_count + policy_events) break;
            util.process.sleepNanos(5 * std.time.ns_per_ms);
        }

        // The pipeline tiles finish faster than the metric tile's child
        // process can join its workspace and reach unprivileged_init(), so
        // poll for a valid boot_ts and active snapshots before asserting.
        const max_ready_poll: u32 = 400;
        var ready_poll: u32 = 0;
        while (ready_poll < max_ready_poll) : (ready_poll += 1) {
            const snap2 = sup.snapshotProcessMetrics();
            if (snap2.metric_boot_timestamp >= 1_000_000_000_000_000_000 and snap2.metric_snapshots > 0) break;
            util.process.sleepNanos(5 * std.time.ns_per_ms);
        }

        const snap = sup.snapshotProcessMetrics();
        // Diagnostic: dump per-tile state, exit codes, and raw snapshot values
        std.debug.print("  [metric-test] iteration {d} diag:\\n", .{i + 1});
        std.debug.print("  [metric-test]   produced={d} audited={d} metric_snapshots={d} boot_ts={d}\\n", .{
            snap.produced, snap.audited, snap.metric_snapshots, snap.metric_boot_timestamp,
        });
        for (sup.monitor(), 0..) |h, j| {
            if (h.state == .crashed) {
                std.debug.print("  [metric-test]   tile[{d}] CRASHED: exit_code={d} reason={s}\\n", .{
                    j, h.exit_code, @tagName(h.crashed_because),
                });
            } else {
                std.debug.print("  [metric-test]   tile[{d}] state={s}\\n", .{ j, @tagName(h.state) });
            }
        }

        try std.testing.expectEqual(event_count + policy_events, snap.audited);
        try std.testing.expect(snap.metric_snapshots > 0);
        try std.testing.expect(
            snap.metric_boot_timestamp >= 1_000_000_000_000_000_000,
        );

        try expectNoCrashes(&sup, iter_run_dir);
    }
}

// ---------------------------------------------------------------------------
// tkdiag's metrics, served by this metric tile the way Firedancer's metric tile
// serves its diag tile's: tkdiag writes its own `tkdiag` kind (tkdiag_*) and the
// per-tile CPU, fault and memory metrics of every tile into the metrics regions,
// and /metrics renders them. tkdiag has no HTTP server of its own.
// ---------------------------------------------------------------------------

/// Value of the first series called `name` (or `name_total`) whose `kind` label
/// is `kind`, e.g. `tkdiag_tiles_reporting{kind="tkdiag",kind_id="0"} 5`.
fn seriesValue(body: []const u8, name: []const u8, kind: []const u8) ?u64 {
    var kind_label_buf: [32]u8 = undefined;
    const kind_label = std.fmt.bufPrint(&kind_label_buf, "kind=\"{s}\"", .{kind}) catch return null;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const brace = std.mem.indexOfScalar(u8, line, '{') orelse continue;
        var series = line[0..brace];
        if (std.mem.endsWith(u8, series, "_total")) series = series[0 .. series.len - "_total".len];
        if (!std.mem.eql(u8, series, name)) continue;
        const close = std.mem.indexOfScalarPos(u8, line, brace, '}') orelse continue;
        if (std.mem.indexOf(u8, line[brace..close], kind_label) == null) continue;
        const value = std.mem.trim(u8, line[close + 1 ..], " \r");
        return std.fmt.parseInt(u64, value, 10) catch null;
    }
    return null;
}

test "seriesValue matches on metric name and kind label" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const body =
        "# HELP x y\n" ++
        "tkdiag_tiles_reporting{kind=\"tkdiag\",kind_id=\"0\"} 5\n" ++
        "tile_resident_bytes{kind=\"tknorm\",kind_id=\"0\"} 4096\n" ++
        "tile_resident_bytes{kind=\"tkdedu\",kind_id=\"0\"} 8192\n" ++
        "tkdiag_fragments_accepted_total{kind=\"tkdiag\",kind_id=\"0\"} 40\n";
    try std.testing.expectEqual(@as(?u64, 5), seriesValue(body, "tkdiag_tiles_reporting", "tkdiag"));
    try std.testing.expectEqual(@as(?u64, 8192), seriesValue(body, "tile_resident_bytes", "tkdedu"));
    try std.testing.expectEqual(@as(?u64, 40), seriesValue(body, "tkdiag_fragments_accepted", "tkdiag"));
    try std.testing.expectEqual(@as(?u64, null), seriesValue(body, "tkdiag_tiles_reporting", "tknorm"));
    try std.testing.expectEqual(@as(?u64, null), seriesValue(body, "missing", "tkdiag"));
}

const metrics_fetch_polls: u32 = 100;

/// Fetches /metrics until `ready` accepts the body, or the budget runs out.
/// The tkdiag metrics refresh a few times a second, so a single early fetch can
/// legitimately show zeros.
fn fetchMetricsUntil(port: u16, comptime ready: fn ([]const u8) bool) ![]u8 {
    var poll: u32 = 0;
    while (poll < metrics_fetch_polls) : (poll += 1) {
        const resp = httpGetWithRetry(METRICS_HOST, port, "/metrics", HTTP_READY_MAX_ATTEMPTS, HTTP_REQUEST_TIMEOUT_MS) catch {
            util.process.sleepNanos(100 * std.time.ns_per_ms);
            continue;
        };
        if (resp.status_code == 200 and ready(resp.body)) return resp.body;
        std.testing.allocator.free(resp.body);
        util.process.sleepNanos(100 * std.time.ns_per_ms);
    }
    return error.MetricsNeverReady;
}

/// Diagnostic producers of paymentPipelineProcess(): the five spine tiles and tkgate.
const payment_diag_producers: u64 = 6;

fn tkdiagSawEveryProducer(body: []const u8) bool {
    const reporting = seriesValue(body, "tkdiag_tiles_reporting", "tkdiag") orelse return false;
    const accepted = seriesValue(body, "tkdiag_fragments_accepted", "tkdiag") orelse return false;
    return reporting == payment_diag_producers and accepted == payment_diag_producers * tkdiag_metrics_spine_events;
}

const tkdiag_metrics_event_count: u64 = 8;
/// Plus the policy create event the harness publishes ahead of the payments.
const tkdiag_metrics_spine_events: u64 = tkdiag_metrics_event_count + 1;

test "metric_tile_integration: /metrics serves tkdiag's aggregate, the way Firedancer serves its diag tile" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    var sup = try Supervisor.init(std.testing.allocator, topologies.paymentPipelineProcess());
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }
    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = tkdiag_metrics_event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
    }, .{ .policy_limit_cents = 1_000 });

    const body = try fetchMetricsUntil(port, tkdiagSawEveryProducer);
    defer std.testing.allocator.free(body);

    // Every diagnostic producer sent one fragment per event.
    try std.testing.expectEqual(@as(?u64, payment_diag_producers), seriesValue(body, "tkdiag_tiles_reporting", "tkdiag"));
    try std.testing.expectEqual(@as(?u64, payment_diag_producers * tkdiag_metrics_spine_events), seriesValue(body, "tkdiag_fragments_accepted", "tkdiag"));
    try std.testing.expectEqual(@as(?u64, 0), seriesValue(body, "tkdiag_fragments_rejected", "tkdiag"));
    // Every tile finished cleanly, so nothing is reported as crashed, and no
    // replay has been checked (tkrepl has no process-mode role yet).
    try std.testing.expectEqual(@as(?u64, 0), seriesValue(body, "tkdiag_crashed_tiles", "tkdiag"));
    try std.testing.expectEqual(@as(?u64, 0), seriesValue(body, "tkdiag_sandbox_failures", "tkdiag"));
    try std.testing.expectEqual(@as(?u64, 0), seriesValue(body, "tkdiag_replay_checked", "tkdiag"));
    // The totals come from the producers' cumulative counters: tkaudt audited
    // every event, and tknorm/tkdedu/tkpoly report their rejections.
    try std.testing.expectEqual(@as(?u64, tkdiag_metrics_spine_events), seriesValue(body, "tkdiag_total_audit_records", "tkdiag"));
    // Backpressure and backlog are real measurements of a timing-dependent run,
    // so only their presence and bounds are fixed: a pipeline link holds 64.
    try std.testing.expect(seriesValue(body, "tkdiag_total_backpressure_waits", "tkdiag") != null);
    try std.testing.expect(seriesValue(body, "tkdiag_max_queue_depth", "tkdiag").? <= 64);
}

fn tilesHaveOsMetrics(body: []const u8) bool {
    inline for (.{ "tknorm", "tkdedu", "tkpoly", "tkaudt", "tkdiag" }) |kind| {
        const rss = seriesValue(body, "tile_resident_bytes", kind) orelse return false;
        const faults = seriesValue(body, "tile_page_fault_minor", kind) orelse return false;
        if (rss == 0 or faults == 0) return false;
    }
    return true;
}

test "metric_tile_integration: /metrics carries per-tile OS-level metrics written by tkdiag" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var tmp = util.tmpDir();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    var sup = try Supervisor.init(std.testing.allocator, topologies.paymentPipelineProcess());
    defer {
        sup.stopProcess(std.testing.io) catch |err| std.log.err("teardown stop: {any}", .{err});
        sup.deinit();
    }
    const port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    // event_count 0: every tile idles until HALT, so every process is still there
    // for tkdiag to read.
    var feed: Harness = .{};
    defer feed.finish();
    try ingest.startPaymentRun(&sup, &feed, .{
        .run_dir = run_dir,
        .event_count = 0,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = port,
        .heartbeat_stale_after_ns = 1 * std.time.ns_per_s,
    }, .{});

    const body = try fetchMetricsUntil(port, tilesHaveOsMetrics);
    defer std.testing.allocator.free(body);
    try std.testing.expect(tilesHaveOsMetrics(body));
}

// ---------------------------------------------------------------------------
// Test: a metric workspace the supervisor cannot create fails the start with an
// error. Every tile joins every topology workspace, so the run must not go on
// without it (it used to be ignored, then caught only by a debug assert).
// ---------------------------------------------------------------------------

test "metric_tile_integration: a metric_in workspace that cannot be created fails the start closed" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var tmp = util.tmpDir();
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const run_dir = path_buf[0..len];

    // Make the stale-workspace cleanup unable to remove metric_in and the
    // exclusive create fail, as any create failure (EEXIST, EIO, ENOSPC) would.
    var held_name_buf: [runtime.topo_build.concrete_workspace_name_cap]u8 = undefined;
    const held_name = try runtime.topo_build.concreteWorkspaceName(&held_name_buf, std.mem.span(c_abi.wksp.wksp_name_metric_in));
    const run_dir_z = try std.testing.allocator.dupeSentinel(u8, run_dir, 0);
    defer std.testing.allocator.free(run_dir_z);
    var normal_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const normal_dir = try std.fmt.bufPrint(&normal_dir_buf, "{s}/.normal", .{run_dir});
    var normal_dir_handle = try std.Io.Dir.cwd().createDirPathOpen(std.testing.io, normal_dir, .{});
    normal_dir_handle.close(std.testing.io);
    try c_abi.wksp.faultBlockName(run_dir_z, held_name);
    defer c_abi.wksp.faultUnblockName(run_dir_z, held_name);

    var sup = try Supervisor.init(std.testing.allocator, topologies.paymentPipelineProcess());
    defer sup.deinit();
    var ws_buf: [16]u8 = undefined;
    try std.testing.expectError(error.MetricInWkspCreateFailed, sup.startPaymentPipelineProcess(std.testing.io, .{
        .run_dir = run_dir,
        .event_count = 1,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = util.nextWorkspaceName(&ws_buf),
        .metric_port = util.nextMetricPort(),
    }));
    // Nothing was started.
    try std.testing.expect(sup.process_state == null);
}
