/// Runs integration test cases in source order and exits on the first failure.
/// Zig's default terminal runner continues through the rest of a test binary.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

var log_err_count: usize = 0;

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    @disableInstrumentation();
    if (@backingInt(level) <= @backingInt(std.log.Level.err)) log_err_count +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
    }
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    const tests = builtin.test_functions;
    var passed: usize = 0;
    var skipped: usize = 0;

    for (tests, 0..) |test_fn, i| {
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
        if (failed or log_err_count != 0 or leaks != 0) std.process.exit(1);
    }

    std.debug.print("{d} passed; {d} skipped; 0 failed.\n", .{ passed, skipped });
}
