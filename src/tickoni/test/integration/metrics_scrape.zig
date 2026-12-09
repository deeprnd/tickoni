/// Scrapes the metric tile's /metrics endpoint for integration tests: a
/// bounded HTTP GET through metric_http_get.py (cross-platform, no POSIX socket
/// code) and a lookup of one Prometheus series by name and `kind` label.
///
/// Shared by test roots that start a topology with a metric tile
/// (test_tile_metric, test_tile_tkagnt).
const std = @import("std");
const builtin = @import("builtin");
const util = @import("util");

pub const metrics_host = "127.0.0.1";
const python = if (builtin.os.tag == .windows) "py" else "python3";
pub const http_ready_max_attempts: u8 = 20;
pub const http_request_timeout_ms: u32 = 500;
const metrics_fetch_polls: u32 = 100;
/// Largest response the HTTP client script may print.
const stdout_limit_bytes: usize = 1 << 20;

pub const HttpResponse = struct {
    status_code: u16,
    body: []u8,
    /// The request's own duration as the client measured it (connect to last
    /// body byte), excluding the client process's start-up; 0 for an error
    /// response.
    elapsed_us: u64 = 0,
};

/// Find the metric_http_get.py script relative to the working directory.
fn httpScriptPath(allocator: std.mem.Allocator) ![]const u8 {
    return try std.fs.path.join(allocator, &.{
        "src", "tickoni", "test", "integration", "metric_http_get.py",
    });
}

/// Spawn the Python HTTP client script and return the response.
pub fn httpGetProcess(host: []const u8, port: u16, path: []const u8, timeout_ms: u32) anyerror!HttpResponse {
    const script_path = httpScriptPath(std.testing.allocator) catch unreachable;
    defer std.testing.allocator.free(script_path);

    const port_str = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{port});
    const timeout_str = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{timeout_ms});
    defer std.testing.allocator.free(port_str);
    defer std.testing.allocator.free(timeout_str);

    const result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{
            python,
            script_path,
            host,
            port_str,
            path,
            timeout_str,
        },
        // The 15-tile workflow's /metrics, JSON-escaped, is above 64 KiB.
        .stdout_limit = .limited(stdout_limit_bytes),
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
    var elapsed_us: u64 = 0;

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
    if (obj.get("elapsed_us")) |e_val| {
        switch (e_val) {
            .integer => |v| elapsed_us = std.math.cast(u64, v) orelse 0,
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
        .elapsed_us = elapsed_us,
    };
}

/// Retry httpGetProcess with bounded attempts.
pub fn httpGetWithRetry(host: []const u8, port: u16, path: []const u8, max_attempts: u8, timeout_ms: u32) anyerror!HttpResponse {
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

/// Value of the first series called `name` (or `name_total`) whose `kind` label
/// is `kind`, e.g. `tkdiag_tiles_reporting{kind="tkdiag",kind_id="0"} 5`.
pub fn seriesValue(body: []const u8, name: []const u8, kind: []const u8) ?u64 {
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

/// Fetches /metrics until `ready` accepts the body, or the budget runs out.
/// The tkdiag metrics refresh a few times a second, so a single early fetch can
/// legitimately show zeros.
pub fn fetchMetricsUntil(port: u16, comptime ready: fn ([]const u8) bool) ![]u8 {
    var poll: u32 = 0;
    while (poll < metrics_fetch_polls) : (poll += 1) {
        const resp = httpGetWithRetry(metrics_host, port, "/metrics", http_ready_max_attempts, http_request_timeout_ms) catch {
            util.process.sleepNanos(100 * std.time.ns_per_ms);
            continue;
        };
        if (resp.status_code == 200 and ready(resp.body)) return resp.body;
        std.testing.allocator.free(resp.body);
        util.process.sleepNanos(100 * std.time.ns_per_ms);
    }
    return error.MetricsNeverReady;
}
