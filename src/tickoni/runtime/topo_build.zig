/// v2.14.S8.T12: builds a real Firedancer fd_topo_t from Tickoni's own
/// Topology (tiles + channels), driving it through c_abi.topob's fd_topob
/// wrappers. Called identically by the supervisor (parent, to pre-format
/// the shared workspace) and by each self-exec'd tile process (child, to
/// re-derive an identical topology and find its own tile) — see the
/// v2.14.S8.T12 "topology handoff" finding: Tickoni rebuilds the topology
/// in every process rather than serializing fd_topo_t through a handoff
/// file, matching Firedancer's own self-exec convention.
///
/// Does not create the workspace or instantiate any object content —
/// that's the caller's job via c_abi.topob.topoCreateWorkspace/
/// topoWkspNew (parent-only, once). This function only builds the
/// in-memory topology description and calls topobFinish, which computes
/// every object's offset deterministically from the construction order
/// below — the parent and every child must call this with identical
/// inputs to get byte-identical offsets.
const std = @import("std");
const c_abi = @import("c_abi");
const topology = @import("topology.zig");
const cpu_placement = @import("cpu_placement.zig");
const logger = @import("logger");
const tile = @import("tile.zig");
const tile_ids = @import("tile_ids.zig");
const util = @import("util");
const run_identity = @import("run_identity.zig");

const Topo = c_abi.topob.Topo;

/// Shared app_name for every build() call across the parent and every
/// child (must be identical for fd_topo_join_workspace's "%s_%s.wksp"
/// naming — see supervisor.zig's workspace_name_z construction — to find
/// the same region both sides look up).
pub const app_name: []const u8 = "tickoni";
pub const concrete_workspace_name_cap: usize = 64;

/// Firedancer joins workspace files by the concrete `"<app>_<wksp>.wksp"`
/// region name, not by Tickoni's short workspace label alone. The
/// supervisor must create exactly this filename so child-side
/// `fd_topo_join_workspace()` resolves the same region after rebuilding the
/// topology.
pub fn concreteWorkspaceName(buf: []u8, workspace_name: []const u8) ![:0]const u8 {
    const log = logger.get();
    log.enter("topo_build", "concreteWorkspaceName");
    defer log.exit("topo_build", "concreteWorkspaceName");
    const printed = try std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}_{s}.wksp", .{ app_name, workspace_name });
    buf[printed.len] = 0;
    // Verify the concrete name matches the Firedancer join format.
    std.debug.assert(std.mem.startsWith(u8, buf[0..printed.len], "tickoni_"));
    std.debug.assert(std.mem.endsWith(u8, buf[0..printed.len], ".wksp"));
    return @ptrCast(buf[0..printed.len :0]);
}

/// fd_topo_t's real alignment isn't knowable from Zig (opaque type) but is
/// small in practice (char-array/ulong/union-of-ulongs fields only) — 128
/// is a safe, generous bound matching this codebase's existing Tango
/// alignment convention (e.g. cnc_align). Checked against the real
/// runtime value in build() below; fails closed if Firedancer's actual
/// alignment ever exceeds this.
const topo_alloc_align: std.mem.Alignment = .fromByteUnits(128);

/// ULONG_MAX sentinel Firedancer uses for "no CPU pinned" (see
/// src/disco/topo/fd_topo_run.c's `tile->cpu_idx<65535UL` floating check).
const cpu_idx_floating: usize = std.math.maxInt(usize);

/// mcache/dcache/fseq object ids for one channel — fseq is a per-(tile,
/// in-link) object in fd_topob's model, not per-link, but each event spine channel
/// has exactly one consumer, so this is still a
/// clean 1:1 mapping from Topology.channels' index.
pub const LinkObjIds = struct {
    mcache_obj_id: usize,
    dcache_obj_id: usize,
    fseq_obj_id: usize,
};

/// Per-tile metadata indexed by Firedancer tile idx.
pub const BuiltTopoTileInfo = struct {
    tile_id: tile.TileId,
    /// Instance ordinal among tiles sharing `tile_id`; with it, the Firedancer
    /// `(name, kind_id)` identity of this tile.
    kind_id: u8,
    cpu_placement: cpu_placement.CpuPlacement,
};

pub const BuiltTopo = struct {
    buf: []align(128) u8,
    topo: *Topo,
    wksp_idx: usize,
    /// Per-tile cnc object id, indexed by Firedancer tile idx.
    cnc_obj_id: []usize,
    /// The committed-audit watermark fseq (tkaudt writes, tkagnt reads), or
    /// `not_found` when the topology has no tkaudt+tkagnt pair.
    audit_watermark_obj_id: usize,
    /// Per-channel object ids, indexed the same as Topology.channels.
    link_obj_id: []LinkObjIds,
    /// Per-tile metadata indexed by Firedancer tile idx, allocated and owned
    /// by BuiltTopo.
    ///
    /// The source of truth for tile metadata is Topology.tiles (the descriptor
    /// array). BuiltTopo.tile_infos re-indexes tile_id and cpu_placement so
    /// that code iterating by Firedancer tile idx gets the correct values
    /// without guessing from descriptor position (the link observer is
    /// registered last, so the two orders differ).
    tile_infos: []BuiltTopoTileInfo,

    pub fn deinit(self: *BuiltTopo, allocator: std.mem.Allocator) void {
        // Guard: free() on &.{} (empty inline array) is a stack address —
        // allocator reads garbage metadata and GPEs under kcov. Only free
        // slices that came from heap allocations (len > 0).
        // Zero slices after free so a second deinit() call is a safe no-op.
        if (self.cnc_obj_id.len > 0) {
            allocator.free(self.cnc_obj_id);
            self.cnc_obj_id = &.{};
        }
        if (self.link_obj_id.len > 0) {
            allocator.free(self.link_obj_id);
            self.link_obj_id = &.{};
        }
        if (self.tile_infos.len > 0) {
            allocator.free(self.tile_infos);
            self.tile_infos = &.{};
        }
        if (self.buf.len > 0) {
            allocator.free(self.buf);
            self.buf = &.{};
        }
    }

    /// Returns the Firedancer index of the first instance (kind_id 0) of a tile
    /// ID, or not_found. Use tileIdxByIdentity for a tile type that can have
    /// several processes, such as tkmodl.
    pub fn tileIdxById(self: *const BuiltTopo, tile_id: tile.TileId) usize {
        return self.tileIdxByIdentity(.{ .name = tile_id, .kind_id = 0 });
    }

    /// Returns the Firedancer index for an exact `(name, kind_id)` identity, or
    /// not_found.
    pub fn tileIdxByIdentity(self: *const BuiltTopo, identity: tile.TileIdentity) usize {
        for (self.tile_infos, 0..) |info, i| {
            if (info.tile_id.eql(identity.name) and info.kind_id == identity.kind_id) return i;
        }
        return c_abi.topob.not_found;
    }
};

/// linkNameZ formats a channel link name ("chN") into a caller-allocated buffer
/// and returns a null-terminated pointer.
fn linkNameZ(buf: []u8, idx: usize) [*:0]const u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], "ch{d}", .{idx}) catch unreachable;
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

