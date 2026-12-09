/// Zig side of the idle park/wake primitive (shim/tk_wake.h; plan
/// doc/execution/plans/stem-idle-park-wake.md, Task 6).
///
/// Stem tiles park and ring from C (stem_helpers.h). Two producers live
/// outside the tile graph and ring from Zig: the supervisor, which wakes every
/// tile after setting HALT, and `link.Producer`, which wakes every consumer of
/// a link it publishes into. Both follow the producer side of the handshake:
/// publish (or HALT), one `fence`, then `ring` each consumer. `ring` touches
/// nothing unless that consumer is parked.
///
/// The join helpers are in shim/topob.c, the one place the Windows event name
/// of a wake object is formed; the kernel wait and wake are shim/tk_wake_*.c.
const std = @import("std");
const topob = @import("topob.zig");
const wksp_mod = @import("wksp.zig");

/// Mirror of tk_wake_t: one per tile in the app workspace. The counters are
/// the tile's park/wake health evidence (park_cnt, rung_cnt, timeout_cnt);
/// seq and sleeping are the handshake words and are only read here.
pub const Wake = extern struct {
    seq: u32,
    sleeping: u32,
    _pad: [120]u8,
    park_cnt: u64,
    rung_cnt: u64,
    timeout_cnt: u64,
};

comptime {
    // tk_wake.h: seq and sleeping share the first 128-byte line, the
    // counters start the second.
    if (@offsetOf(Wake, "sleeping") != 4) @compileError("tk_wake_t.sleeping moved");
    if (@offsetOf(Wake, "park_cnt") != 128) @compileError("tk_wake_t.park_cnt moved");
    if (@sizeOf(Wake) != 152) @compileError("tk_wake_t size changed");
}

/// Mirror of tk_wake_join_t: this process's join of one wake object (on
/// Windows it owns the named event handle, so `leave` it when done).
pub const Join = extern struct {
    wake: ?*Wake = null,
    event: ?*anyopaque = null,
};

extern fn tk_wake_join_gaddr(j: *Join, wksp: *wksp_mod.Wksp, gaddr: usize) c_int;
extern fn tk_topo_wake_join(j: *Join, topo: *const topob.Topo, tile_id: usize) c_int;
extern fn tk_wake_ring(j: *Join) void;
extern fn tk_wake_fence() void;
extern fn tk_wake_leave(j: *Join) void;
extern fn tk_stem_park_timeout_set(timeout_ns: c_long) void;

pub const JoinError = error{WakeJoinFailed};

/// Joins the wake object at `gaddr` in the joined workspace `wksp`.
pub fn joinGaddr(wksp: *wksp_mod.Wksp, gaddr: usize) JoinError!Join {
    var j: Join = .{};
    if (tk_wake_join_gaddr(&j, wksp, gaddr) != 0) return error.WakeJoinFailed;
    return j;
}

/// Joins the wake object of Firedancer tile `tile_id`, in this process's join
/// of the topology's workspaces.
pub fn joinTile(topo: *const topob.Topo, tile_id: usize) JoinError!Join {
    var j: Join = .{};
    if (tk_topo_wake_join(&j, topo, tile_id) != 0) return error.WakeJoinFailed;
    return j;
}

/// The full fence between a producer's publish (or HALT) and its rings.
pub fn fence() void {
    tk_wake_fence();
}

/// Wakes the owner of `j` if it is parked; a no-op otherwise.
pub fn ring(j: *Join) void {
    tk_wake_ring(j);
}

/// Releases the join (closes the Windows event handle). Idempotent.
pub fn leave(j: *Join) void {
    tk_wake_leave(j);
}

/// Installs this process's stem idle park timeout (tango.c): `timeout_ns`
/// instead of the default 10 ms, 0 for the default. Test builds only; the
/// caller gates it.
pub fn setParkTimeout(timeout_ns: u64) void {
    tk_stem_park_timeout_set(@intCast(@min(timeout_ns, std.math.maxInt(c_long))));
}
