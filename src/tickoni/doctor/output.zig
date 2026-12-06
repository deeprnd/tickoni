/// Doctor output formatting — text and JSON modes.
const std = @import("std");
const checks = @import("doctor_checks");
const Result = checks.Result;
const Status = checks.Status;
const runAll = checks.runAll;

/// The host line every report starts with: OS and architecture. Every
/// platform runs the same runtime contract (doc/knowledge/platform-tiers.md),
/// so the report names the host and nothing else: no tier, no degradations,
/// no excluded tiles.
const host = @import("host");

/// Format doctor results as text output.
pub fn formatText(results: []const Result, w: anytype) !void {
    try w.print("tickoni doctor — host report\n", .{});
    try w.print("OS: {s} | arch: {s}\n", .{ host.detectOsString(), host.detectArchString() });

    try w.print("---\n", .{});

    var pass_count: usize = 0;
    var warn_count: usize = 0;
    var fail_count: usize = 0;
    for (results) |r| {
        try r.toString(w);
        switch (r.status) {
            .pass => pass_count += 1,
            .warn => warn_count += 1,
            .fail => fail_count += 1,
        }
    }
    try w.print("---\n", .{});
    try w.print("Checks: {d} pass, {d} warn, {d} fail\n", .{
        pass_count, warn_count, fail_count,
    });
    if (fail_count > 0) {
        try w.print("RESULT: FAIL\n", .{});
    } else if (warn_count > 0) {
        try w.print("RESULT: WARN\n", .{});
    } else {
        try w.print("RESULT: PASS\n", .{});
    }
}

/// Format doctor results as JSON output.
pub fn formatJson(results: []const Result, w: anytype) !void {
    var pass_count: usize = 0;
    var warn_count: usize = 0;
    var fail_count: usize = 0;
    for (results) |r| {
        switch (r.status) {
            .pass => pass_count += 1,
            .warn => warn_count += 1,
            .fail => fail_count += 1,
        }
    }

    try w.writeAll("{\n");
    try w.print("  \"os\": \"{s}\",\n", .{host.detectOsString()});
    try w.print("  \"arch\": \"{s}\",\n", .{host.detectArchString()});
    try w.print("  \"result\": \"{s}\",\n", .{
        if (fail_count > 0) "FAIL" else if (warn_count > 0) "WARN" else "PASS",
    });
    try w.print("  \"counts\": {{\"pass\": {d}, \"warn\": {d}, \"fail\": {d}}},\n", .{
        pass_count, warn_count, fail_count,
    });
    try w.writeAll("  \"checks\": [\n");
    for (results, 0..) |r, i| {
        const status_str = switch (r.status) {
            .pass => "pass",
            .warn => "warn",
            .fail => "fail",
        };
        try w.print("    {{\"name\": \"{s}\", \"status\": \"{s}\", \"message\": \"{s}\"}}", .{
            r.name,
            status_str,
            r.message(),
        });
        if (i < results.len - 1) try w.writeAll(",");
        try w.writeAll("\n");
    }
    try w.writeAll("  ]\n");
    try w.writeAll("}\n");
}

/// Format modes for doctor output.
pub const Format = enum { text, json };

/// Runs every doctor check once, writes the report in `fmt`, and returns how
/// many checks failed.
pub fn runAndFormat(io: std.Io, gpa: std.mem.Allocator, fmt: Format, writer: anytype) !usize {
    var results: [20]Result = undefined;
    const count = runAll(&results, io, gpa);
    const checked_results = results[0..count];
    switch (fmt) {
        .text => try formatText(checked_results, writer),
        .json => try formatJson(checked_results, writer),
    }
    var fail_count: usize = 0;
    for (checked_results) |r| {
        if (r.status == .fail) fail_count += 1;
    }
    return fail_count;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "formatText produces header" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const results: []const Result = &.{
        Result.initOwnedMessage("os", .pass, "macOS 14.0"),
        Result.initOwnedMessage("zig", .warn, "scaffold"),
    };
    try formatText(results, &w);
    const output = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, output, "tickoni doctor"));
    // The host, and no capability tier or degradation: every platform runs
    // the same runtime contract.
    try std.testing.expect(std.mem.indexOf(u8, output, "OS: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "tier") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Degradations") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "excluded") == null);
}

test "formatText includes counts" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const results: []const Result = &.{
        Result.initOwnedMessage("a", .pass, ""),
        Result.initOwnedMessage("b", .warn, ""),
        Result.initOwnedMessage("c", .pass, ""),
    };
    try formatText(results, &w);
    const output = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "2 pass") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "1 warn") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "0 fail") != null);
}

test "formatJson produces valid JSON structure" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const results: []const Result = &.{
        Result.initOwnedMessage("os", .pass, "macOS"),
    };
    try formatJson(results, &w);
    const output = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, output, "{"));
    try std.testing.expect(std.mem.endsWith(u8, output, "}\n"));
    try std.testing.expect(std.mem.indexOf(u8, output, "\"checks\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"name\": \"os\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"os\": ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"arch\": ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "platform_tier") == null);
}

test "formatText with failures shows FAIL result" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const results: []const Result = &.{
        Result.initOwnedMessage("os", .pass, "Linux"),
        Result.initOwnedMessage("zig", .fail, "not found"),
        Result.initOwnedMessage("git", .pass, "git 2.45"),
    };
    try formatText(results, &w);
    const output = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "RESULT: FAIL") != null);
}

test "runAndFormat text mode produces output" {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    _ = try runAndFormat(std.testing.io, std.testing.allocator, .text, &w);
    const output = w.buffered();
    try std.testing.expect(output.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, output, "tickoni doctor"));
}

test "runAndFormat json mode produces output" {
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    _ = try runAndFormat(std.testing.io, std.testing.allocator, .json, &w);
    const output = w.buffered();
    try std.testing.expect(output.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, output, "{"));
}

test "formatJson contains result field" {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const results: []const Result = &.{
        Result.initOwnedMessage("os", .pass, "macOS"),
    };
    try formatJson(results, &w);
    const output = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, output, "\"result\":") != null);
}
