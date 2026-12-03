/// Runs integration test cases in source order and exits on the first failure.
/// Zig's default terminal runner continues through the rest of a test binary.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const logger = @import("logger");
const process_log = @import("integration_log");

extern fn tk_setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn tk_unsetenv(name: [*:0]const u8) c_int;
extern fn tk_log_process_id() u32;

pub const std_options: std.Options = .{ .logFn = log };

var log_err_count: usize = 0;

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    @disableInstrumentation();
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
        var buf: [4096]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "[std." ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args) catch ("[std." ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): [message too long]\n");
        logger.get().appendFileLine(line);
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    logger.init();
    const tests = builtin.test_functions;
    var passed: usize = 0;
    var skipped: usize = 0;

    for (tests, 0..) |test_fn, i| {
        var id_buf: [process_log.max_id_len]u8 = undefined;
        const id = process_log.testId(&id_buf, test_fn.name, i) catch @panic("invalid integration test name");
        var id_z: [process_log.max_id_len + 1:0]u8 = undefined;
        @memcpy(id_z[0..id.len], id);
        id_z[id.len] = 0;
        if (tk_setenv(process_log.env_name, id_z[0..id.len :0], 1) != 0) @panic("failed to set integration test ID");
        var path_buf: [process_log.path_cap]u8 = undefined;
        const path = process_log.path(&path_buf, id, .@"test", tk_log_process_id()) catch @panic("invalid integration log path");
        logger.get().attachFile(path) catch @panic("failed to open integration test log");
        testing.allocator_instance = .init(std.heap.page_allocator, .{
            .canary = 0xc3a701ba,
            .check_write_after_free = true,
        });
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        testing.environ = init.environ;
        testing.log_level = .warn;
        log_err_count = 0;

        std.debug.print("{d}/{d} {s}...", .{ i + 1, tests.len, test_fn.name });
        var failed = false;
        if (test_fn.func()) |_| {
            passed += 1;
            std.debug.print("OK\n", .{});
        } else |err| switch (err) {
            error.SkipZigTest => {
                skipped += 1;
                std.debug.print("SKIP\n", .{});
            },
            else => {
                failed = true;
                std.debug.print("FAIL ({t})\n", .{err});
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }

        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();
        if (log_err_count != 0) std.debug.print("{d} errors were logged.\n", .{log_err_count});
        if (leaks != 0) std.debug.print("{d} tests leaked memory.\n", .{leaks});
        logger.get().detachFile();
        if (tk_unsetenv(process_log.env_name) != 0) @panic("failed to clear integration test ID");
        if (failed or log_err_count != 0 or leaks != 0) {
            std.debug.print("log prefix: " ++ process_log.directory ++ "/{s}-\n", .{id});
            std.process.exit(1);
        }
    }

    std.debug.print("{d} passed; {d} skipped; 0 failed.\n", .{ passed, skipped });
}
