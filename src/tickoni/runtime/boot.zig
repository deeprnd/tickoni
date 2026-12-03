/// fd_util substrate boot policy for Tickoni process-mode entrypoints, layered
/// on the raw c_abi.boot.boot/halt bridge.
///
/// fd_boot takes argc/argv by reference and expects Unix argv shape (a
/// NULL-terminated array with argv[0] as a program name); Tickoni's process
/// entrypoints do not need real command-line flags beyond --shmem-path, so
/// bootWithSyntheticArgv supplies a minimal well-formed argv instead of
/// plumbing the real one through. Confirmed against the actual fd_boot call
/// chain in a throwaway spike (fd_env_strip_cmdline_ulong dereferences argv
/// unconditionally; argc==0 with an undefined argv crashes). The path is
/// passed as a --shmem-path argv flag rather than the FD_SHMEM_PATH
/// environment variable because both the supervisor and its self-exec'd
/// tile children each boot their own process-local fd_shmem subsystem, and
/// only the supervisor's own process env is under its direct control here.
///
/// The argv backing buffers are stack-local, not process-global: fd_boot's
/// private-boot helpers (fd_log/fd_shmem/fd_tile) copy out the values they
/// care about during this synchronous call and do not retain the argv or
/// string memory afterward, so nothing needs to outlive the call.
const std = @import("std");
const c_abi = @import("c_abi");
const logger = @import("logger");
const test_build = @import("test_build.zig");
const integration_log = @import("integration_log");

pub const shmem_path_cap: usize = 256;

const ProgNameBuf = @TypeOf("tickoni-tile".*);
const FlagNameBuf = @TypeOf("--shmem-path".*);
const LogPathBuf = @TypeOf("--log-path".*);

/// Fills `argv_buf` with a synthetic argv:
///
///   tickoni-tile --shmem-path <path> --log-path <log_path>
///
/// Always passes an explicit path so fd_log does not create files in /tmp.
/// Returns argc.
///
/// Pure and testable: never calls c_abi.boot.boot().
fn buildArgv(
    shmem_path: ?[]const u8,
    log_path: []const u8,
    prog_name_buf: *ProgNameBuf,
    flag_name_buf: *FlagNameBuf,
    shmem_path_buf: *[shmem_path_cap]u8,
    log_path_buf: *[shmem_path_cap]u8,
    argv_buf: *[6]?[*:0]u8,
) error{ShmemPathTooLong}!c_int {
    prog_name_buf.* = "tickoni-tile".*;
    argv_buf[0] = prog_name_buf;
    argv_buf[1] = null;
    argv_buf[2] = null;
    argv_buf[3] = null;
    argv_buf[4] = null;
    argv_buf[5] = null;

    const path = shmem_path orelse return error.ShmemPathTooLong;
    if (path.len >= shmem_path_buf.len) return error.ShmemPathTooLong;
    @memcpy(shmem_path_buf[0..path.len], path);
    shmem_path_buf[path.len] = 0;
    const path_z: [:0]u8 = shmem_path_buf[0..path.len :0];

    flag_name_buf.* = "--shmem-path".*;
    argv_buf[1] = flag_name_buf;
    argv_buf[2] = path_z.ptr;

    if (log_path.len >= log_path_buf.len) return error.ShmemPathTooLong;
    @memcpy(log_path_buf[0..log_path.len], log_path);
    log_path_buf[log_path.len] = 0;
    const log_path_z: [:0]u8 = log_path_buf[0..log_path.len :0];

    const log_flag_buf: LogPathBuf = "--log-path".*;
    argv_buf[3] = @ptrCast(@alignCast(@constCast(&log_flag_buf)));
    argv_buf[4] = log_path_z.ptr;
    argv_buf[5] = null;
    return 5;
}

/// Test/debug processes without a caller-owned log path get a unique file.
fn effectiveLogPath(buf: *[shmem_path_cap]u8, requested: []const u8, debug: bool, test_mode: bool, pid: c_int, test_id: ?[]const u8) ![]const u8 {
    if (test_mode and test_id != null) {
        try integration_log.validateId(test_id.?);
        if (requested.len == 0) return integration_log.path(buf, test_id.?, .@"test", @intCast(pid));
    }
    if (requested.len != 0 or !debug or !test_mode) return requested;
    return std.fmt.bufPrint(buf, "build/logs/tickoni-{d}.log", .{pid});
}

/// Lightweight boot: version + log + shmem only. Used by the supervisor
/// which will spawn tile processes rather than running tile threads
/// in-process. Returns void — never errors.
pub fn bootLite(
    shmem_path: ?[]const u8,
    log_path: []const u8,
) !void {
    var test_id_buf: [integration_log.max_id_len]u8 = undefined;
    const test_id = if (test_build.enabled) try integration_log.inheritedId(&test_id_buf) else null;
    var debug_log_path_buf: [shmem_path_cap]u8 = undefined;
    const path = try effectiveLogPath(&debug_log_path_buf, log_path, logger.isDebugConfigured(), test_build.enabled, c_abi.sandbox.getpid(), test_id);
    if (test_id != null) try logger.get().attachFile(path);
    const log = logger.get();
    log.enter("boot", "bootLite");
    defer log.exit("boot", "bootLite");
    var prog_name_buf: ProgNameBuf = undefined;
    var flag_name_buf: FlagNameBuf = undefined;
    var shmem_path_buf: [shmem_path_cap]u8 = undefined;
    var log_path_buf: [shmem_path_cap]u8 = undefined;
    var argv_buf: [6]?[*:0]u8 = .{ null, null, null, null, null, null };

    var argc = try buildArgv(shmem_path, path, &prog_name_buf, &flag_name_buf, &shmem_path_buf, &log_path_buf, &argv_buf);
    var argv: [*][*:0]u8 = @ptrCast(&argv_buf);
    c_abi.boot.bootLite(&argc, &argv);
}

