/// tk-wksp-probe: second-process helper for test_process_wksp_exclusive_create.zig.
///
/// A named workspace must be created exclusively across processes: creating a
/// name another process already holds fails, on every OS. The process that
/// holds the name is the test; this program is the other process. It boots
/// shared memory on the given path, tries to create the workspace once, and
/// reports the outcome through its exit code:
///
///   tk-wksp-probe <shmem-path> <workspace-name>
///
/// A workspace the probe did create is deleted again before it exits, so a
/// run leaves no name behind. Test-only: built under -Dtest and never part of
/// the product.
const std = @import("std");
const logger = @import("logger");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const codes = @import("wksp_probe_codes.zig");

pub fn main(init: std.process.Init) !void {
    var it = try std.process.Args.iterateAllocator(init.minimal.args, init.gpa);
    defer it.deinit();
    _ = it.next(); // program name
    const shmem_path = it.next() orelse std.process.exit(codes.usage);
    const name = it.next() orelse std.process.exit(codes.usage);
    if (it.next() != null) std.process.exit(codes.usage);

    logger.init();
    var log_path_buf: [rt.integration_log.path_cap]u8 = undefined;
    var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
    const log_path = if (try rt.integration_log.inheritedId(&test_id_buf)) |id|
        try rt.integration_log.path(&log_path_buf, id, .wksp_probe, @intCast(c_abi.sandbox.getpid()))
    else
        "";
    if (log_path.len != 0) try logger.get().attachFile(log_path);
    rt.boot.bootLite(shmem_path, log_path) catch std.process.exit(codes.usage);
    logger.get().info("wksp_probe", "main", "workspace probe booted");
    var pid_buf: [16]u8 = undefined;
    const pid_line = try std.fmt.bufPrint(&pid_buf, "{d}\n", .{c_abi.os.logProcessId()});
    if (c_abi.os.writeFd(1, pid_line) != pid_line.len) std.process.exit(codes.usage);

    const name_z = try init.gpa.dupeSentinel(u8, name, 0);
    defer init.gpa.free(name_z);
    const page_cnt = [_]usize{codes.page_cnt};
    const cpu_idx = [_]usize{0};
    const rc = c_abi.wksp.wkspNewNamed(name_z, c_abi.wksp.shmem_normal_page_sz, 1, &page_cnt, &cpu_idx, 0o600, 1, 0);
    var code: u8 = codes.refused;
    if (rc == c_abi.wksp.wksp_success) {
        _ = c_abi.wksp.wkspDeleteNamed(name_z);
        code = codes.created;
    }
    c_abi.boot.halt();
    std.process.exit(code);
}
