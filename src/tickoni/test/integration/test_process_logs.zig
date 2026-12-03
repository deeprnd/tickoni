/// Two cases in one executable prove that the runner PID does not mix logs.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const logger = @import("logger");

var first_id: [rt.integration_log.max_id_len]u8 = undefined;
var first_id_len: usize = 0;

fn currentPath(buf: *[rt.integration_log.path_cap]u8) ![]const u8 {
    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const id = (try rt.integration_log.inheritedId(&test_id_buf)) orelse return error.MissingTestId;
    return rt.integration_log.path(buf, id, .@"test", c_abi.os.logProcessId());
}

test "process logs case one writes structured messages" {
    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const id = (try rt.integration_log.inheritedId(&test_id_buf)) orelse return error.MissingTestId;
    @memcpy(first_id[0..id.len], id);
    first_id_len = id.len;
    logger.get().info("process_logs", "case_one", "case-one-zig-marker");
    std.log.warn("case-one-std-marker", .{});
    try rt.boot.bootLite("build", "");
    c_abi.boot.halt();
    try rt.boot.bootLite("build", "");
    c_abi.boot.halt();

    var path_buf: [rt.integration_log.path_cap]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try currentPath(&path_buf), std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "case-one-zig-marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "case-one-std-marker") != null);
    try std.testing.expect(std.mem.count(u8, bytes, "fd_log: --log-path") >= 2);
}

test "process logs case two has the same PID and a separate file" {
    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const id = (try rt.integration_log.inheritedId(&test_id_buf)) orelse return error.MissingTestId;
    try std.testing.expect(!std.mem.eql(u8, id, first_id[0..first_id_len]));
    logger.get().info("process_logs", "case_two", "case-two-zig-marker");
    try rt.boot.bootLite("build", "");
    c_abi.boot.halt();

    var first_path_buf: [rt.integration_log.path_cap]u8 = undefined;
    const first_path = try rt.integration_log.path(&first_path_buf, first_id[0..first_id_len], .@"test", c_abi.os.logProcessId());
    var second_path_buf: [rt.integration_log.path_cap]u8 = undefined;
    const second_path = try currentPath(&second_path_buf);
    const first = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, first_path, std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(first);
    const second = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, second_path, std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(second);
    try std.testing.expect(std.mem.indexOf(u8, first, "case-two-zig-marker") == null);
    try std.testing.expect(std.mem.indexOf(u8, second, "case-one-zig-marker") == null);
    try std.testing.expect(std.mem.indexOf(u8, second, "case-two-zig-marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, second, "fd_log: --log-path") != null);

    var saved_id: [rt.integration_log.max_id_len + 1]u8 = undefined;
    @memcpy(saved_id[0..id.len], id);
    saved_id[id.len] = 0;
    defer _ = c_abi.os.setEnv(rt.integration_log.env_name.ptr, &saved_id, 1);
    try std.testing.expectEqual(@as(c_int, 0), c_abi.os.setEnv(rt.integration_log.env_name.ptr, "bad/id", 1));
    try std.testing.expectError(error.InvalidTestId, rt.integration_log.inheritedId(&test_id_buf));
    const too_long: [rt.integration_log.max_id_len + 2]u8 = @splat('x');
    var long_z = too_long;
    long_z[long_z.len - 1] = 0;
    try std.testing.expectEqual(@as(c_int, 0), c_abi.os.setEnv(rt.integration_log.env_name.ptr, &long_z, 1));
    try std.testing.expectError(error.InvalidTestId, rt.integration_log.inheritedId(&test_id_buf));
}
