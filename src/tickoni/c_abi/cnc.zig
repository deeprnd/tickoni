/// Narrow Zig bindings over src/tango/cnc/fd_cnc.h.
///
/// `fd_cnc_t` owns tile boot/heartbeat/halt/fail state for v2.14 process
/// mode. Zig callers bind only through Tickoni-owned `tk_*` shim symbols; the
/// shim calls the real Firedancer functions/static inline helpers.
const std = @import("std");

// ---------------------------------------------------------------------------
// Constants (from fd_cnc.h)
// ---------------------------------------------------------------------------

pub const cnc_align: usize = 128;
pub const cnc_app_align: usize = 64;
/// fd_cnc_app_laddr returns `((ulong)cnc) + 64UL` literally, not a
/// sizeof-derived offset — mirrored here as the same literal.
pub const cnc_app_offset: usize = 64;
/// u64 counter/gauge slots in every tile CNC's app region, and its size in
/// bytes (tk_cnc_app.h; topob.c creates each tile CNC with this app size).
pub const app_slot_cnt: usize = @import("audit_mod").TK_CNC_APP_SLOT_CNT;
pub const app_region_sz: usize = app_slot_cnt * 8;

pub const signal_run: u64 = 0;
pub const signal_boot: u64 = 1;
pub const signal_fail: u64 = 2;
pub const signal_halt: u64 = 3;

pub const err_success: i32 = 0;
pub const err_unsup: i32 = -1;
pub const err_inval: i32 = -2;
pub const err_again: i32 = -3;
pub const err_fail: i32 = -4;

/// Layout-only mirror of `struct fd_cnc_private` (fd_cnc.h) for offset
/// tests. Not used to allocate memory in Zig; `fd_cnc_new`/`fd_cnc_join`
/// own the real region.
pub const CncPrivate = extern struct {
    magic: u64,
    app_sz: u64,
    type: u64,
    heartbeat0: c_long,
    heartbeat: c_long,
    lock: u64,
    signal: u64,
};

pub const cnc_magic: u64 = 0xf17eda2c37c2c000;

/// Opaque handle returned by fd_cnc_join.
pub const Cnc = opaque {};

// ---------------------------------------------------------------------------
// Extern declarations — require -lfd_tango at link time
// ---------------------------------------------------------------------------

/// Every tile's CNC app slot numbers (shim/tk_cnc_app.h, through
/// translate-c): the C publisher, tile_registry.zig and any reader of another
/// tile's CNC name a slot the same way.
pub const app_slot = @import("audit_mod");

extern fn tk_cnc_align() usize;
extern fn tk_cnc_footprint(app_sz: usize) usize;
extern fn tk_cnc_new(shmem: *anyopaque, app_sz: usize, cnc_type: u64, now: i64) ?*anyopaque;
extern fn tk_cnc_join(shcnc: *anyopaque) ?*Cnc;
extern fn tk_cnc_leave(cnc: *const Cnc) ?*anyopaque;
extern fn tk_cnc_delete(shcnc: *anyopaque) ?*anyopaque;
extern fn tk_cnc_open(cnc: *Cnc) c_int;
extern fn tk_cnc_wait(cnc: *const Cnc, test_signal: u64, dt: i64, opt_now: ?*i64) u64;
extern fn tk_cnc_strerror(err: c_int) [*:0]const u8;
extern fn tk_cstr_to_cnc_signal(cstr: [*:0]const u8) u64;
extern fn tk_cnc_signal_cstr(signal: u64, buf: [*]u8) [*:0]u8;
extern fn tk_cnc_app_laddr(cnc: *Cnc) [*]u8;
extern fn tk_cnc_heartbeat_query(cnc: *const Cnc) u32;
extern fn tk_cnc_heartbeat(cnc: *Cnc, now_ns: i64) void;
extern fn tk_cnc_signal_query(cnc: *const Cnc) u64;
extern fn tk_cnc_signal(cnc: *Cnc, s: u64) void;
extern fn tk_cnc_close(cnc: *Cnc) void;
extern fn tk_cnc_liveness_fault_set(crash_after_heartbeats: u32, stuck_enabled: c_int, stuck_after_heartbeats: u32) void;

// ---------------------------------------------------------------------------
// Public Zig wrappers.
// ---------------------------------------------------------------------------

pub fn cncAlign() usize {
    return tk_cnc_align();
}

pub fn cncFootprint(app_sz: usize) usize {
    return tk_cnc_footprint(app_sz);
}

