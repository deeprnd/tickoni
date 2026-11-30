//! Post-initialization allocation guard for tile children (SEC-20).
//!
//! Test builds on Linux (glibc) only. The C half,
//! src/tickoni/test/alloc_guard/tk_alloc_guard.c, is linked into
//! tickoni-supervisor only when -Dtest=true and replaces the libc heap and
//! page-mapping entry points; this file adds the Zig half and arms both at
//! the init/run boundary through tile_run.c's hooks. Any allocation,
//! reallocation or free between the end of tile initialization and the end
//! of the run loop aborts the tile. Callers gate every use on
//! `rt.test_build.enabled and supported`, so production builds never
//! reference the C symbols.
const std = @import("std");
const builtin = @import("builtin");
const rt = @import("runtime");

const SelfTest = rt.launch_spec.AllocGuardSelfTest;

/// The guard exists only where its C half is linked.
pub const supported = builtin.os.tag == .linux and builtin.abi.isGnu();

extern fn tk_alloc_guard_arm() void;
extern fn tk_alloc_guard_disarm() void;
extern fn tk_alloc_guard_check(what: [*:0]const u8) void;
extern fn tk_tile_run_set_alloc_hooks(
    arm: *const fn () callconv(.c) void,
    disarm: *const fn () callconv(.c) void,
) void;

/// Forwards to `child`, aborting first if the guard is armed. Catches Zig
/// allocations that an allocator serves from pages it already mapped, which
/// never reach the C guard's `mmap`.
const GuardedAllocator = struct {
    child: std.mem.Allocator,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(self: *GuardedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        tk_alloc_guard_check("zig alloc");
        const self: *GuardedAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        tk_alloc_guard_check("zig resize");
        const self: *GuardedAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        tk_alloc_guard_check("zig remap");
        const self: *GuardedAllocator = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        tk_alloc_guard_check("zig free");
        const self: *GuardedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

// Process-global: one tile runs per process.
var guarded: GuardedAllocator = undefined;
var self_test: SelfTest = .off;
var self_test_sink: ?*anyopaque = null;

/// Returns `child` wrapped by the guard. Call once, before the tile's
/// allocator is handed to anything.
pub fn wrap(child: std.mem.Allocator) std.mem.Allocator {
    guarded = .{ .child = child };
    return guarded.allocator();
}

/// Registers the arm/disarm hooks with tile_run.c. `mode` other than `off`
/// makes the tile commit that one violation right after arming.
pub fn install(mode: SelfTest) void {
    self_test = mode;
    tk_tile_run_set_alloc_hooks(&arm, &disarm);
}

fn arm() callconv(.c) void {
    tk_alloc_guard_arm();
    // Each violation aborts inside the guard; the results are kept only so
    // the calls cannot be optimized away.
    const sink: *volatile ?*anyopaque = &self_test_sink;
    switch (self_test) {
        .off => {},
        .libc_malloc => sink.* = std.c.malloc(1),
        .mmap => sink.* = std.c.mmap(null, std.heap.page_size_min, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0),
        .zig_allocator => sink.* = if (guarded.allocator().alloc(u8, 1)) |m| m.ptr else |_| null,
    }
}

fn disarm() callconv(.c) void {
    tk_alloc_guard_disarm();
}
