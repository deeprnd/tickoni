const std = @import("std");
const c_abi = @import("c_abi");

/// Tickoni process-mode tile metric-counter schema, layered on top of the
/// cnc app-defined region (c_abi.cnc.appLaddr). Each process-mode tile
/// publishes its own local produced/normalized/etc. counters here so a
/// diagnostics reader can see them across the process boundary without a
/// separate shared object per counter. Callers must ensure the cnc was
/// created with app_sz >= (idx+1)*8.
pub const app_counter_cap: usize = c_abi.cnc.app_slot_cnt;

/// Reads one u64 counter slot from the cnc's app-defined region.
pub fn appCounterRead(cnc: *c_abi.cnc.Cnc, idx: usize) u64 {
    std.debug.assert(idx < app_counter_cap);
    const base = c_abi.cnc.appLaddr(cnc);
    const cnc_u: usize = @as(usize, @intFromPtr(cnc));
    const base_u: usize = @as(usize, @intFromPtr(base));
    std.debug.print("[cnc-read] cnc_ptr={x} base={x} idx={d}\n", .{ cnc_u, base_u, idx });
    const ptr: *const volatile u64 = @ptrCast(@alignCast(base + idx * 8));
    return ptr.*;
}

/// Writes one u64 counter slot in the cnc's app-defined region.
pub fn appCounterWrite(cnc: *c_abi.cnc.Cnc, idx: usize, value: u64) void {
    std.debug.assert(idx < app_counter_cap);
    const base = c_abi.cnc.appLaddr(cnc);
    const cnc_u: usize = @as(usize, @intFromPtr(cnc));
    const base_u: usize = @as(usize, @intFromPtr(base));
    std.debug.print("[cnc-write] cnc_ptr={x} base={x} idx={d} val={d}\n", .{ cnc_u, base_u, idx, value });
    const ptr: *volatile u64 = @ptrCast(@alignCast(base + idx * 8));
    ptr.* = value;
}

test "appCounterRead/Write round-trip within a fake cnc-shaped buffer" {
    var buf: [256]u8 align(128) = std.mem.zeroes([256]u8);
    const cnc: *c_abi.cnc.Cnc = @ptrCast(&buf);
    appCounterWrite(cnc, 0, 42);
    appCounterWrite(cnc, 7, 100);
    try std.testing.expectEqual(@as(u64, 42), appCounterRead(cnc, 0));
    try std.testing.expectEqual(@as(u64, 100), appCounterRead(cnc, 7));
    try std.testing.expectEqual(@as(u64, 0), appCounterRead(cnc, 1));
}

test "the last app slot is inside the CNC app region topob creates" {
    try std.testing.expectEqual(@as(usize, 16), app_counter_cap);
    try std.testing.expectEqual(app_counter_cap * 8, c_abi.cnc.app_region_sz);
    // The app region starts cnc_app_offset bytes into the CNC.
    var buf: [c_abi.cnc.cnc_app_offset + c_abi.cnc.app_region_sz]u8 align(128) = std.mem.zeroes([c_abi.cnc.cnc_app_offset + c_abi.cnc.app_region_sz]u8);
    const cnc: *c_abi.cnc.Cnc = @ptrCast(&buf);
    appCounterWrite(cnc, app_counter_cap - 1, 9);
    try std.testing.expectEqual(@as(u64, 9), appCounterRead(cnc, app_counter_cap - 1));
}