fn tileCpuIdx(tile_idx: usize, placement: cpu_placement.CpuPlacement) usize {
    return switch (placement) {
        .exclusive => |cpu| cpu,
        .shared => |cpu| cpu + @as(usize, @intCast(tile_idx)),
        .floating => cpu_idx_floating,
    };
}

/// The run parameters every tile is configured with, through its tile-table
/// entry (shim/tk_tiles.c). The supervisor and every child pass the same
/// values (the child reads them back from TopologySpec), which is what keeps
/// the two layouts byte-identical: a tile's scratch footprint may depend on
/// them (tkdedu's and tkcase's grow with `event_count`).
pub const RunParams = struct {
    /// The metric tile's Prometheus port.
    metric_port: u16 = 0,
    /// Events the run admits; 0 means no event-count gate.
    event_count: u64 = 0,
    /// tkcase's case-id seed; 0 seeds it from the tick counter.
    case_seed: u64 = 0,
    /// The run's release, environment and manifest id. Required: every tile
    /// carries it, and tkaudt records it on every audit record.
    identity: run_identity.RunIdentity,
};

pub fn build(
    allocator: std.mem.Allocator,
    topo_desc: topology.Topology,
    workspace_name: []const u8,
    params: RunParams,
) !BuiltTopo {
    const log = logger.get();
    log.enter("topo_build", "build");
    log.kvFmt("topo_build", "build", "workspace={s}", .{workspace_name});
    defer log.exit("topo_build", "build");

    // Firedancer assigns kind_id by registration order, which below is
    // descriptor order. A descriptor whose declared kind_id disagrees would be
    // wired to, and launched as, a different instance than the one it names.
    try topo_desc.validateIdentities();
    const observer_desc = try linkObserver(topo_desc);

    const size = c_abi.topob.topoSizeof();
    log.kvFmt("topo_build", "build", "topo alignof={d} align={d} size={d}", .{ c_abi.topob.topoAlignof(), topo_alloc_align.toByteUnits(), size });
    const buf = allocator.alignedAlloc(u8, topo_alloc_align, size) catch |err| {
        var msg_buf: [128]u8 = undefined;
        log.err("topo_build", "build", std.fmt.bufPrint(&msg_buf, "topology allocation of {d} bytes failed: {t}", .{ size, err }) catch "topology allocation failed");
        return error.AllocFailed;
    };
    errdefer allocator.free(buf);

    var app_name_buf: [64]u8 = undefined;
    const topo = c_abi.topob.topobNew(buf.ptr, util.toZ(&app_name_buf, app_name)) orelse return error.TopobNewFailed;

    // A fixed construction order keeps object ids, and so every offset,
    // identical across the parent and every child rebuild: workspaces, links,
    // tiles, observer inputs, layout, CNCs, wakes, observer uses, the audit
    // watermark, then the channel wiring.
    var wksp_name_z_buf: [64]u8 = undefined;
    const wksp_name_z = util.toZ(&wksp_name_z_buf, workspace_name);
    const wksp_idx = c_abi.topob.topobWksp(topo, wksp_name_z);
    if (observer_desc) |_| {
        _ = c_abi.topob.topobWksp(topo, c_abi.wksp.wksp_name_metric);
        if (topo_desc.channels.len > 0) _ = c_abi.topob.topobWksp(topo, c_abi.wksp.wksp_name_metric_in);
    }

    const link_ids = try allocator.alloc(usize, topo_desc.channels.len);
    defer allocator.free(link_ids);
    registerLinks(topo, topo_desc, wksp_name_z, link_ids);

    const fd_idx_by_desc = try allocator.alloc(usize, topo_desc.tiles.len);
    defer allocator.free(fd_idx_by_desc);
    try registerTiles(topo, topo_desc, wksp_name_z, observer_desc, params, fd_idx_by_desc);

    if (observer_desc) |o| wireLinkObserver(topo, topo_desc, fd_idx_by_desc, o);

    const cpu_idx_arr = try allocator.alloc(usize, topo_desc.tiles.len);
    defer allocator.free(cpu_idx_arr);
    for (topo_desc.tiles, 0..) |t, desc_idx| cpu_idx_arr[fd_idx_by_desc[desc_idx]] = tileCpuIdx(desc_idx, t.cpu_placement);
    c_abi.topob.topobAutoLayout(topo, @as([*]const usize, cpu_idx_arr.ptr));

    const cnc_obj_id = try allocator.alloc(usize, topo_desc.tiles.len);
    errdefer allocator.free(cnc_obj_id);
    createCncs(topo, topo_desc, wksp_name_z, fd_idx_by_desc, cnc_obj_id);
    createWakes(topo, topo_desc, wksp_name_z, fd_idx_by_desc, observer_desc);
    declareMetricsObserverUses(topo, topo_desc, fd_idx_by_desc, cnc_obj_id);
    const audit_watermark_obj_id = createAuditWatermark(topo, topo_desc, wksp_name_z);

    const link_obj_id = try allocator.alloc(LinkObjIds, topo_desc.channels.len);
    errdefer allocator.free(link_obj_id);
    wireChannels(topo, topo_desc, wksp_name_z, link_ids, link_obj_id);

    // The workspace -> object mapping, before finish, at debug level only. A
    // tile child builds its topology before fd_boot, when fd_log gates no level,
    // so the gate is this logger's, not FD_LOG_DEBUG's.
    if (log.shouldLogModule("topo_build", .debug)) c_abi.topob.topobDebugWkspObjIds(topo);
    c_abi.topob.topobFinish(topo);
    // Catch layout/offset computation bugs before any tile crashes on them.
    std.debug.assert(c_abi.topob.topoValidateTileObjectOffsets(topo));

    return .{
        .buf = buf,
        .topo = topo,
        .wksp_idx = wksp_idx,
        .cnc_obj_id = cnc_obj_id,
        .audit_watermark_obj_id = audit_watermark_obj_id,
        .link_obj_id = link_obj_id,
        .tile_infos = try tileInfos(allocator, topo, topo_desc, fd_idx_by_desc),
    };
}

/// The descriptor index of the topology's link observer (tile_ids.Roles), or
/// null when it has none. A topology may have at most one.
fn linkObserver(topo_desc: topology.Topology) error{MultipleLinkObservers}!?usize {
    var found: ?usize = null;
    for (topo_desc.tiles, 0..) |t, i| {
        if (!tile_ids.roles(t.name).link_observer) continue;
        if (found != null) return error.MultipleLinkObservers;
        found = i;
    }
    return found;
}

/// One link per channel, all in the application workspace, so tiles can
/// communicate; a link fed from outside the tile graph permits no producer.
fn registerLinks(topo: *Topo, topo_desc: topology.Topology, wksp_name_z: [*:0]const u8, link_ids: []usize) void {
    for (topo_desc.channels, 0..) |ch, i| {
        var link_name_buf: [8]u8 = undefined;
        link_ids[i] = c_abi.topob.topobLink(topo, linkNameZ(&link_name_buf, i), wksp_name_z, ch.depth, ch.mtu, 1);
        if (!ch.hasProducerTile()) c_abi.topob.topobLinkPermitNoProducers(topo, link_ids[i]);
        // Catches link name typos.
        std.debug.assert(c_abi.topob.topoValidateLinkExists(topo, linkNameZ(&link_name_buf, i)));
    }
}

