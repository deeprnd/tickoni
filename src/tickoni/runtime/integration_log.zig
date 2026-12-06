/// Test-only process log names. The filename token is bounded independently
/// of the test name so every path fits boot.zig's synthetic argv buffer.
const std = @import("std");
extern fn tk_getenv_len(name: [*:0]const u8) c_long;
extern fn tk_getenv(name: [*:0]const u8) ?[*:0]const u8;

pub const env_name: [:0]const u8 = "TK_INTEGRATION_TEST_ID";
pub const directory = "build/logs";
pub const max_id_len = 80;
pub const path_cap = 256;

pub const Role = union(enum) {
    @"test",
    supervisor,
    wksp_probe,
    tile: struct { id: []const u8, kind_id: u32 },
};

pub fn validateId(id: []const u8) error{InvalidTestId}!void {
    if (id.len == 0 or id.len > max_id_len or std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.InvalidTestId;
    for (id) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-')) return error.InvalidTestId;
    }
}

/// A readable prefix, case index, and stable hash of the full test name.
pub fn testId(buf: *[max_id_len]u8, name: []const u8, index: usize) ![]const u8 {
    var prefix: [40]u8 = undefined;
    var n: usize = 0;
    for (name) |ch| {
        if (n == prefix.len) break;
        const lower = std.ascii.toLower(ch);
        prefix[n] = if ((lower >= 'a' and lower <= 'z') or (lower >= '0' and lower <= '9') or lower == '.' or lower == '_' or lower == '-') lower else '-';
        n += 1;
    }
    if (n == 0) {
        prefix[0] = 't';
        n = 1;
    }
    const id = try std.fmt.bufPrint(buf, "{s}-{d}-{x:0>16}", .{ prefix[0..n], index, std.hash.Wyhash.hash(0, name) });
    try validateId(id);
    return id;
}

pub fn path(buf: *[path_cap]u8, id: []const u8, role: Role, pid: u32) ![]const u8 {
    try validateId(id);
    const result = switch (role) {
        .@"test" => try std.fmt.bufPrint(buf, directory ++ "/{s}-test-{d}.log", .{ id, pid }),
        .supervisor => try std.fmt.bufPrint(buf, directory ++ "/{s}-supervisor-{d}.log", .{ id, pid }),
        .wksp_probe => try std.fmt.bufPrint(buf, directory ++ "/{s}-wksp-probe-{d}.log", .{ id, pid }),
        .tile => |tile| blk: {
            try validateId(tile.id);
            break :blk try std.fmt.bufPrint(buf, directory ++ "/{s}-{s}-{d}-{d}.log", .{ id, tile.id, tile.kind_id, pid });
        },
    };
    if (result.len >= path_cap) return error.NoSpaceLeft;
    return result;
}

/// Null means this is not an integration case. An inherited malformed value
/// is an error, never a request to fall back to PID-only logging.
pub fn inheritedId(buf: *[max_id_len]u8) !?[]const u8 {
    const len = tk_getenv_len(env_name);
    if (len < 0) return null;
    if (len == 0 or len > max_id_len) return error.InvalidTestId;
    const raw = tk_getenv(env_name) orelse return error.InvalidTestId;
    const id = std.mem.span(raw);
    try validateId(id);
    @memcpy(buf[0..id.len], id);
    return buf[0..id.len];
}

test "test IDs are bounded, stable, and distinct for duplicate names" {
    var a: [max_id_len]u8 = undefined;
    var b: [max_id_len]u8 = undefined;
    var c: [max_id_len]u8 = undefined;
    const first = try testId(&a, "A test/with spaces", 0);
    try std.testing.expectEqualStrings(first, try testId(&b, "A test/with spaces", 0));
    try std.testing.expect(!std.mem.eql(u8, first, try testId(&c, "A test/with spaces", 1)));
    try std.testing.expect(std.mem.startsWith(u8, first, "a-test-with-spaces-0-"));
    const long: [500]u8 = @splat('z');
    try std.testing.expect((try testId(&a, &long, 12)).len <= max_id_len);
    var changed = long;
    changed[changed.len - 1] = 'y';
    const long_first = try testId(&a, &long, 12);
    const long_second = try testId(&b, &changed, 12);
    try std.testing.expect(!std.mem.eql(u8, long_first, long_second));
    try std.testing.expectEqual(@as(usize, 16), long_first[std.mem.lastIndexOfScalar(u8, long_first, '-').? + 1 ..].len);
}

test "paths validate inherited IDs and format tile kind" {
    var buf: [path_cap]u8 = undefined;
    try std.testing.expectEqualStrings("build/logs/case-tkings-2-42.log", try path(&buf, "case", .{ .tile = .{ .id = "tkings", .kind_id = 2 } }, 42));
    try std.testing.expectError(error.InvalidTestId, path(&buf, "../case", .@"test", 42));
    try std.testing.expectError(error.InvalidTestId, path(&buf, "CASE", .@"test", 42));
    const oversized: [max_id_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidTestId, path(&buf, &oversized, .@"test", 42));
    const longest: [max_id_len]u8 = @splat('a');
    const name = try path(&buf, &longest, .{ .tile = .{ .id = &longest, .kind_id = std.math.maxInt(u32) } }, std.math.maxInt(u32));
    try std.testing.expect(name.len < path_cap);
}
