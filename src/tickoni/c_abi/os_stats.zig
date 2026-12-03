/// Tests of the per-process OS statistics probe (shim/tk_os_stats.h) that the
/// tkdiag tile uses to publish per-tile CPU, fault, context-switch and memory
/// metrics, the way Firedancer's diag tile reads /proc/<pid>/task/<tid>/stat
/// (plans/v2.NN-sXX-tkdiag-fd-stem-migration.md, Future Work 3).
///
/// The tests below state the contract every implementation (Linux, macOS,
/// Windows) keeps, and run against this very process on each OS with no OS
/// guard. Fields an OS does not report stay 0 (tk_os_stats.h), so the tests
/// assert only what all three report.
const std = @import("std");

const Stats = extern struct {
    user_nanos: u64,
    system_nanos: u64,
    wait_nanos: u64,
    minor_faults: u64,
    major_faults: u64,
    voluntary_switches: u64,
    involuntary_switches: u64,
    resident_bytes: u64,
    last_cpu: u64,
    lifetime_nanos: u64,
};

const Probe = extern struct {
    stat_fd: c_int,
    sched_fd: c_int,
    pid: u64,
    tid: u64,
    os_handle: u64,
};

const probe_ok: c_int = 0;
const probe_gone: c_int = 1;

extern fn tk_os_probe_open(probe: *Probe, pid: u64, tid: u64) c_int;
extern fn tk_os_probe_read(probe: *Probe, out: *Stats) c_int;
extern fn tk_os_probe_close(probe: *Probe) void;
extern fn tk_os_self_ids(pid: *u64, tid: *u64) void;
extern fn tk_os_stats_size() u64;
extern fn tk_sleep_nanos(ns: u64) void;

pub const CpuReadError = error{ ProcessGone, ProbeFailed };

/// CPU time (user plus system) the process `pid` has used since it started,
/// read through the same portable probe tkdiag uses. A tile process runs its
/// loop on its main thread, whose Linux tid is the pid.
pub fn processCpuNanos(pid: u64) CpuReadError!u64 {
    var probe: Probe = undefined;
    switch (tk_os_probe_open(&probe, pid, pid)) {
        probe_ok => {},
        probe_gone => return error.ProcessGone,
        else => return error.ProbeFailed,
    }
    defer tk_os_probe_close(&probe);
    var stats: Stats = undefined;
    switch (tk_os_probe_read(&probe, &stats)) {
        probe_ok => {},
        probe_gone => return error.ProcessGone,
        else => return error.ProbeFailed,
    }
    return stats.user_nanos + stats.system_nanos;
}

extern fn tk_sandbox_getpid() c_int;

// The extern structs above restate the C layout only so the tests can read
// fields; a size check against the C definition keeps them from drifting.
test "os stats — the C struct layout matches the one used here" {
    try std.testing.expectEqual(@as(u64, @sizeOf(Stats)), tk_os_stats_size());
}

fn openSelf(probe: *Probe) !void {
    var pid: u64 = 0;
    var tid: u64 = 0;
    tk_os_self_ids(&pid, &tid);
    try std.testing.expectEqual(probe_ok, tk_os_probe_open(probe, pid, tid));
}

test "os stats — probing this process yields live, monotonic numbers" {
    var probe: Probe = undefined;
    try openSelf(&probe);
    defer tk_os_probe_close(&probe);

    var first: Stats = undefined;
    try std.testing.expectEqual(probe_ok, tk_os_probe_read(&probe, &first));
    try std.testing.expect(first.resident_bytes > 0);

    // Burn enough CPU to register on the OS accounting timescale, then fault
    // in real pages, then read again.
    var sink: u64 = 0;
    var i: u64 = 0;
    while (i < 500_000_000) : (i += 1) sink +%= i *% 2654435761;
    std.mem.doNotOptimizeAway(sink);
    const page = try std.testing.allocator.alloc(u8, 64 * 1024 * 1024);
    defer std.testing.allocator.free(page);
    @memset(page, 1);
    tk_sleep_nanos(50 * 1_000_000);

    var second: Stats = undefined;
    try std.testing.expectEqual(probe_ok, tk_os_probe_read(&probe, &second));
    try std.testing.expect(second.user_nanos + second.system_nanos > 0);
    try std.testing.expect(second.user_nanos + second.system_nanos >= first.user_nanos + first.system_nanos);
    try std.testing.expect(second.minor_faults >= first.minor_faults);
    try std.testing.expect(second.lifetime_nanos > 0);
    try std.testing.expect(second.lifetime_nanos >= first.lifetime_nanos);
}

test "os stats — a process that does not exist is reported gone, not an error" {
    var probe: Probe = undefined;
    // Above Linux's pid_max (at most 2^22), macOS's PID_MAX and any Windows
    // process id in use, so this process cannot exist.
    try std.testing.expectEqual(probe_gone, tk_os_probe_open(&probe, 0x7fff_fff0, 0x7fff_fff0));
}

test "os stats — closing twice is harmless" {
    var probe: Probe = undefined;
    try openSelf(&probe);
    tk_os_probe_close(&probe);
    tk_os_probe_close(&probe);
}

test "os stats — a process finds its own ids" {
    var pid: u64 = 0;
    var tid: u64 = 0;
    tk_os_self_ids(&pid, &tid);
    try std.testing.expectEqual(@as(u64, @intCast(tk_sandbox_getpid())), pid);
    try std.testing.expect(tid != 0);
    var pid2: u64 = 0;
    var tid2: u64 = 0;
    tk_os_self_ids(&pid2, &tid2);
    try std.testing.expectEqual(pid, pid2);
    try std.testing.expectEqual(tid, tid2);
}