/// Registers every tile, the link observer last and in its own workspace, then
/// maps each descriptor to its Firedancer index and configures the tile through
/// its tile-table entry before topobFinish sizes its object.
fn registerTiles(
    topo: *Topo,
    topo_desc: topology.Topology,
    wksp_name_z: [*:0]const u8,
    observer_desc: ?usize,
    params: RunParams,
    fd_idx_by_desc: []usize,
) !void {
    for (topo_desc.tiles, 0..) |t, i| {
        if (observer_desc == i) continue;
        var tile_name_buf: [16]u8 = undefined;
        _ = c_abi.topob.topobTile(topo, util.toZ(&tile_name_buf, t.name.slice()), wksp_name_z, wksp_name_z, 0);
        std.debug.assert(c_abi.topob.topoValidateTileExists(topo, util.toZ(&tile_name_buf, t.name.slice())));
    }
    if (observer_desc) |o| {
        var tile_name_buf: [16]u8 = undefined;
        const name_z = util.toZ(&tile_name_buf, topo_desc.tiles[o].name.slice());
        _ = c_abi.topob.topobTile(topo, name_z, c_abi.wksp.wksp_name_metric, c_abi.wksp.wksp_name_metric, 0);
        std.debug.assert(c_abi.topob.topoValidateTileExists(topo, name_z));
    }
    for (topo_desc.tiles, 0..) |t, desc_idx| {
        var tile_name_buf: [16]u8 = undefined;
        const fd_idx = c_abi.topob.topoFindTile(topo, util.toZ(&tile_name_buf, t.name.slice()), t.kind_id);
        if (fd_idx == c_abi.topob.not_found) return error.TileKindIdMismatch;
        if (c_abi.topob.topoTileKindId(topo, fd_idx) != t.kind_id) return error.TileKindIdMismatch;
        fd_idx_by_desc[desc_idx] = fd_idx;
        try c_abi.topob.topoTileConfigure(topo, fd_idx, .{
            .event_count = params.event_count,
            .case_seed = params.case_seed,
            .metric_port = params.metric_port,
            .environment = params.identity.environment,
            .release_version = params.identity.release_version,
            .release_commit = params.identity.release_commit,
            .manifest_id = params.identity.manifest_id,
        });
    }
}

/// The link observer reads every channel it is not already the destination
/// of, through the observer-input workspace and without flow control. Wired
/// before topobAutoLayout so the layout sees its input count.
fn wireLinkObserver(topo: *Topo, topo_desc: topology.Topology, fd_idx_by_desc: []const usize, observer_desc: usize) void {
    const observer = topo_desc.tiles[observer_desc];
    var tile_name_buf: [16]u8 = undefined;
    const name_z = util.toZ(&tile_name_buf, observer.name.slice());
    for (topo_desc.channels, 0..) |ch, i| {
        if (fd_idx_by_desc[ch.dst_idx] == fd_idx_by_desc[observer_desc]) continue;
        var link_name_buf: [8]u8 = undefined;
        _ = c_abi.topob.topobTileIn(topo, name_z, observer.kind_id, c_abi.wksp.wksp_name_metric_in, linkNameZ(&link_name_buf, i), 0, false, true);
    }
}

/// One CNC per tile, so the supervisor detects each tile's heartbeat
/// staleness independently. topobObj makes a distinct object per call, all of
/// type "cnc" (tk_topo_find_tile_obj finds a tile's by that type), and
/// topobTileUses takes the Firedancer index, not the descriptor index.
fn createCncs(topo: *Topo, topo_desc: topology.Topology, wksp_name_z: [*:0]const u8, fd_idx_by_desc: []const usize, cnc_obj_id: []usize) void {
    for (topo_desc.tiles, 0..) |_, desc_idx| {
        const fd_idx = fd_idx_by_desc[desc_idx];
        const cnc_obj = c_abi.topob.topobObj(topo, "cnc", wksp_name_z);
        c_abi.topob.topobTileUses(topo, fd_idx, cnc_obj, true);
        cnc_obj_id[fd_idx] = cnc_obj;
    }
}

/// One park/wake object per tile, in the app workspace beside the tile's CNC,
/// so an idle stem tile blocks on a kernel park instead of burning a core in a
/// bounded spin (plan doc/execution/plans/stem-idle-park-wake.md). The owner
/// uses its wake object writable (it parks on it); every producer of the
/// owner's input links uses it writable too, because a producer rings the
/// owner's seq when it publishes. The link observer (metric) observes every
/// channel it is not already the destination of, so every producer in the
/// topology uses the observer's wake object writable. The owner is recorded in
/// the topology props under a per-tile key (topobSetTileWake) rather than found
/// by scanning uses_obj_id[], because a producer uses several wake objects and
/// a type scan would be ambiguous. Wake objects are created in the fixed
/// construction order, so parent and child derive identical ids and offsets.
fn createWakes(topo: *Topo, topo_desc: topology.Topology, wksp_name_z: [*:0]const u8, fd_idx_by_desc: []const usize, observer_desc: ?usize) void {
    // Phase 1: one wake object per tile. The owner uses it writable and the
    // props key records it for the producers that ring it.
    for (topo_desc.tiles, 0..) |_, desc_idx| {
        const fd_idx = fd_idx_by_desc[desc_idx];
        const wake_obj = c_abi.topob.topobObj(topo, "wake", wksp_name_z);
        c_abi.topob.topobTileUses(topo, fd_idx, wake_obj, true);
        c_abi.topob.topobSetTileWake(topo, fd_idx, wake_obj);
    }
    // Phase 2: every producer of a tile's input links uses that tile's wake
    // object writable, because it rings the owner's seq when it publishes.
    for (topo_desc.channels) |ch| {
        if (!ch.hasProducerTile()) continue;
        const dst_wake = c_abi.topob.topoWakeObj(topo, fd_idx_by_desc[ch.dst_idx]);
        c_abi.topob.topobTileUses(topo, fd_idx_by_desc[ch.src_idx], dst_wake, true);
    }
    // Phase 3: the link observer observes every channel it is not already the
    // destination of, so every producer uses the observer's wake object
    // writable. Channels where the observer is already the destination were
    // covered by phase 2.
    if (observer_desc) |observer| {
        const observer_fd = fd_idx_by_desc[observer];
        const observer_wake = c_abi.topob.topoWakeObj(topo, observer_fd);
        for (topo_desc.channels) |ch| {
            if (!ch.hasProducerTile()) continue;
            if (fd_idx_by_desc[ch.dst_idx] == observer_fd) continue;
            c_abi.topob.topobTileUses(topo, fd_idx_by_desc[ch.src_idx], observer_wake, true);
        }
    }
}

