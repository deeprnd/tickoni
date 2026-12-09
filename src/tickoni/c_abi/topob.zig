/// Narrow Zig bindings over src/disco/topo/fd_topob.h's topology builder
/// (fd_topob_new/wksp/obj/link/tile/tile_in/tile_out/finish) plus the two
/// parent-side workspace-materialization steps
/// (fd_topo_create_workspace/fd_topo_wksp_new) and the read-only topology
/// finders (fd_topo_find_wksp/find_tile/find_link, fd_topo_obj_laddr).
///
/// Depends on topo_run.zig for the shared opaque Topo/TopoTile types —
/// this file builds a Topo, topo_run.zig launches it; they must be the
/// same Zig type since they're the same underlying C type.
///
/// This file and shim/topob.c never expose fd_topo_obj_callbacks_t or any
/// Firedancer object-callback type to Zig: Tickoni's own callback arrays
/// (mcache/dcache/fseq/metrics/tile/cnc/wake supervisor-side, minus cnc and
/// wake child-side — see shim/topob.c's module doc for why "tile", "cnc" and
/// "wake" are Tickoni-owned rather than reused from
/// src/app/shared/fd_obj_callbacks.c) live entirely inside the C shim.
///
/// Link requirements: -lfd_disco -lfd_ballet -lfd_waltz -lfd_tango
/// -lfd_util and shim/topob.c at link time.
const std = @import("std");
const topo_run = @import("topo_run.zig");
const wksp_mod = @import("wksp.zig");

pub const Topo = topo_run.Topo;
pub const TopoTile = topo_run.TopoTile;

pub const shmem_join_mode_read_only: c_int = 0;
pub const shmem_join_mode_read_write: c_int = 1;

pub const core_dump_level_disabled: i32 = 0;
pub const core_dump_level_minimal: i32 = 1;
pub const core_dump_level_regular: i32 = 2;
pub const core_dump_level_full: i32 = 3;
pub const core_dump_level_never: i32 = 4;

// ---------------------------------------------------------------------------
// Extern declarations.
// ---------------------------------------------------------------------------

