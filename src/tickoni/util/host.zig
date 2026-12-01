/// The host a Tickoni binary runs on, for `tickoni --version`,
/// `tickoni doctor` and provenance: its OS, architecture and C compiler.
///
/// Retail Tickoni runs the same runtime contract on every supported platform
/// (doc/knowledge/platform-tiers.md), so there is no capability tier to
/// report: only the host itself.
const std = @import("std");
const builtin = @import("builtin");

/// Return the detected OS name string for display.
pub fn detectOsString() []const u8 {
    return switch (builtin.target.os.tag) {
        .macos => "MacOS",
        .windows => "Windows",
        .linux => "Linux",
        else => "Unknown",
    };
}

/// Return the detected architecture string for display.
pub fn detectArchString() []const u8 {
    return switch (builtin.target.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "ARM64",
        .arm => "ARM",
        else => @tagName(builtin.target.cpu.arch),
    };
}

/// Return the compiler version string via __VERSION__ (from compiler_version.c).
extern "c" fn tickoni_compiler_version() [*:0]const u8;

pub fn detectCompilerVersion() []const u8 {
    const raw = tickoni_compiler_version();
    return if (raw[0] == 0) "unknown" else std.mem.sliceTo(raw, 0);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "detectOsString is a recognized OS name" {
    const os = detectOsString();
    const known = [_][]const u8{ "Linux", "MacOS", "Windows", "Unknown" };
    var found = false;
    for (known) |k| {
        if (std.mem.eql(u8, os, k)) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);
}

test "detectOsString starts with uppercase letter" {
    const os = detectOsString();
    try std.testing.expect(os.len > 0);
    try std.testing.expect(std.ascii.isUpper(os[0]));
}

test "detectArchString is non-empty" {
    const arch = detectArchString();
    try std.testing.expect(arch.len > 0);
}

test "the host line names OS, architecture and compiler" {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s} {s} ({s})\n", .{
        detectOsString(),
        detectArchString(),
        detectCompilerVersion(),
    }) catch unreachable;
    try std.testing.expect(std.mem.startsWith(u8, line, detectOsString()));
    try std.testing.expect(std.mem.endsWith(u8, line, ")\n"));
}

test "detectCompilerVersion returns non-empty string" {
    const cv = detectCompilerVersion();
    try std.testing.expect(cv.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, cv, " ") != null or cv.len < 30);
}