/// A metrics observer observes the whole topology, as Firedancer's diag tile
/// does: it reads every other tile's metrics region (status, pid, and where
/// the tile's OS-level metrics go) and the CNC of each tile whose CNC it reads
/// (tile_ids.Roles). Declaring the uses makes its process join the workspaces
/// holding them; they add no objects, so parent and child still lay the
/// topology out identically.
fn declareMetricsObserverUses(topo: *Topo, topo_desc: topology.Topology, fd_idx_by_desc: []const usize, cnc_obj_id: []const usize) void {
    for (topo_desc.tiles, 0..) |observer, observer_desc| {
        if (!tile_ids.roles(observer.name).metrics_observer) continue;
        const observer_fd = fd_idx_by_desc[observer_desc];
        for (topo_desc.tiles, 0..) |t, desc_idx| {
            const fd_idx = fd_idx_by_desc[desc_idx];
            if (fd_idx == observer_fd) continue;
            c_abi.topob.topobTileUses(topo, observer_fd, c_abi.topob.topoTileMetricsObjId(topo, fd_idx), true);
            if (tile_ids.roles(t.name).cnc_read_by_metrics_observer) c_abi.topob.topobTileUses(topo, observer_fd, cnc_obj_id[fd_idx], false);
        }
    }
}

/// The committed-audit watermark: the audit tile stays a pure sink, so the
/// barrier that tells a reader a record is committed is one single-writer
/// fseq, not a return link. Created only when the topology has both ends
/// (tile_ids.Roles), at a fixed position so parent and child lay it out
/// identically. Returns its object id, or not_found.
fn createAuditWatermark(topo: *Topo, topo_desc: topology.Topology, wksp_name_z: [*:0]const u8) usize {
    var writer: ?tile.TileDescriptor = null;
    var reader: ?tile.TileDescriptor = null;
    for (topo_desc.tiles) |t| switch (tile_ids.roles(t.name).audit_watermark) {
        .writer => if (writer == null) {
            writer = t;
        },
        .reader => if (reader == null) {
            reader = t;
        },
        .none => {},
    };
    const w = writer orelse return c_abi.topob.not_found;
    const r = reader orelse return c_abi.topob.not_found;
    var w_buf: [8]u8 = undefined;
    var r_buf: [8]u8 = undefined;
    const w_fd = c_abi.topob.topoFindTile(topo, util.toZ(&w_buf, w.name.slice()), w.kind_id);
    const r_fd = c_abi.topob.topoFindTile(topo, util.toZ(&r_buf, r.name.slice()), r.kind_id);
    const obj_id = c_abi.topob.topobObj(topo, "fseq", wksp_name_z);
    c_abi.topob.topobTileUses(topo, w_fd, obj_id, true);
    c_abi.topob.topobTileUses(topo, r_fd, obj_id, false);
    c_abi.topob.topobSetAuditWatermark(topo, obj_id);
    return obj_id;
}

/// Wires each channel's consumer and producer, and records its objects. A
/// lossy channel is an unreliable consumer: its producer never waits on it.
/// Only telemetry links are lossy (link/types.zig, LinkReliability).
fn wireChannels(topo: *Topo, topo_desc: topology.Topology, wksp_name_z: [*:0]const u8, link_ids: []const usize, link_obj_id: []LinkObjIds) void {
    for (topo_desc.channels, 0..) |ch, i| {
        var dst_name_buf: [8]u8 = undefined;
        var link_name_buf: [8]u8 = undefined;
        const dst_desc = topo_desc.tiles[ch.dst_idx];
        const dst_name_z = util.toZ(&dst_name_buf, dst_desc.name.slice());
        const link_name_z = linkNameZ(&link_name_buf, i);
        const fseq_obj_id = c_abi.topob.topobTileIn(topo, dst_name_z, dst_desc.kind_id, wksp_name_z, link_name_z, 0, ch.reliability == .reliable, true);
        // Catches stale src_idx/dst_idx that reference deleted tiles.
        const dst_tile_id = c_abi.topob.topoFindTile(topo, dst_name_z, dst_desc.kind_id);
        std.debug.assert(dst_tile_id != c_abi.topob.not_found);
        std.debug.assert(c_abi.topob.topoTileInputCount(topo, dst_tile_id) > 0);
        if (ch.hasProducerTile()) {
            var src_name_buf: [8]u8 = undefined;
            const src_desc = topo_desc.tiles[ch.src_idx];
            const src_name_z = util.toZ(&src_name_buf, src_desc.name.slice());
            c_abi.topob.topobTileOut(topo, src_name_z, src_desc.kind_id, link_name_z, 0);
            const src_tile_id = c_abi.topob.topoFindTile(topo, src_name_z, src_desc.kind_id);
            std.debug.assert(src_tile_id != c_abi.topob.not_found);
            std.debug.assert(c_abi.topob.topoTileOutputCount(topo, src_tile_id) > 0);
        }
        link_obj_id[i] = .{
            .mcache_obj_id = c_abi.topob.topoLinkMcacheObjId(topo, link_ids[i]),
            .dcache_obj_id = c_abi.topob.topoLinkDcacheObjId(topo, link_ids[i]),
            .fseq_obj_id = fseq_obj_id,
        };
    }
}

/// Per-tile metadata indexed by Firedancer tile index, from the descriptor
/// each index was mapped from; topo_desc is not consulted after the build.
fn tileInfos(allocator: std.mem.Allocator, topo: *Topo, topo_desc: topology.Topology, fd_idx_by_desc: []const usize) ![]BuiltTopoTileInfo {
    const tile_infos = try allocator.alloc(BuiltTopoTileInfo, topo_desc.tiles.len);
    for (topo_desc.tiles, 0..) |t, desc_idx| {
        const fd_idx = fd_idx_by_desc[desc_idx];
        tile_infos[fd_idx] = .{
            .tile_id = t.name,
            .kind_id = @intCast(c_abi.topob.topoTileKindId(topo, fd_idx)),
            .cpu_placement = t.cpu_placement,
        };
    }
    return tile_infos;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const tile_mod = @import("tile.zig");
const link_mod = @import("link.zig");

fn testTile(idx: usize, id: []const u8) tile_mod.TileDescriptor {
    return .{ .id = idx, .name = tile_ids.lookup(id) orelse unreachable };
}

/// The identity test builds carry: a fixed release under the test manifest.
fn testIdentity() run_identity.RunIdentity {
    return run_identity.RunIdentity.init("0.0.0-test", "0123456789abcdef0123456789abcdef01234567", @import("manifest.zig").testing) catch unreachable;
}

test "build produces a topology for the linear event spine" {
    const tiles = [_]tile_mod.TileDescriptor{
        testTile(0, tile_ids.tkings.slice()),
        testTile(1, tile_ids.tknorm.slice()),
        testTile(2, tile_ids.tkdedu.slice()),
        testTile(3, tile_ids.tkpoly.slice()),
        testTile(4, tile_ids.tkaudt.slice()),
    };
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128 },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128 },
        .{ .src_idx = 2, .dst_idx = 3, .depth = 64, .mtu = 128 },
        .{ .src_idx = 3, .dst_idx = 4, .depth = 64, .mtu = 128 },
    };
    const topo_desc = topology.Topology{ .tiles = &tiles, .channels = &channels };

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity() });
    defer built.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 5), built.cnc_obj_id.len);

    var tkaudt_buf: [8]u8 = undefined;
    const tkaudt_id = c_abi.topob.topoFindTile(built.topo, util.toZ(&tkaudt_buf, tile_ids.tkaudt.slice()), 0);
    try std.testing.expect(tkaudt_id != c_abi.topob.not_found);
}

