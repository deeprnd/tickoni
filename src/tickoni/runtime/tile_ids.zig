/// Canonical TileId registry for all Tickoni tiles.
/// Eliminates scattered "tknorm" / "tkdedu" / "tkpoly" / etc. string
/// literals and [6]u8 constants across the codebase.
///
/// Naming convention: TileId.bytes is [6]u8. If the human-readable name
/// exceeds 6 characters, it is truncated (not padded). The 6-byte form is
/// the ground truth for wire/format purposes. For example:
///   • "tkgate" (6 chars) → "tkgate" (exactly fits)
///   • "tkbrok" (6 chars) → "tkbrok" (exactly fits)
///   • "tkbrokr" (7 chars) → "tkbrok" (truncated to 6)
/// Documentation may reference the human-readable form (e.g. "tkbrokr"),
/// but the TileId constant always uses the 6-byte form.
const std = @import("std");
const tile = @import("tile.zig");

/// Re-exported from tile.zig so callers use tile_ids.TileId everywhere.
pub const TileId = tile.TileId;

/// Ingress tile — receives raw financial events from external streams.
pub const tkings: tile.TileId = .{ .bytes = "tkings".* };
/// Normalization tile — canonicalizes source-specific payloads.
pub const tknorm: tile.TileId = .{ .bytes = "tknorm".* };
/// Deduplication tile — removes duplicates via idempotency keys.
pub const tkdedu: tile.TileId = .{ .bytes = "tkdedu".* };
/// Policy tile — checks capability envelopes against policy.
pub const tkpoly: tile.TileId = .{ .bytes = "tkpoly".* };
/// Audit tile — records append-only, hash-chained audit events.
pub const tkaudt: tile.TileId = .{ .bytes = "tkaudt".* };
/// Replay tile — replays from captured inputs with external effects disabled.
pub const tkrepl: tile.TileId = .{ .bytes = "tkrepl".* };
/// Case routing tile — creates deterministic case state.
pub const tkcase: tile.TileId = .{ .bytes = "tkcase".* };
/// Dispatch tile — schedules bounded agent runs.
pub const tkdisp: tile.TileId = .{ .bytes = "tkdisp".* };
/// Agent tile — runs bounded agents after event/case state is auditable.
pub const tkagnt: tile.TileId = .{ .bytes = "tkagnt".* };
/// Model access tile — governs LLM server and model-provider access.
pub const tkmodl: tile.TileId = .{ .bytes = "tkmodl".* };
/// Tool broker tile — normalizes model-native function calls.
pub const tktool: tile.TileId = .{ .bytes = "tktool".* };
/// Adapter tile — finance-native adapter reads and proposals.
pub const tkadpt: tile.TileId = .{ .bytes = "tkadpt".* };
/// Approved execution tile — privileged mutation paths.
pub const tkexec: tile.TileId = .{ .bytes = "tkexec".* };
/// Broker bridge tile — routes broker requests (place, cancel, query) to
/// per-account broker implementations (IBKR, Schwab, SnapTrade, …).
pub const tkbrok: tile.TileId = .{ .bytes = "tkbrok".* };
/// CaseOps gate tile — HTTP/WebSocket API for CaseOps.
pub const tkgate: tile.TileId = .{ .bytes = "tkgate".* };
/// Terminal tile — stamps session attribution before tkgate.
pub const tkterm: tile.TileId = .{ .bytes = "tkterm".* };
/// Metrics tile — collects and exposes runtime metrics.
pub const metric: tile.TileId = .{ .bytes = "metric".* };
/// Diagnostics tile — runtime diagnostics and health checks.
pub const tkdiag: tile.TileId = .{ .bytes = "tkdiag".* };
/// Portfolio tile — holds the portfolio and answers tkpoly's exposure queries.
pub const tkport: tile.TileId = .{ .bytes = "tkport".* };

/// All known tile IDs, ordered by Firedancer tile index.
pub const all: [19]tile.TileId = .{
    tkings, tknorm, tkdedu, tkpoly, tkaudt, tkrepl, tkcase, tkdisp,
    tkagnt, tkmodl, tktool, tkadpt, tkexec, tkbrok, tkgate, metric,
    tkdiag, tkport, tkterm,
};

/// Which end of the committed-audit watermark a tile holds.
pub const AuditWatermarkEnd = enum { none, writer, reader };

/// What a tile kind does to the topology around it beyond its own channels.
/// topo_build lays the topology out from these roles, so it names no tile;
/// tile_registry.zig's tests keep them consistent with the registry.
pub const Roles = struct {
    /// Lives in its own workspace and reads every channel it does not
    /// consume, as an unreliable input wired through a separate observer
    /// workspace, so it never flow-controls a producer (the metric tile).
    link_observer: bool = false,
    /// Joins every other tile's metrics region, as Firedancer's diag tile
    /// does (tkdiag).
    metrics_observer: bool = false,
    /// The metrics observer also reads this tile's CNC (tkrepl, whose CNC
    /// carries the replay result).
    cnc_read_by_metrics_observer: bool = false,
    /// The committed-audit watermark, one single-writer fseq: tkaudt writes
    /// it, tkagnt waits on it before publishing.
    audit_watermark: AuditWatermarkEnd = .none,
};

/// The roles of tile kind `id`; a tile with none takes part only through its
/// channels.
pub fn roles(id: tile.TileId) Roles {
    if (id.eql(metric)) return .{ .link_observer = true };
    if (id.eql(tkdiag)) return .{ .metrics_observer = true };
    if (id.eql(tkrepl)) return .{ .cnc_read_by_metrics_observer = true };
    if (id.eql(tkaudt)) return .{ .audit_watermark = .writer };
    if (id.eql(tkagnt)) return .{ .audit_watermark = .reader };
    return .{};
}

/// Lookup: returns the TileId for a name string, or null.
pub fn lookup(name: []const u8) ?tile.TileId {
    for (all) |id| {
        if (std.mem.eql(u8, id.slice(), name)) return id;
    }
    return null;
}

test "all tile IDs resolve from lookup" {
    for (all) |id| {
        const found = lookup(id.slice()) orelse unreachable;
        try std.testing.expect(found.eql(id));
    }
}

test "each observer and watermark role belongs to exactly one tile kind" {
    var link_observers: usize = 0;
    var metrics_observers: usize = 0;
    var writers: usize = 0;
    var readers: usize = 0;
    for (all) |id| {
        const r = roles(id);
        if (r.link_observer) link_observers += 1;
        if (r.metrics_observer) metrics_observers += 1;
        if (r.audit_watermark == .writer) writers += 1;
        if (r.audit_watermark == .reader) readers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), link_observers);
    try std.testing.expectEqual(@as(usize, 1), metrics_observers);
    try std.testing.expectEqual(@as(usize, 1), writers);
    try std.testing.expectEqual(@as(usize, 1), readers);
}

test "lookup returns null for unknown name" {
    try std.testing.expect(lookup("unknown") == null);
    try std.testing.expect(lookup("") == null);
}

test "lookup matches known tile names" {
    try std.testing.expect(lookup("tkings") != null);
    try std.testing.expect(lookup("tknorm") != null);
    try std.testing.expect(lookup("tkdedu") != null);
    try std.testing.expect(lookup("tkpoly") != null);
    try std.testing.expect(lookup("tkaudt") != null);
    try std.testing.expect(lookup("tkrepl") != null);
    try std.testing.expect(lookup("tkgate") != null);
    try std.testing.expect(lookup("metric") != null);
}
