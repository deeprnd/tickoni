/// Thin Zig wrapper over tk_pass_stem.c — the placeholder stem tiles of the
/// investment workflow: tktool and tkadpt (idle bounded consumers). One
/// implementation, two identities. They carry no tool or adapter semantics;
/// see the tkagnt migration plan. tkcase has its own tile (tkcase.zig).
const std = @import("std");
const stem_run = @import("stem_run.zig");

pub const TopoRunTile = opaque {};

extern fn tkpass_tile_scratch_footprint(event_count: u64) usize;
extern fn tkpass_tile_scratch_align() usize;
extern fn tkpass_consumed(scratch: ?*anyopaque) usize;
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8, event_count: u64) usize;
extern fn tktool_tile_scratch_align() usize;
extern fn tktool_tile_scratch_footprint(event_count: u64) usize;
extern fn tkadpt_tile_scratch_align() usize;
extern fn tkadpt_tile_scratch_footprint(event_count: u64) usize;

const tool_desc = stem_run.RunDescriptor("tool", TopoRunTile);
const adpt_desc = stem_run.RunDescriptor("adpt", TopoRunTile);

pub fn scratchFootprint() usize {
    return tkpass_tile_scratch_footprint(0);
}

pub fn scratchAlign() usize {
    return tkpass_tile_scratch_align();
}

/// Fragments this tile has committed from its input.
pub fn consumed(scratch: ?*anyopaque) u64 {
    return tkpass_consumed(scratch);
}

test "the placeholder tiles share one aligned scratch layout, registered under each identity" {
    const footprint = scratchFootprint();
    try std.testing.expect(footprint > 1);
    try std.testing.expectEqual(@as(usize, 0), footprint % scratchAlign());
    inline for (.{ "tktool", "tkadpt" }) |name| {
        try std.testing.expectEqual(footprint, tk_topob_tickoni_tile_scratch_footprint(name, 0));
    }
}

test "tktool and tkadpt identities — each name with non-null callbacks" {
    inline for (.{ .{ tool_desc, "tktool" }, .{ adpt_desc, "tkadpt" } }) |c| {
        const desc = c[0];
        try std.testing.expectEqualStrings(c[1], std.mem.sliceTo(desc.name(), 0));
        try std.testing.expect(desc.tile() != null);
        try std.testing.expect(desc.run() != null);
        try std.testing.expect(desc.privilegedInit() != null);
        try std.testing.expect(desc.unprivilegedInit() != null);
        try std.testing.expect(desc.scratchAlign() != null);
        try std.testing.expect(desc.scratchFootprint() != null);
    }
    // Two descriptors, not one aliased twice.
    try std.testing.expect(tool_desc.tile() != adpt_desc.tile());
}

test "tktool and tkadpt scratch — each descriptor resolves to the shared layout, independent of event count" {
    // The context block alone: aligned to the context, not fd_stem's stack
    // scratch (FD_STEM_SCRATCH_ALIGN, 128). See "Tile Scratch Layout" in
    // doc/execution/contribution/tickoni.md.
    try std.testing.expect(scratchAlign() < 128);
    for ([_]u64{ 0, 1, 64 }) |n| {
        try std.testing.expectEqual(scratchAlign(), tktool_tile_scratch_align());
        try std.testing.expectEqual(scratchAlign(), tkadpt_tile_scratch_align());
        try std.testing.expectEqual(scratchFootprint(), tktool_tile_scratch_footprint(n));
        try std.testing.expectEqual(scratchFootprint(), tkadpt_tile_scratch_footprint(n));
    }
}