test "concreteWorkspaceName matches Firedancer join naming" {
    var buf: [concrete_workspace_name_cap]u8 = undefined;
    const name = try concreteWorkspaceName(&buf, "wkinvest");
    try std.testing.expectEqualStrings("tickoni_wkinvest.wksp", name);
}

test "a link observer gets its own workspace and an observer-input workspace" {
    const tiles = [_]tile_mod.TileDescriptor{
        testTile(0, tile_ids.tkings.slice()),
        testTile(1, tile_ids.tknorm.slice()),
        testTile(2, tile_ids.tkdedu.slice()),
        testTile(3, tile_ids.tkpoly.slice()),
        testTile(4, tile_ids.tkaudt.slice()),
        testTile(5, tile_ids.metric.slice()),
    };
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128 },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128 },
        .{ .src_idx = 2, .dst_idx = 3, .depth = 64, .mtu = 128 },
        .{ .src_idx = 3, .dst_idx = 4, .depth = 64, .mtu = 128 },
    };
    const topo_desc = topology.Topology{ .tiles = &tiles, .channels = &channels };

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    // The observer's workspace and its observer-input workspace exist.
    try std.testing.expect(c_abi.topob.topoFindWksp(built.topo, c_abi.wksp.wksp_name_metric) != c_abi.topob.not_found);
    try std.testing.expect(c_abi.topob.topoFindWksp(built.topo, c_abi.wksp.wksp_name_metric_in) != c_abi.topob.not_found);

    // The metric tile is registered last and reads the four channels.
    const metric_idx = built.tileIdxById(tile_ids.metric);
    try std.testing.expectEqual(built.tile_infos.len - 1, metric_idx);
    try std.testing.expectEqual(@as(usize, 4), c_abi.topob.topoTileInputCount(built.topo, metric_idx));
}

test "build accepts a metric-only topology without channel arithmetic" {
    const tiles = [_]tile_mod.TileDescriptor{testTile(0, tile_ids.metric.slice())};
    const topo_desc = topology.Topology{ .tiles = &tiles, .channels = &.{} };
    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);
    try std.testing.expect(built.tileIdxById(tile_ids.metric) != c_abi.topob.not_found);
    try std.testing.expectEqual(@as(usize, 1), built.tile_infos.len);
    try std.testing.expectEqual(c_abi.topob.not_found, c_abi.topob.topoFindWksp(built.topo, c_abi.wksp.wksp_name_metric_in));
}

// ---------------------------------------------------------------------------
// Multi-instance (name, kind_id) identity — tkagnt fan-out graph
// ---------------------------------------------------------------------------

const topology_spec = @import("topology_spec.zig");

const max_model_cnt = 11;

/// tkings, tkagnt, tkaudt, then `n` tkmodl instances (kind 0..n-1). The
/// metric tile goes last, or at descriptor index 3 when `metric_before_models`
/// so Firedancer's index order (metric moved to the end) differs from the
/// descriptor order that channel endpoints use.
///
/// Channels: tkings->tkagnt, then per model k: tkagnt->k (request), k->tkaudt
/// (audit), k->tkagnt (result), i.e. 1+3n channels.
fn modelGraph(
    n: usize,
    metric_before_models: bool,
    tiles: *[max_model_cnt + 4]tile_mod.TileDescriptor,
    channels: *[1 + 3 * max_model_cnt]link_mod.Channel,
) !topology.Topology {
    std.debug.assert(n >= 1 and n <= max_model_cnt);
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    var t: usize = 0;
    tiles[t] = .{ .id = t, .name = tile_ids.tkings };
    t += 1;
    tiles[t] = .{ .id = t, .name = tile_ids.tkagnt };
    t += 1;
    tiles[t] = .{ .id = t, .name = tile_ids.tkaudt };
    t += 1;
    if (metric_before_models) {
        tiles[t] = .{ .id = t, .name = tile_ids.metric };
        t += 1;
    }
    const model_base = t;
    for (0..n) |k| {
        tiles[t] = .{ .id = t, .name = tile_ids.tkmodl, .kind_id = @intCast(k) };
        t += 1;
    }
    if (!metric_before_models) {
        tiles[t] = .{ .id = t, .name = tile_ids.metric };
        t += 1;
    }
    channels[0] = .{ .src_idx = 0, .dst_idx = 1, .depth = 32, .mtu = 8192, .workspace_name = wksp };
    for (0..n) |k| {
        const m: u32 = @intCast(model_base + k);
        channels[1 + 3 * k + 0] = .{ .src_idx = 1, .dst_idx = m, .depth = 32, .mtu = 8192, .workspace_name = wksp };
        channels[1 + 3 * k + 1] = .{ .src_idx = m, .dst_idx = 2, .depth = 32, .mtu = 256, .workspace_name = wksp };
        channels[1 + 3 * k + 2] = .{ .src_idx = m, .dst_idx = 1, .depth = 32, .mtu = 8192, .workspace_name = wksp };
    }
    return .{ .tiles = tiles[0..t], .channels = channels[0 .. 1 + 3 * n] };
}

fn findInstance(built: *const BuiltTopo, k: usize) usize {
    var name_buf: [8]u8 = undefined;
    return c_abi.topob.topoFindTile(built.topo, util.toZ(&name_buf, tile_ids.tkmodl.slice()), k);
}

fn expectEveryModelWiredOnce(built: *const BuiltTopo, n: usize) !void {
    var seen: [max_model_cnt]usize = undefined;
    for (0..n) |k| {
        const fd_idx = findInstance(built, k);
        try std.testing.expect(fd_idx != c_abi.topob.not_found);
        try std.testing.expectEqual(k, c_abi.topob.topoTileKindId(built.topo, fd_idx));
        // One request in; one audit link and one result link out. Wiring every
        // endpoint to kind 0 would pile all links on instance 0 instead.
        try std.testing.expectEqual(@as(usize, 1), c_abi.topob.topoTileInputCount(built.topo, fd_idx));
        try std.testing.expectEqual(@as(usize, 2), c_abi.topob.topoTileOutputCount(built.topo, fd_idx));
        for (seen[0..k]) |previous| try std.testing.expect(previous != fd_idx);
        seen[k] = fd_idx;

        const info = built.tile_infos[fd_idx];
        try std.testing.expect(info.tile_id.eql(tile_ids.tkmodl));
        try std.testing.expectEqual(@as(u8, @intCast(k)), info.kind_id);
        try std.testing.expectEqual(fd_idx, built.tileIdxByIdentity(.{ .name = tile_ids.tkmodl, .kind_id = @intCast(k) }));
    }
    var agent_buf: [8]u8 = undefined;
    const agent = c_abi.topob.topoFindTile(built.topo, util.toZ(&agent_buf, tile_ids.tkagnt.slice()), 0);
    try std.testing.expectEqual(1 + n, c_abi.topob.topoTileInputCount(built.topo, agent));
    try std.testing.expectEqual(n, c_abi.topob.topoTileOutputCount(built.topo, agent));
    var audit_buf: [8]u8 = undefined;
    const audit = c_abi.topob.topoFindTile(built.topo, util.toZ(&audit_buf, tile_ids.tkaudt.slice()), 0);
    try std.testing.expectEqual(n, c_abi.topob.topoTileInputCount(built.topo, audit));
}