/// Boots fd_util's substrate with a synthetic argv (see buildArgv):
///
///   tickoni-tile --shmem-path <path> --log-path <log_path>
///
/// An empty path disables log files normally. In debug mode it writes a
/// unique file under build/logs. Must be paired with
/// c_abi.boot.halt(). Not thread-safe to call concurrently with itself;
/// call once per process at startup.
pub fn bootWithSyntheticArgv(
    shmem_path: ?[]const u8,
    log_path: []const u8,
) !void {
    var test_id_buf: [integration_log.max_id_len]u8 = undefined;
    const test_id = if (test_build.enabled) try integration_log.inheritedId(&test_id_buf) else null;
    var debug_log_path_buf: [shmem_path_cap]u8 = undefined;
    const path = try effectiveLogPath(&debug_log_path_buf, log_path, logger.isDebugConfigured(), test_build.enabled, c_abi.sandbox.getpid(), test_id);
    if (test_id != null) try logger.get().attachFile(path);
    const log = logger.get();
    log.enter("boot", "bootWithSyntheticArgv");
    defer log.exit("boot", "bootWithSyntheticArgv");
    var prog_name_buf: ProgNameBuf = undefined;
    var flag_name_buf: FlagNameBuf = undefined;
    var shmem_path_buf: [shmem_path_cap]u8 = undefined;
    var log_path_buf: [shmem_path_cap]u8 = undefined;
    var argv_buf: [6]?[*:0]u8 = .{ null, null, null, null, null, null };

    var argc = try buildArgv(shmem_path, path, &prog_name_buf, &flag_name_buf, &shmem_path_buf, &log_path_buf, &argv_buf);
    var argv: [*][*:0]u8 = @ptrCast(&argv_buf);
    c_abi.boot.boot(&argc, &argv);
}

// ---------------------------------------------------------------------------
// Tests — buildArgv's synthetic argv shape only; fd_boot is not called (it
// has real side effects: log file creation, shmem subsystem init) and must
// not run in the offline unit lane.
// ---------------------------------------------------------------------------

test "buildArgv with shmem path produces a 5-element argv" {
    var prog_name_buf: ProgNameBuf = undefined;
    var flag_name_buf: FlagNameBuf = undefined;
    var shmem_path_buf: [shmem_path_cap]u8 = undefined;
    var log_path_buf: [shmem_path_cap]u8 = undefined;
    var argv_buf: [6]?[*:0]u8 = .{ null, null, null, null, null, null };

    const path = "/tmp/tickoni-run";
    const argc = try buildArgv(path, "", &prog_name_buf, &flag_name_buf, &shmem_path_buf, &log_path_buf, &argv_buf);
    try std.testing.expectEqual(@as(c_int, 5), argc);
    try std.testing.expectEqualStrings("tickoni-tile", &prog_name_buf);
    try std.testing.expectEqualStrings("--shmem-path", &flag_name_buf);
    const path_z: [:0]u8 = shmem_path_buf[0..path.len :0];
    try std.testing.expectEqualStrings(path, path_z);
    try std.testing.expectEqualStrings("", &log_path_buf);
    try std.testing.expect(argv_buf[5] == null);
}

test "buildArgv rejects an over-long shmem path" {
    var prog_name_buf: ProgNameBuf = undefined;
    var flag_name_buf: FlagNameBuf = undefined;
    var shmem_path_buf: [shmem_path_cap]u8 = undefined;
    var log_path_buf: [shmem_path_cap]u8 = undefined;
    var argv_buf: [6]?[*:0]u8 = .{ null, null, null, null, null, null };

    var too_long: [shmem_path_cap + 1]u8 = undefined;
    for (&too_long) |*c| c.* = 'a';
    try std.testing.expectError(error.ShmemPathTooLong, buildArgv(&too_long, "", &prog_name_buf, &flag_name_buf, &shmem_path_buf, &log_path_buf, &argv_buf));
}

test "debug boot log path is unique per process" {
    var buf: [shmem_path_cap]u8 = undefined;
    try std.testing.expectEqualStrings("", try effectiveLogPath(&buf, "", false, true, 42, null));
    try std.testing.expectEqualStrings("", try effectiveLogPath(&buf, "", true, false, 42, null));
    try std.testing.expectEqualStrings("run/logs/supervisor.log", try effectiveLogPath(&buf, "run/logs/supervisor.log", true, true, 42, null));
    try std.testing.expectEqualStrings("build/logs/tickoni-42.log", try effectiveLogPath(&buf, "", true, true, 42, null));
    try std.testing.expectEqualStrings("build/logs/case-test-42.log", try effectiveLogPath(&buf, "", false, true, 42, "case"));
    try std.testing.expectEqualStrings("explicit.log", try effectiveLogPath(&buf, "explicit.log", true, true, 42, "case"));
    try std.testing.expectError(error.InvalidTestId, effectiveLogPath(&buf, "explicit.log", true, true, 42, "bad/id"));
}