extern fn tk_topo_sizeof() usize;
extern fn tk_topo_alignof() usize;
extern fn tk_topob_new(mem: *anyopaque, app_name: [*:0]const u8) ?*Topo;
extern fn tk_topob_wksp(topo: *Topo, name: [*:0]const u8) usize;
extern fn tk_topob_obj(topo: *Topo, obj_type: [*:0]const u8, wksp_name: [*:0]const u8) usize;
extern fn tk_topob_tile_uses(topo: *Topo, tile_id: usize, obj_id: usize, mode: c_int) void;
extern fn tk_topob_link(topo: *Topo, link_name: [*:0]const u8, wksp_name: [*:0]const u8, depth: usize, mtu: usize, burst: usize) usize;
extern fn tk_topob_link_permit_no_producers(topo: *Topo, link_id: usize) void;
extern fn tk_topob_tile(topo: *Topo, tile_name: [*:0]const u8, tile_wksp: [*:0]const u8, metrics_wksp: [*:0]const u8, cpu_idx: usize) usize;
extern fn tk_topob_tile_in(topo: *Topo, tile_name: [*:0]const u8, tile_kind_id: usize, fseq_wksp: [*:0]const u8, link_name: [*:0]const u8, link_kind_id: usize, reliable: c_int, polled: c_int) usize;
extern fn tk_topob_tile_out(topo: *Topo, tile_name: [*:0]const u8, tile_kind_id: usize, link_name: [*:0]const u8, link_kind_id: usize) void;
extern fn tk_topob_finish(topo: *Topo) void;
extern fn tk_topo_create_workspace(topo: *Topo, wksp_idx: usize, update_existing: c_int) c_int;
extern fn tk_topo_wksp_new(topo: *Topo, wksp_idx: usize) void;
extern fn tk_topo_wksp_new_child(topo: *Topo, wksp_idx: usize) void;
extern fn tk_topo_join_workspaces(topo: *Topo, mode: c_int, core_dump_level: c_int) void;
extern fn tk_topo_leave_workspaces(topo: *Topo) void;
extern fn tk_topo_find_wksp(topo: *Topo, name: [*:0]const u8) usize;
extern fn tk_topo_find_tile(topo: *Topo, name: [*:0]const u8, kind_id: usize) usize;
extern fn tk_topo_find_link(topo: *Topo, name: [*:0]const u8, kind_id: usize) usize;
extern fn tk_topo_obj_laddr(topo: *Topo, obj_id: usize) *anyopaque;
extern fn tk_topo_tile_ptr(topo: *Topo, tile_id: usize) *TopoTile;
extern fn tk_topo_link_mcache_obj_id(topo: *Topo, link_id: usize) usize;
extern fn tk_topo_link_dcache_obj_id(topo: *Topo, link_id: usize) usize;
extern fn tk_topo_wksp_ptr(topo: *Topo, wksp_idx: usize) ?*wksp_mod.Wksp;
extern fn tk_topo_tile_set_allow_shutdown(topo: *Topo, tile_id: usize, allow: c_int) void;
extern fn tk_topo_wksp_set_ptr(topo: *Topo, wksp_idx: usize, wksp_ptr: *wksp_mod.Wksp) void;
extern fn tk_topo_wksp_set_page_cnt(topo: *Topo, wksp_idx: usize, page_cnt: usize) void;
extern fn tk_topo_wksp_set_known_footprint(topo: *Topo, wksp_idx: usize, known_footprint: usize) void;
extern fn tk_topo_wksp_set_numa_idx(topo: *Topo, wksp_idx: usize, numa_idx: usize) void;
extern fn tk_topo_wksp_footprint(topo: *Topo, wksp_idx: usize) usize;
extern fn tk_topo_wksp_part_max(topo: *Topo, wksp_idx: usize) usize;
extern fn tk_topob_auto_layout(topo: *Topo, cpu_idx: [*]const usize) void;
extern fn tk_topob_tickoni_tile_scratch_requirements(tile_name: [*:0]const u8, event_count: usize, alignment: *usize, footprint: *usize) c_int;
extern fn tk_topob_tickoni_tile_scratch_footprint(tile_name: [*:0]const u8, event_count: usize) usize;
extern fn tk_tile_configure(topo: *Topo, tile_idx: usize, config: *const TileConfig) c_int;
extern fn tk_tile_cnt() usize;
extern fn tk_tile_name_at(i: usize) ?[*:0]const u8;
extern fn tk_topo_tile_obj_id(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_tile_cpu_idx(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_tile_in_cnt(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_tile_out_cnt(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_tile_in_reliable(topo: *const Topo, tile_id: usize, in_idx: usize) c_int;
extern fn tk_topo_tile_metrics_obj_id(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_tile_uses_obj(topo: *const Topo, tile_id: usize, obj_id: usize) c_int;
extern fn tk_topo_tile_uses_obj_mode(topo: *const Topo, tile_id: usize, obj_id: usize) c_int;
extern fn tk_topo_link_consumer_cnt(topo: *const Topo, link_id: usize) usize;
extern fn tk_topo_obj_offset(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_obj_footprint(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_obj_scratch_align(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_validate_tile_scratch(topo: *const Topo) c_int;
extern fn tk_topo_validate_tile_object_offsets(topo: *const Topo) c_int;
extern fn tk_topo_validate_tile_exists(topo: *const Topo, tile_name: [*:0]const u8) c_int;
extern fn tk_topo_validate_link_exists(topo: *const Topo, link_name: [*:0]const u8) c_int;
extern fn tk_topo_validate_obj_in_wksp(topo: *const Topo, obj_type: [*:0]const u8, wksp_name: [*:0]const u8) usize;
extern fn tk_topo_validate_workspace_joined(topo: *const Topo, wksp_idx: usize) c_int;
extern fn tk_topob_debug_wksp_objs_internal(topo: *Topo) void;
extern fn tk_topo_tile_name(topo: *const Topo, tile_id: usize) [*:0]const u8;
extern fn tk_topo_tile_kind_id(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topob_set_audit_watermark(topo: *Topo, obj_id: usize) void;
extern fn tk_topo_audit_watermark_obj(topo: *const Topo) usize;
extern fn tk_topob_set_tile_wake(topo: *Topo, tile_id: usize, obj_id: usize) void;
extern fn tk_topo_wake_obj(topo: *const Topo, tile_id: usize) usize;
extern fn tk_topo_link_consumer_wakes(topo: *const Topo, mcache_obj_id: usize, out_obj_ids: [*]usize, max: usize) usize;
extern fn tk_topo_wksp_cnt(topo: *const Topo) usize;
extern fn tk_topo_wksp_name(topo: *const Topo, wksp_idx: usize) ?[*:0]const u8;
extern fn tk_topo_obj_wksp_id(topo: *const Topo, obj_id: usize) usize;

pub fn topobDebugWkspObjIds(topo: *Topo) void {
    tk_topob_debug_wksp_objs_internal(topo);
}

// ---------------------------------------------------------------------------
// Public Zig wrappers.
// ---------------------------------------------------------------------------

/// Not found sentinel, matching Firedancer's ULONG_MAX convention for
/// fd_topo_find_wksp/find_tile/find_link.
pub const not_found: usize = ~@as(usize, 0);

/// Firedancer's "not found" is C's `ULONG_MAX`, whose width is the platform's
/// `unsigned long`: 64-bit on LP64 but only 32-bit on Windows (LLP64), even
/// though Firedancer's `ulong` typedef is 64-bit there. Map that sentinel to
/// the full-width `not_found` at the C boundary so callers compare against
/// one value on every platform.
fn fromC(v: usize) usize {
    return if (v == std.math.maxInt(c_ulong)) not_found else v;
}

pub fn topoSizeof() usize {
    return tk_topo_sizeof();
}

pub fn topoAlignof() usize {
    return tk_topo_alignof();
}

pub fn topobNew(mem: *anyopaque, app_name: [*:0]const u8) ?*Topo {
    return tk_topob_new(mem, app_name);
}

pub fn topobWksp(topo: *Topo, name: [*:0]const u8) usize {
    return tk_topob_wksp(topo, name);
}

pub fn topobObj(topo: *Topo, obj_type: [*:0]const u8, wksp_name: [*:0]const u8) usize {
    return tk_topob_obj(topo, obj_type, wksp_name);
}

pub fn topobTileUses(topo: *Topo, tile_id: usize, obj_id: usize, read_write: bool) void {
    tk_topob_tile_uses(topo, tile_id, obj_id, if (read_write) shmem_join_mode_read_write else shmem_join_mode_read_only);
}

pub fn topobLink(topo: *Topo, link_name: [*:0]const u8, wksp_name: [*:0]const u8, depth: usize, mtu: usize, burst: usize) usize {
    return tk_topob_link(topo, link_name, wksp_name, depth, mtu, burst);
}

/// Marks a link as fed from outside the tile graph (Firedancer's
/// `permit_no_producers`), so no tile_out is required for it.
pub fn topobLinkPermitNoProducers(topo: *Topo, link_id: usize) void {
    tk_topob_link_permit_no_producers(topo, link_id);
}

pub fn topobTile(topo: *Topo, tile_name: [*:0]const u8, tile_wksp: [*:0]const u8, metrics_wksp: [*:0]const u8, cpu_idx: usize) usize {
    return tk_topob_tile(topo, tile_name, tile_wksp, metrics_wksp, cpu_idx);
}

/// Returns the fseq object id created for this in-link.
pub fn topobTileIn(topo: *Topo, tile_name: [*:0]const u8, tile_kind_id: usize, fseq_wksp: [*:0]const u8, link_name: [*:0]const u8, link_kind_id: usize, reliable: bool, polled: bool) usize {
    return tk_topob_tile_in(topo, tile_name, tile_kind_id, fseq_wksp, link_name, link_kind_id, @intFromBool(reliable), @intFromBool(polled));
}

pub fn topobTileOut(topo: *Topo, tile_name: [*:0]const u8, tile_kind_id: usize, link_name: [*:0]const u8, link_kind_id: usize) void {
    tk_topob_tile_out(topo, tile_name, tile_kind_id, link_name, link_kind_id);
}

pub fn topobFinish(topo: *Topo) void {
    tk_topob_finish(topo);
}

pub fn topoCreateWorkspace(topo: *Topo, wksp_idx: usize, update_existing: bool) c_int {
    return tk_topo_create_workspace(topo, wksp_idx, @intFromBool(update_existing));
}

pub fn topoWkspNew(topo: *Topo, wksp_idx: usize) void {
    tk_topo_wksp_new(topo, wksp_idx);
}

/// Child variant of topoWkspNew: uses TK_CALLBACKS_CHILD (excludes cnc)
/// to avoid zeroing CNC app regions that the supervisor already initialized.
pub fn topoWkspNewChild(topo: *Topo, wksp_idx: usize) void {
    tk_topo_wksp_new_child(topo, wksp_idx);
}

pub fn topoJoinWorkspaces(topo: *Topo, read_write: bool, core_dump_level: i32) void {
    tk_topo_join_workspaces(topo, if (read_write) shmem_join_mode_read_write else shmem_join_mode_read_only, core_dump_level);
}

pub fn topoLeaveWorkspaces(topo: *Topo) void {
    tk_topo_leave_workspaces(topo);
}

pub fn topoFindWksp(topo: *Topo, name: [*:0]const u8) usize {
    return fromC(tk_topo_find_wksp(topo, name));
}

pub fn topoFindTile(topo: *Topo, name: [*:0]const u8, kind_id: usize) usize {
    return fromC(tk_topo_find_tile(topo, name, kind_id));
}

pub fn topoFindLink(topo: *Topo, name: [*:0]const u8, kind_id: usize) usize {
    return fromC(tk_topo_find_link(topo, name, kind_id));
}

pub fn topoObjLaddr(topo: *Topo, obj_id: usize) *anyopaque {
    return tk_topo_obj_laddr(topo, obj_id);
}

pub fn topoTilePtr(topo: *Topo, tile_id: usize) *TopoTile {
    return tk_topo_tile_ptr(topo, tile_id);
}

/// fd_topob_tile() never sets this (defaults to 0); fd_topo_run_tile
/// treats a clean run() return as fatal unless it's set. Tickoni tiles
/// exit gracefully after their bounded work, so callers must set this
/// explicitly before calling topoRunTile/runTileSimple.
pub fn topoTileSetAllowShutdown(topo: *Topo, tile_id: usize, allow: bool) void {
    tk_topo_tile_set_allow_shutdown(topo, tile_id, @intFromBool(allow));
}

pub fn topoLinkMcacheObjId(topo: *Topo, link_id: usize) usize {
    return tk_topo_link_mcache_obj_id(topo, link_id);
}

pub fn topoLinkDcacheObjId(topo: *Topo, link_id: usize) usize {
    return tk_topo_link_dcache_obj_id(topo, link_id);
}

/// Null until the workspace has been joined (topoJoinWorkspaces).
pub fn topoWkspPtr(topo: *Topo, wksp_idx: usize) ?*wksp_mod.Wksp {
    return tk_topo_wksp_ptr(topo, wksp_idx);
}

/// v2.14.S8.T12 finding 3: fd_topo_create_workspace/fd_topo_join_workspace
/// hard-require huge/gigantic pages (fd_topob_finish computes page_sz from
/// topo->max_page_size and asserts HUGE or GIGANTIC) — the hugetlbfs/root
/// requirement Tickoni's v2.14.S1 deliberately avoided. fd_topob_finish's
/// offset/footprint layout math is otherwise page-size-independent, so
/// Tickoni reuses that and backs the memory with its own normal-page
/// wksp (wkspNewNamed/wkspAttach, sized off topoWkspFootprint below)
/// instead of calling fd_topo_create_workspace/fd_topo_join_workspace at
/// all — topoWkspNew's .new callbacks only need topoWkspPtr to be
/// non-null; they don't inspect page_sz.
pub fn topoWkspSetPtr(topo: *Topo, wksp_idx: usize, wksp_ptr: *wksp_mod.Wksp) void {
    tk_topo_wksp_set_ptr(topo, wksp_idx, wksp_ptr);
}

/// Match Firedancer's fd_topo_create_workspace / fd_topo_join_workspace
/// by initializing the remaining fd_topo_wksp_t fields that child tile
/// processes may read during fd_topo_workspace_fill or fd_topo_fill_tile.
pub fn topoWkspSetPageCnt(topo: *Topo, wksp_idx: usize, page_cnt: usize) void {
    tk_topo_wksp_set_page_cnt(topo, wksp_idx, page_cnt);
}

pub fn topoWkspSetKnownFootprint(topo: *Topo, wksp_idx: usize, known_footprint: usize) void {
    tk_topo_wksp_set_known_footprint(topo, wksp_idx, known_footprint);
}

pub fn topoWkspSetNumaIdx(topo: *Topo, wksp_idx: usize, numa_idx: usize) void {
    tk_topo_wksp_set_numa_idx(topo, wksp_idx, numa_idx);
}

/// fd_topob_finish's computed total byte footprint for this workspace —
/// use this (not a hand-picked constant) to size the real normal-page
/// wkspNewNamed allocation.
pub fn topoWkspFootprint(topo: *Topo, wksp_idx: usize) usize {
    return tk_topo_wksp_footprint(topo, wksp_idx);
}

pub fn topoWkspPartMax(topo: *Topo, wksp_idx: usize) usize {
    return tk_topo_wksp_part_max(topo, wksp_idx);
}

pub fn topobAutoLayout(topo: *Topo, cpu_idx: [*]const usize) void {
    tk_topob_auto_layout(topo, cpu_idx);
}

pub const ScratchRequirements = struct {
    alignment: usize,
    footprint: usize,
};

/// Scratch requirements of the tile named `tile_name` in a run of
/// `event_count` events, from its own fd_topo_run_tile_t in the tile table
/// (shim/tk_tiles.c), configured as a built topology configures it. A tile
/// with no tile-local scratch requires one byte at alignment one.
pub fn tickoniTileScratchRequirements(tile_name: [*:0]const u8, event_count: u64) error{UnregisteredTile}!ScratchRequirements {
    var requirements: ScratchRequirements = undefined;
    if (tk_topob_tickoni_tile_scratch_requirements(tile_name, @intCast(event_count), &requirements.alignment, &requirements.footprint) == 0)
        return error.UnregisteredTile;
    return requirements;
}

/// Footprint-only view of `tickoniTileScratchRequirements`; 0 for a tile
/// with no entry in the tile table.
pub fn tickoniTileScratchFootprint(tile_name: [*:0]const u8, event_count: u64) usize {
    return tk_topob_tickoni_tile_scratch_footprint(tile_name, @intCast(event_count));
}

/// The run parameters a tile takes, mirrored from tk_tile_config_t
/// (topo_run/tk_tiles.h). Every process derives them from the same
/// TopologySpec, so parent and child configure each tile identically.
pub const TileConfig = extern struct {
    event_count: u64,
    case_seed: u64,
    metric_port: u16,
    /// TK_ENVIRONMENT_* (shim/tk_environment.h).
    environment: u8,
    /// The run identity (runtime/run_identity.zig), NUL-padded to the audit
    /// header's field widths.
    release_version: [64]u8,
    release_commit: [64]u8,
    manifest_id: [64]u8,
};

/// Configure tile `tile_idx` through its tile-table entry, before
/// `topobFinish` sizes its object. Fails for a tile with no entry.
pub fn topoTileConfigure(topo: *Topo, tile_idx: usize, config: TileConfig) error{UnregisteredTile}!void {
    if (tk_tile_configure(topo, tile_idx, &config) == 0) return error.UnregisteredTile;
}

/// The tile table's entries, by run-descriptor name: one per tile Tickoni
/// can run.
pub fn tileTableCount() usize {
    return tk_tile_cnt();
}

pub fn tileTableNameAt(i: usize) ?[*:0]const u8 {
    return tk_tile_name_at(i);
}

/// Return the scratch object id assigned by fd_topob_tile.
pub fn topoTileObjId(topo: *const Topo, tile_id: usize) usize {
    return tk_topo_tile_obj_id(topo, tile_id);
}

pub fn topoTileCpuIdx(topo: *const Topo, tile_id: usize) usize {
    return tk_topo_tile_cpu_idx(topo, tile_id);
}

pub fn topoTileInputCount(topo: *const Topo, tile_id: usize) usize {
    return tk_topo_tile_in_cnt(topo, tile_id);
}

pub fn topoTileOutputCount(topo: *const Topo, tile_id: usize) usize {
    return tk_topo_tile_out_cnt(topo, tile_id);
}

/// Object id of a tile's metrics region, indexed by Firedancer tile index.
pub fn topoTileMetricsObjId(topo: *const Topo, tile_id: usize) usize {
    return tk_topo_tile_metrics_obj_id(topo, tile_id);
}

/// Whether the tile declared use of the object (so its process can reach it).
pub fn topoTileUsesObj(topo: *const Topo, tile_id: usize, obj_id: usize) bool {
    return tk_topo_tile_uses_obj(topo, tile_id, obj_id) != 0;
}

/// The shmem join mode a tile declared for an object it uses:
/// `shmem_join_mode_read_write` when the tile writes the object's contents,
/// `shmem_join_mode_read_only` otherwise, or -1 when the tile does not use the
/// object. Used by tests to verify that every producer of a tile's input links
/// uses that tile's wake object writable (it rings the owner's seq).
pub fn topoTileUsesObjMode(topo: *const Topo, tile_id: usize, obj_id: usize) c_int {
    return tk_topo_tile_uses_obj_mode(topo, tile_id, obj_id);
}

/// Whether the tile's `in_idx`th input is a reliable consumer (flow-controlled
/// by its producer) rather than an unreliable one. False for an out-of-range
/// index. Used by tests and wiring checks.
pub fn topoTileInReliable(topo: *const Topo, tile_id: usize, in_idx: usize) bool {
    return tk_topo_tile_in_reliable(topo, tile_id, in_idx) != 0;
}

pub fn topoTileName(topo: *const Topo, tile_id: usize) [*:0]const u8 {
    return tk_topo_tile_name(topo, tile_id);
}

/// Firedancer's kind_id for a tile: its instance ordinal among tiles that
/// share a name. std.math.maxInt(usize) for an out-of-range tile id.
pub fn topoTileKindId(topo: *const Topo, tile_id: usize) usize {
    return fromC(tk_topo_tile_kind_id(topo, tile_id));
}

/// Records the topology's committed-audit watermark object (an fseq written by
/// tkaudt and read by tkagnt). Parent and child record it identically because
/// both run topo_build.build.
pub fn topobSetAuditWatermark(topo: *Topo, obj_id: usize) void {
    tk_topob_set_audit_watermark(topo, obj_id);
}

/// Object id of the audit watermark, or `not_found` if the topology has none.
pub fn topoAuditWatermarkObj(topo: *const Topo) usize {
    return fromC(tk_topo_audit_watermark_obj(topo));
}

/// Records a tile's park/wake object in the topology props under a key derived
/// from the Firedancer tile id, so the owner and every producer that rings it
/// can find it without an ambiguous uses_obj_id[] type scan. Parent and child
/// record it identically because both run topo_build.build.
pub fn topobSetTileWake(topo: *Topo, tile_id: usize, obj_id: usize) void {
    tk_topob_set_tile_wake(topo, tile_id, obj_id);
}

/// Object id of a tile's park/wake object, or `not_found` if the tile has
/// none. The owner parks on it; the producers of its input links ring it after
/// publishing.
pub fn topoWakeObj(topo: *const Topo, tile_id: usize) usize {
    return fromC(tk_topo_wake_obj(topo, tile_id));
}

/// The wake objects of every consumer tile of the link whose mcache is object
/// `mcache_obj_id`, each tile once: what a producer outside the tile graph
/// rings after publishing into that link (its destination tile, and the link
/// observer when the topology has one). Fills `out` and returns how many;
/// fails when no link has that mcache, a consumer has no wake object, or the
/// link has more consumers than `out` holds.
pub fn topoLinkConsumerWakes(topo: *const Topo, mcache_obj_id: usize, out: []usize) error{ LinkConsumerWakeMissing, TooManyLinkConsumers }!usize {
    const n = tk_topo_link_consumer_wakes(topo, mcache_obj_id, out.ptr, out.len);
    if (n == not_found) return error.LinkConsumerWakeMissing;
    if (n > out.len) return error.TooManyLinkConsumers;
    return n;
}

pub fn topoLinkConsumerCount(topo: *const Topo, link_id: usize) usize {
    return tk_topo_link_consumer_cnt(topo, link_id);
}

/// Returns the offset assigned to an object by fd_topob_finish.
pub fn topoObjOffset(topo: *const Topo, obj_id: usize) usize {
    return tk_topo_obj_offset(topo, obj_id);
}

/// Returns the finalized footprint assigned by fd_topob_finish.
pub fn topoObjFootprint(topo: *const Topo, obj_id: usize) usize {
    return tk_topo_obj_footprint(topo, obj_id);
}

/// Returns the configured scratch alignment for a tile object.
pub fn topoObjScratchAlign(topo: *const Topo, obj_id: usize) usize {
    return tk_topo_obj_scratch_align(topo, obj_id);
}

/// Verifies that every tile owning tile-local scratch — tknorm, tkdedu,
/// tkaudt and metric today — has a finalized scratch object placed on the
/// alignment that tile requires. False if any such tile is misaligned, or if
/// no tile reported scratch at all.
pub fn topoValidateTileScratch(topo: *const Topo) bool {
    return tk_topo_validate_tile_scratch(topo) != 0;
}

/// Returns true when every object referenced by every tile has been assigned
/// a nonzero offset by fd_topob_finish.
pub fn topoValidateTileObjectOffsets(topo: *const Topo) bool {
    return tk_topo_validate_tile_object_offsets(topo) != 0;
}

/// Returns true when a tile with the given name exists in the topology.
pub fn topoValidateTileExists(topo: *const Topo, tile_name: [*:0]const u8) bool {
    return tk_topo_validate_tile_exists(topo, tile_name) != 0;
}

/// Returns true when a link with the given name exists in the topology.
pub fn topoValidateLinkExists(topo: *const Topo, link_name: [*:0]const u8) bool {
    return tk_topo_validate_link_exists(topo, link_name) != 0;
}

/// Returns the object id when an object of the given type exists in the
/// given workspace, or not_found when it does not.
pub fn topoValidateObjInWksp(topo: *const Topo, obj_type: [*:0]const u8, wksp_name: [*:0]const u8) usize {
    return fromC(tk_topo_validate_obj_in_wksp(topo, obj_type, wksp_name));
}

/// Returns true when the workspace at the given index has been joined.
pub fn topoValidateWorkspaceJoined(topo: *const Topo, wksp_idx: usize) bool {
    return tk_topo_validate_workspace_joined(topo, wksp_idx) != 0;
}

/// Returns the workspace id for an object, or not_found if the obj_id is
/// out of range. Used by tests to verify object-to-workspace placement.
pub fn topoObjWkspId(topo: *const Topo, obj_id: usize) usize {
    return fromC(tk_topo_obj_wksp_id(topo, obj_id));
}

/// Returns the number of declared workspaces in the topology.
pub fn topoWkspCnt(topo: *const Topo) usize {
    return @as(usize, @intCast(tk_topo_wksp_cnt(topo)));
}

/// The name of workspace `wksp_idx`; `wksp_idx` must be below `topoWkspCnt`.
pub fn topoWkspName(topo: *const Topo, wksp_idx: usize) [:0]const u8 {
    std.debug.assert(wksp_idx < topoWkspCnt(topo));
    return std.mem.span(tk_topo_wksp_name(topo, wksp_idx).?);
}

// ---------------------------------------------------------------------------
// Tests — constants, type smoke, and compile-time surface checks.
// ---------------------------------------------------------------------------

test "not_found is ~0 (all bits set)" {
    try std.testing.expectEqual(@as(usize, ~@as(usize, 0)), not_found);
}

test "fromC maps C ULONG_MAX to not_found and leaves ids alone" {
    try std.testing.expectEqual(not_found, fromC(std.math.maxInt(c_ulong)));
    try std.testing.expectEqual(not_found, fromC(not_found));
    try std.testing.expectEqual(@as(usize, 0), fromC(0));
    try std.testing.expectEqual(@as(usize, 7), fromC(7));
}

test "shmem_join_mode constants are 0 and 1" {
    try std.testing.expectEqual(shmem_join_mode_read_only, 0);
    try std.testing.expectEqual(shmem_join_mode_read_write, 1);
}

test "core_dump_level constants are in expected order" {
    try std.testing.expectEqual(core_dump_level_disabled, 0);
    try std.testing.expectEqual(core_dump_level_minimal, 1);
    try std.testing.expectEqual(core_dump_level_regular, 2);
    try std.testing.expectEqual(core_dump_level_full, 3);
    try std.testing.expectEqual(core_dump_level_never, 4);
}

test "topob.zig module exposes expected public types" {
    // Smoke: verify the re-exported types from topo_run.zig compile.
    const _t1: ?*Topo = null;
    const _t2: ?*TopoTile = null;
    _ = _t1;
    _ = _t2;
}

test "topob.zig module exposes expected constant functions" {
    // Smoke: these functions exist and return usize.
    // They call C externs, so we can't run them without linkage,
    // but we can verify they compile and have the right signature.
    const t = @TypeOf(topoSizeof);
    const u = @TypeOf(topoAlignof);
    _ = t;
    _ = u;
}
