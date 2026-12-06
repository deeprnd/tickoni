/// Narrow Zig binding over Tickoni's tile launcher: shim/tile_run.c finds the
/// tile's run descriptor in the tile table (shim/tk_tiles.c) and runs it
/// through shim/topo_run.c's tk_topo_run_tile, which follows Firedancer's
/// fd_topo_run_tile step for step (join workspaces -> privileged_init ->
/// uid/gid -> fill links -> register metrics/events -> unprivileged_init ->
/// run -> enforce shutdown) on every OS. Topo/TopoTile below are opaque;
/// nothing outside the C shims may construct or introspect them.
///
/// Link requirements: -lfd_disco -lfd_ballet -lfd_waltz (plus -lfd_tango
/// -lfd_util, already required by other c_abi wrappers), shim/topo_run.c and
/// shim/tile_run.c at link time.
/// Opaque handle for fd_topo_t. Only the C shims know its real layout.
pub const Topo = opaque {};
/// Opaque handle for fd_topo_tile_t. Only the C shims know its real layout.
pub const TopoTile = opaque {};

/// Runs one registered tile in this process: no sandbox, the process's own
/// uid/gid, regular core dumps. An unregistered tile is refused.
extern fn tk_topo_run_tile_simple(topo: *Topo, tile: *TopoTile) void;

pub fn runTileSimple(topo: *Topo, tile: *TopoTile) void {
    tk_topo_run_tile_simple(topo, tile);
}
