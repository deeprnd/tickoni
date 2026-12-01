/// Thin Zig wrapper over tk_pass_stem.c — the placeholder stem tiles of the
/// investment workflow: tktool and tkadpt (idle bounded consumers). One
/// implementation, two identities. They carry no tool or adapter semantics;
/// see the tkagnt migration plan. tkcase has its own tile (tkcase.zig).
const std = @import("std");

extern fn tkpass_tile_scratch_footprint(event_count: u64) usize;
extern fn tkpass_tile_scratch_align() usize;
extern fn tkpass_consumed(scratch: ?*anyopaque) usize;
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8, event_count: u64) usize;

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
