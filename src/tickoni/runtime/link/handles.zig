const std = @import("std");

/// Fixed-size, POD handle set embeddable directly in
/// src/tickoni/runtime/launch_spec.zig's LaunchSpec.
pub const LinkHandles = struct {
    /// Consumers of one link a producer outside the tile graph wakes: its
    /// destination tile, and the link observer (metric) when the topology has
    /// one (plan doc/execution/plans/stem-idle-park-wake.md, "HALT and
    /// external producers").
    pub const max_consumer_wakes = 2;

    mcache_gaddr: usize = 0,
    dcache_gaddr: usize = 0,
    fseq_gaddr: usize = 0,
    depth: usize = 0,
    mtu: usize = 0,
    /// The wake object of every consumer tile of the link, in the same
    /// workspace as the link; 0 marks an unused slot. A link made outside a
    /// topology (factory.create) has none, and its producer rings nothing.
    wake_gaddrs: [max_consumer_wakes]usize = @splat(0),
};

test "LinkHandles defaults to zeroed/empty" {
    const h = LinkHandles{};
    try std.testing.expectEqual(@as(usize, 0), h.mcache_gaddr);
    try std.testing.expectEqual(@as(usize, 0), h.depth);
    for (h.wake_gaddrs) |g| try std.testing.expectEqual(@as(usize, 0), g);
}