test "build wires each tkmodl instance by its own (name, kind_id)" {
    var tiles: [max_model_cnt + 4]tile_mod.TileDescriptor = undefined;
    var channels: [1 + 3 * max_model_cnt]link_mod.Channel = undefined;
    const topo_desc = try modelGraph(3, false, &tiles, &channels);

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    try expectEveryModelWiredOnce(&built, 3);
}

test "build keeps nonzero tkmodl identities when metric precedes the models" {
    var tiles: [max_model_cnt + 4]tile_mod.TileDescriptor = undefined;
    var channels: [1 + 3 * max_model_cnt]link_mod.Channel = undefined;
    const topo_desc = try modelGraph(3, true, &tiles, &channels);

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    try expectEveryModelWiredOnce(&built, 3);
    // Metric moved to the end of Firedancer's order: descriptor 3 is not
    // Firedancer tile 3 any more, which is the case that breaks positional
    // lookups.
    try std.testing.expectEqual(built.tile_infos.len - 1, built.tileIdxById(tile_ids.metric));
}

test "build accepts the 11-model maximum graph within the metric input ceiling" {
    var tiles: [max_model_cnt + 4]tile_mod.TileDescriptor = undefined;
    var channels: [1 + 3 * max_model_cnt]link_mod.Channel = undefined;
    const topo_desc = try modelGraph(max_model_cnt, false, &tiles, &channels);
    try std.testing.expectEqual(@as(usize, 15), topo_desc.tiles.len);
    try std.testing.expectEqual(@as(usize, 34), topo_desc.channels.len);

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    try expectEveryModelWiredOnce(&built, max_model_cnt);
    // The metric observer takes one input per channel it is not already the
    // destination of: all 34, well under Firedancer's 128-input ceiling.
    const metric_in = c_abi.topob.topoTileInputCount(built.topo, built.tileIdxById(tile_ids.metric));
    try std.testing.expectEqual(@as(usize, 34), metric_in);
    try std.testing.expect(metric_in <= 128);
}

test "build gives a sparse tkmodl selection the same layout in parent and child" {
    // Parent builds from the supervisor's Topology; each child rebuilds from
    // the TopologySpec round-trip. Every object offset must agree or the
    // child maps a different tile's scratch.
    var tiles: [max_model_cnt + 4]tile_mod.TileDescriptor = undefined;
    var channels: [1 + 3 * max_model_cnt]link_mod.Channel = undefined;
    const parent_desc = try modelGraph(2, true, &tiles, &channels);
    var parent = try build(std.testing.allocator, parent_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091, .event_count = 4 });
    defer parent.deinit(std.testing.allocator);

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    const spec = try topology_spec.TopologySpec.fromTopology(parent_desc, 9091, 4, testIdentity());
    try spec.writeToFile(std.testing.io, tmp.dir, "topology.spec");
    const read_back = try topology_spec.TopologySpec.readFromFile(std.testing.io, tmp.dir, "topology.spec");
    var child_tiles: [topology_spec.max_tiles]tile_mod.TileDescriptor = undefined;
    var child_channels: [topology_spec.max_channels]link_mod.Channel = undefined;
    const child_desc = read_back.toTopology(&child_tiles, &child_channels);
    var child = try build(std.testing.allocator, child_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = read_back.metric_port, .event_count = read_back.event_count });
    defer child.deinit(std.testing.allocator);

    try std.testing.expectEqual(parent.tile_infos.len, child.tile_infos.len);
    for (parent.tile_infos, child.tile_infos, 0..) |p, c, i| {
        try std.testing.expect(p.tile_id.eql(c.tile_id));
        try std.testing.expectEqual(p.kind_id, c.kind_id);
        try std.testing.expectEqual(
            c_abi.topob.topoObjOffset(parent.topo, parent.cnc_obj_id[i]),
            c_abi.topob.topoObjOffset(child.topo, child.cnc_obj_id[i]),
        );
    }
    for (parent.link_obj_id, child.link_obj_id) |p, c| {
        try std.testing.expectEqual(
            c_abi.topob.topoObjOffset(parent.topo, p.mcache_obj_id),
            c_abi.topob.topoObjOffset(child.topo, c.mcache_obj_id),
        );
        try std.testing.expectEqual(
            c_abi.topob.topoObjOffset(parent.topo, p.dcache_obj_id),
            c_abi.topob.topoObjOffset(child.topo, c.dcache_obj_id),
        );
    }
}

test "each tile is sized from the run's event count, and a child rebuilds the same layout from TopologySpec alone" {
    const tiles = [_]tile_mod.TileDescriptor{
        testTile(0, tile_ids.tkings.slice()),
        testTile(1, tile_ids.tknorm.slice()),
        testTile(2, tile_ids.tkdedu.slice()),
        testTile(3, tile_ids.tkpoly.slice()),
        testTile(4, tile_ids.tkaudt.slice()),
    };
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 2, .dst_idx = 3, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 3, .dst_idx = 4, .depth = 64, .mtu = 128, .workspace_name = wksp },
    };
    const parent_desc = topology.Topology{ .tiles = &tiles, .channels = &channels };

    // No global stands between the parameter and the tile: tkdedu's object
    // is the size its own run descriptor gives for this event count.
    var small = try build(std.testing.allocator, parent_desc, "wkinvest", .{ .identity = testIdentity(), .event_count = 32 });
    defer small.deinit(std.testing.allocator);
    var parent = try build(std.testing.allocator, parent_desc, "wkinvest", .{ .identity = testIdentity(), .event_count = 64, .case_seed = 7 });
    defer parent.deinit(std.testing.allocator);
    const dedu_small = small.tileIdxById(tile_ids.tkdedu);
    const dedu = parent.tileIdxById(tile_ids.tkdedu);
    try std.testing.expectEqual(c_abi.topob.tickoniTileScratchFootprint("tkdedu", 32), c_abi.topob.topoObjFootprint(small.topo, dedu_small));
    try std.testing.expectEqual(c_abi.topob.tickoniTileScratchFootprint("tkdedu", 64), c_abi.topob.topoObjFootprint(parent.topo, dedu));
    try std.testing.expect(c_abi.topob.topoObjFootprint(parent.topo, dedu) > c_abi.topob.topoObjFootprint(small.topo, dedu_small));

    var tmp = util.tmpDir();
    defer tmp.cleanup();
    var spec = try topology_spec.TopologySpec.fromTopology(parent_desc, 0, 64, testIdentity());
    spec.case_rng_seed = 7;
    try spec.writeToFile(std.testing.io, tmp.dir, "topology.spec");
    const read_back = try topology_spec.TopologySpec.readFromFile(std.testing.io, tmp.dir, "topology.spec");
    var child_tiles: [topology_spec.max_tiles]tile_mod.TileDescriptor = undefined;
    var child_channels: [topology_spec.max_channels]link_mod.Channel = undefined;
    var child = try build(std.testing.allocator, read_back.toTopology(&child_tiles, &child_channels), "wkinvest", .{
        .metric_port = read_back.metric_port,
        .event_count = read_back.event_count,
        .case_seed = read_back.case_rng_seed,
        .identity = read_back.identity,
    });
    // The child's tiles take the run identity from the spec alone.
    try std.testing.expectEqualDeep(testIdentity(), read_back.identity);
    defer child.deinit(std.testing.allocator);

    // topoObjOffset and topoObjFootprint take a tile index: the tile's object.
    for (0..parent.tile_infos.len) |i| {
        try std.testing.expectEqual(c_abi.topob.topoObjOffset(parent.topo, i), c_abi.topob.topoObjOffset(child.topo, i));
        try std.testing.expectEqual(c_abi.topob.topoObjFootprint(parent.topo, i), c_abi.topob.topoObjFootprint(child.topo, i));
    }
}