pub fn cncNew(shmem: *anyopaque, app_sz: usize, cnc_type: u64, now: i64) ?*anyopaque {
    return tk_cnc_new(shmem, app_sz, cnc_type, now);
}

pub fn cncJoin(shcnc: *anyopaque) ?*Cnc {
    return tk_cnc_join(shcnc);
}

pub fn cncLeave(cnc: *const Cnc) ?*anyopaque {
    return tk_cnc_leave(cnc);
}

pub fn cncDelete(shcnc: *anyopaque) ?*anyopaque {
    return tk_cnc_delete(shcnc);
}

pub fn cncOpen(cnc: *Cnc) c_int {
    return tk_cnc_open(cnc);
}

pub fn cncWait(cnc: *const Cnc, test_signal: u64, dt: i64, opt_now: ?*i64) u64 {
    return tk_cnc_wait(cnc, test_signal, dt, opt_now);
}

pub fn cncStrerror(err: c_int) [*:0]const u8 {
    return tk_cnc_strerror(err);
}

pub fn cstrToCncSignal(cstr: [*:0]const u8) u64 {
    return tk_cstr_to_cnc_signal(cstr);
}

pub fn cncSignalCstr(s: u64, buf: [*]u8) [*:0]u8 {
    return tk_cnc_signal_cstr(s, buf);
}

/// Mirrors the upstream cnc app-laddr helper.
pub fn appLaddr(cnc: *Cnc) [*]u8 {
    return tk_cnc_app_laddr(cnc);
}

/// Returns Tickoni's wrapping millisecond heartbeat representation. The C
/// shim keeps this fixed-width across LP64 Unix and LLP64 Windows targets.
pub fn heartbeatQuery(cnc: *const Cnc) u32 {
    return tk_cnc_heartbeat_query(cnc);
}

/// Converts monotonic nanoseconds to Tickoni's wrapping millisecond heartbeat
/// representation in the C shim before writing the platform-sized C `long`.
pub fn heartbeat(cnc: *Cnc, now_ns: i64) void {
    tk_cnc_heartbeat(cnc, now_ns);
}

/// Installs this process's stem-tile liveness faults (tango.c,
/// tk_cnc_liveness_fault_check): exit(1) at heartbeat `crash_after_heartbeats`
/// (0 = never), and block forever after `stuck_after_heartbeats` heartbeats
/// (null = never). Test builds only; the caller gates it.
pub fn setLivenessFaults(crash_after_heartbeats: u32, stuck_after_heartbeats: ?u32) void {
    tk_cnc_liveness_fault_set(crash_after_heartbeats, @intFromBool(stuck_after_heartbeats != null), stuck_after_heartbeats orelse 0);
}

/// Mirrors the upstream cnc signal-query helper.
pub fn signalQuery(cnc: *const Cnc) u64 {
    return tk_cnc_signal_query(cnc);
}

/// Mirrors the upstream cnc signal helper.
pub fn signal(cnc: *Cnc, s: u64) void {
    tk_cnc_signal(cnc, s);
}

/// Mirrors the upstream cnc close helper.
pub fn close(cnc: *Cnc) void {
    tk_cnc_close(cnc);
}

// ---------------------------------------------------------------------------
// Tests — layout only; no C linkage required
// ---------------------------------------------------------------------------

test "CncPrivate field offsets match fd_cnc_private layout" {
    const lock_offset = std.mem.alignForward(
        usize,
        24 + 2 * @sizeOf(c_long),
        @alignOf(u64),
    );
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(CncPrivate, "magic"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(CncPrivate, "app_sz"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(CncPrivate, "type"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(CncPrivate, "heartbeat0"));
    try std.testing.expectEqual(24 + @sizeOf(c_long), @offsetOf(CncPrivate, "heartbeat"));
    try std.testing.expectEqual(lock_offset, @offsetOf(CncPrivate, "lock"));
    try std.testing.expectEqual(lock_offset + @sizeOf(u64), @offsetOf(CncPrivate, "signal"));
}

test "cnc alignment and app-region offset constants match header" {
    try std.testing.expectEqual(@as(usize, 128), cnc_align);
    try std.testing.expectEqual(@as(usize, 64), cnc_app_align);
    try std.testing.expectEqual(@as(usize, 64), cnc_app_offset);
}

test "cnc signal constants match header" {
    try std.testing.expectEqual(@as(u64, 0), signal_run);
    try std.testing.expectEqual(@as(u64, 1), signal_boot);
    try std.testing.expectEqual(@as(u64, 2), signal_fail);
    try std.testing.expectEqual(@as(u64, 3), signal_halt);
}