test "build rejects kind ids that disagree with Firedancer registration order" {
    const tiles = [_]tile_mod.TileDescriptor{
        .{ .id = 0, .name = tile_ids.tkmodl, .kind_id = 1 },
        .{ .id = 1, .name = tile_ids.tkmodl, .kind_id = 0 },
    };
    const topo_desc = topology.Topology{ .tiles = &tiles, .channels = &.{} };
    try std.testing.expectError(error.TileKindIdMismatch, build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity() }));
}

test "build creates one audit watermark shared by tkaudt (writer) and tkagnt (reader)" {
    var tiles: [max_model_cnt + 4]tile_mod.TileDescriptor = undefined;
    var channels: [1 + 3 * max_model_cnt]link_mod.Channel = undefined;
    const topo_desc = try modelGraph(2, false, &tiles, &channels);

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    const obj = c_abi.topob.topoAuditWatermarkObj(built.topo);
    try std.testing.expect(obj != c_abi.topob.not_found);
    try std.testing.expectEqual(obj, built.audit_watermark_obj_id);
    // The object lives in the app workspace beside the links and CNCs.
    try std.testing.expectEqual(built.wksp_idx, c_abi.topob.topoObjWkspId(built.topo, obj));
}

test "build creates no audit watermark without a tkagnt" {
    const tiles = [_]tile_mod.TileDescriptor{
        testTile(0, tile_ids.tkings.slice()),
        testTile(1, tile_ids.tkaudt.slice()),
    };
    const channels = [_]link_mod.Channel{.{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128 }};
    const topo_desc = topology.Topology{ .tiles = &tiles, .channels = &channels };

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity() });
    defer built.deinit(std.testing.allocator);

    try std.testing.expectEqual(c_abi.topob.not_found, c_abi.topob.topoAuditWatermarkObj(built.topo));
    try std.testing.expectEqual(c_abi.topob.not_found, built.audit_watermark_obj_id);
}

test "build gives parent and child the same audit watermark layout" {
    var tiles: [max_model_cnt + 4]tile_mod.TileDescriptor = undefined;
    var channels: [1 + 3 * max_model_cnt]link_mod.Channel = undefined;
    const topo_desc = try modelGraph(3, true, &tiles, &channels);
    var parent = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091, .event_count = 4 });
    defer parent.deinit(std.testing.allocator);
    var child = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091, .event_count = 4 });
    defer child.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        c_abi.topob.topoObjOffset(parent.topo, parent.audit_watermark_obj_id),
        c_abi.topob.topoObjOffset(child.topo, child.audit_watermark_obj_id),
    );
}

// ---------------------------------------------------------------------------
// Link reliability — the diagnostic fan-in links are unreliable consumers
// (plans/v2.10-s14-tkdiag-fan-in.md, "Resolved Design" 1)
// ---------------------------------------------------------------------------

/// tkings(0) tknorm(1) tkdedu(2) tkpoly(3) tkaudt(4) metric(5) tkdiag(6): the
/// four reliable pipeline links, then one lossy diagnostic link from each
/// pipeline tile into tkdiag. Diagnostic links are appended after the pipeline
/// links, so each producer's diagnostic output is its last output.
fn fanInTopology(tiles: *[7]tile_mod.TileDescriptor, channels: *[9]link_mod.Channel) !topology.Topology {
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    const names = [_]tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.metric, tile_ids.tkdiag };
    for (names, 0..) |name, i| tiles[i] = .{ .id = i, .name = name };
    for (0..4) |i| {
        channels[i] = .{ .src_idx = @intCast(i), .dst_idx = @intCast(i + 1), .depth = 64, .mtu = 128, .reliability = .reliable, .workspace_name = wksp };
    }
    for (0..5) |i| {
        channels[4 + i] = .{ .src_idx = @intCast(i), .dst_idx = 6, .depth = 64, .mtu = 128, .reliability = .lossy, .workspace_name = wksp };
    }
    return .{ .tiles = tiles, .channels = channels };
}

fn tileByName(built: *const BuiltTopo, id: tile.TileId) usize {
    var buf: [8]u8 = undefined;
    return c_abi.topob.topoFindTile(built.topo, util.toZ(&buf, id.slice()), 0);
}

test "build wires a lossy channel as an unreliable consumer and a reliable channel as a reliable one" {
    var tiles: [7]tile_mod.TileDescriptor = undefined;
    var channels: [9]link_mod.Channel = undefined;
    const topo_desc = try fanInTopology(&tiles, &channels);

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    // tkdiag: five inputs, every one unreliable, none of them an output of its own.
    const diag = tileByName(&built, tile_ids.tkdiag);
    try std.testing.expect(diag != c_abi.topob.not_found);
    try std.testing.expectEqual(@as(usize, 5), c_abi.topob.topoTileInputCount(built.topo, diag));
    try std.testing.expectEqual(@as(usize, 0), c_abi.topob.topoTileOutputCount(built.topo, diag));
    for (0..5) |i| try std.testing.expect(!c_abi.topob.topoTileInReliable(built.topo, diag, i));

    // The pipeline stays reliable: tknorm's one input comes from tkings.
    const norm = tileByName(&built, tile_ids.tknorm);
    try std.testing.expectEqual(@as(usize, 1), c_abi.topob.topoTileInputCount(built.topo, norm));
    try std.testing.expect(c_abi.topob.topoTileInReliable(built.topo, norm, 0));
    const audit = tileByName(&built, tile_ids.tkaudt);
    try std.testing.expect(c_abi.topob.topoTileInReliable(built.topo, audit, 0));
}

test "build gives each diagnostic producer its diagnostic link as its last output" {
    var tiles: [7]tile_mod.TileDescriptor = undefined;
    var channels: [9]link_mod.Channel = undefined;
    const topo_desc = try fanInTopology(&tiles, &channels);

    var built = try build(std.testing.allocator, topo_desc, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    // Pipeline output plus the diagnostic output, except the sink.
    const expected_out = [_]struct { id: tile.TileId, out: usize }{
        .{ .id = tile_ids.tkings, .out = 2 },
        .{ .id = tile_ids.tknorm, .out = 2 },
        .{ .id = tile_ids.tkdedu, .out = 2 },
        .{ .id = tile_ids.tkpoly, .out = 2 },
        .{ .id = tile_ids.tkaudt, .out = 1 },
    };
    for (expected_out) |e| {
        const idx = tileByName(&built, e.id);
        try std.testing.expectEqual(e.out, c_abi.topob.topoTileOutputCount(built.topo, idx));
    }
    // The metric tile still observes every link, the diagnostic ones included.
    try std.testing.expectEqual(@as(usize, 9), c_abi.topob.topoTileInputCount(built.topo, built.tileIdxById(tile_ids.metric)));
}

// ---------------------------------------------------------------------------
// tkdiag observes every tile, as Firedancer's diag tile does
// ---------------------------------------------------------------------------

test "build lets tkdiag reach every other tile's metrics region and tkrepl's CNC" {
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    const names = [_]tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkaudt, tile_ids.tkrepl, tile_ids.metric, tile_ids.tkdiag };
    var tiles: [names.len]tile_mod.TileDescriptor = undefined;
    for (names, 0..) |name, i| tiles[i] = .{ .id = i, .name = name };
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128, .workspace_name = wksp },
    };
    var built = try build(std.testing.allocator, .{ .tiles = &tiles, .channels = &channels }, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    const diag = tileByName(&built, tile_ids.tkdiag);
    try std.testing.expect(diag != c_abi.topob.not_found);
    for ([_]tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkaudt, tile_ids.tkrepl, tile_ids.metric }) |other| {
        const idx = tileByName(&built, other);
        try std.testing.expect(idx != c_abi.topob.not_found);
        const metrics_obj = c_abi.topob.topoTileMetricsObjId(built.topo, idx);
        try std.testing.expect(c_abi.topob.topoTileUsesObj(built.topo, diag, metrics_obj));
    }
    // tkdiag also reads tkrepl's CNC for the replay result.
    const repl = tileByName(&built, tile_ids.tkrepl);
    try std.testing.expect(c_abi.topob.topoTileUsesObj(built.topo, diag, built.cnc_obj_id[repl]));
    // And only tkrepl's: a CNC is a tile's own control surface.
    const norm = tileByName(&built, tile_ids.tknorm);
    try std.testing.expect(!c_abi.topob.topoTileUsesObj(built.topo, diag, built.cnc_obj_id[norm]));
}

test "build without tkdiag adds no cross-tile access" {
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    const names = [_]tile.TileId{ tile_ids.tkings, tile_ids.tkaudt, tile_ids.metric };
    var tiles: [names.len]tile_mod.TileDescriptor = undefined;
    for (names, 0..) |name, i| tiles[i] = .{ .id = i, .name = name };
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128, .workspace_name = wksp },
    };
    var built = try build(std.testing.allocator, .{ .tiles = &tiles, .channels = &channels }, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);
    const ings = tileByName(&built, tile_ids.tkings);
    const audt = tileByName(&built, tile_ids.tkaudt);
    try std.testing.expect(!c_abi.topob.topoTileUsesObj(built.topo, ings, c_abi.topob.topoTileMetricsObjId(built.topo, audt)));
}

// ---------------------------------------------------------------------------
// Park/wake objects: one per tile, owner and producers use them writable
// ---------------------------------------------------------------------------

test "every tile has a wake object in the app workspace, used writable by its owner" {
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    const names = [_]tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.metric };
    var tiles: [names.len]tile_mod.TileDescriptor = undefined;
    for (names, 0..) |name, i| tiles[i] = .{ .id = i, .name = name };
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 2, .dst_idx = 3, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 3, .dst_idx = 4, .depth = 64, .mtu = 128, .workspace_name = wksp },
    };
    var built = try build(std.testing.allocator, .{ .tiles = &tiles, .channels = &channels }, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    // Every tile records exactly one wake object under its props key, the
    // object lives in the app workspace beside the tile's CNC, and its owner
    // uses it writable (it parks on it). No two tiles share a wake object.
    var prev: ?usize = null;
    for (names) |name| {
        const fd_idx = tileByName(&built, name);
        try std.testing.expect(fd_idx != c_abi.topob.not_found);
        const wake_obj = c_abi.topob.topoWakeObj(built.topo, fd_idx);
        try std.testing.expect(wake_obj != c_abi.topob.not_found);
        if (prev) |p| try std.testing.expect(p != wake_obj);
        prev = wake_obj;
        try std.testing.expectEqual(built.wksp_idx, c_abi.topob.topoObjWkspId(built.topo, wake_obj));
        try std.testing.expectEqual(c_abi.topob.shmem_join_mode_read_write, c_abi.topob.topoTileUsesObjMode(built.topo, fd_idx, wake_obj));
    }
}

test "every producer of a tile's input links uses that tile's wake object writable" {
    const wksp = try link_mod.WorkspaceName.parse("wkinvest");
    const names = [_]tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.metric };
    var tiles: [names.len]tile_mod.TileDescriptor = undefined;
    for (names, 0..) |name, i| tiles[i] = .{ .id = i, .name = name };
    const channels = [_]link_mod.Channel{
        .{ .src_idx = 0, .dst_idx = 1, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 1, .dst_idx = 2, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 2, .dst_idx = 3, .depth = 64, .mtu = 128, .workspace_name = wksp },
        .{ .src_idx = 3, .dst_idx = 4, .depth = 64, .mtu = 128, .workspace_name = wksp },
    };
    var built = try build(std.testing.allocator, .{ .tiles = &tiles, .channels = &channels }, "wkinvest", .{ .identity = testIdentity(), .metric_port = 9091 });
    defer built.deinit(std.testing.allocator);

    // Each producer uses the destination's wake object writable, since it rings
    // the owner's seq when it publishes.
    for (channels) |ch| {
        const src = tileByName(&built, names[ch.src_idx]);
        const dst = tileByName(&built, names[ch.dst_idx]);
        const dst_wake = c_abi.topob.topoWakeObj(built.topo, dst);
        try std.testing.expectEqual(c_abi.topob.shmem_join_mode_read_write, c_abi.topob.topoTileUsesObjMode(built.topo, src, dst_wake));
    }

    // The link observer (metric) observes every channel it is not already the
    // destination of, so every producer also uses the observer's wake writable.
    const metric = tileByName(&built, tile_ids.metric);
    const metric_wake = c_abi.topob.topoWakeObj(built.topo, metric);
    try std.testing.expect(metric_wake != c_abi.topob.not_found);
    for (channels) |ch| {
        const src = tileByName(&built, names[ch.src_idx]);
        const dst = tileByName(&built, names[ch.dst_idx]);
        if (dst == metric) continue;
        try std.testing.expectEqual(c_abi.topob.shmem_join_mode_read_write, c_abi.topob.topoTileUsesObjMode(built.topo, src, metric_wake));
    }
}
