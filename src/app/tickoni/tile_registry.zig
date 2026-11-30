/// v2.14.S8.T1: single source of truth for tile id -> behavior. Before this
/// file, tile identity was independently mapped in several places: supervisor's
/// spawn (position-indexed), supervisor's snapshotProcessMetrics
/// (string-matched), and process.zig's counter indices
/// (positionally assumed, unowned).
///
/// This registry follows Firedancer's TILES[] + one-dispatcher pattern: one
/// array of TileEntry, looked up by TileId, that owns a tile's counter
/// schema and link cardinality. Consumers look up tile identity here.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const tile_ids = rt.tile_ids;

/// Named meaning of a cnc app-region counter index, so supervisor.zig's
/// snapshotProcessMetrics can read counters without knowing per-tile which
/// index means what. See tiles/payment_pipeline/process.zig's
/// rt.cnc_counters.appCounterWrite call sites for where each index is
/// written. Observer tiles (tkrepl, metric, tkdiag) use additional fields
/// for process visibility.
pub const CounterField = enum {
    /// tkgate: events forwarded to tkings.
    api_published,
    /// tkgate: fragments dropped for their wire shape.
    api_wire_invalid,
    produced,
    /// tkings: fragments dropped for their framing.
    ingest_invalid,
    normalized,
    invalid,
    duplicates,
    allowed,
    denied,
    /// tkpoly: policy update events applied, and denied (by role or state).
    policy_updates_applied,
    policy_updates_denied,
    /// tkpoly gauges: the payment policy it holds. The version increments on
    /// each applied change, for any currency. policy_limit_cents has one entry
    /// per currency (its `lane` is the currency index) and is 0 while that
    /// currency has no policy.
    policy_limit_cents,
    policy_version,
    audited,
    // Observer tile counters
    replay_checked,
    replay_match,
    metric_snapshots,
    diag_crashed_tile,
    diag_sandbox_failures,
    // tkdiag fan-in counters (tk_diag_stem.c)
    diag_tiles_reporting,
    diag_fragments_accepted,
    diag_fragments_rejected,
    // tkagnt agent-worker counters
    agent_dispatched,
    agent_results,
    agent_denied,
    agent_tokens,
    agent_embeddings,
    /// tkcase: event fragments forwarded, summed over its tkpoly and tkdisp
    /// outputs (two per event).
    forwarded,
    /// tkdisp: agent requests sent to tkagnt.
    dispatch_scheduled,
    /// tktool and tkadpt (tk_pass_stem.c): input fragments consumed, one
    /// field per tile so the two placeholders are never summed together.
    tool_consumed,
    adapter_consumed,
    // Index 2 on the metric tile's CNC app-region holds boot_ts
    // written by tk_metric_run after CNC join. Supervisor reads it via
    // metric_boot_timestamp to verify unprivileged_init ran.
    metric_boot_timestamp,
};

pub const CounterSchemaEntry = struct {
    idx: u8,
    field: CounterField,
    /// For a per-currency field (policy_limit_cents): the currency index
    /// (c_abi.currency.Currency.index). 0 for every other field.
    lane: u8 = 0,
};

/// tkpoly's slots (tk_cnc_app.h): its counters, the version, and one limit
/// gauge per supported currency, so a new currency needs no edit here.
const tkpoly_counters: []const CounterSchemaEntry = blk: {
    const slot = c_abi.tkpoly;
    const n_currency = c_abi.currency.count;
    var out: [5 + n_currency]CounterSchemaEntry = undefined;
    out[0] = .{ .idx = slot.cnc_slot_allowed, .field = .allowed };
    out[1] = .{ .idx = slot.cnc_slot_denied, .field = .denied };
    out[2] = .{ .idx = slot.cnc_slot_updates_applied, .field = .policy_updates_applied };
    out[3] = .{ .idx = slot.cnc_slot_updates_denied, .field = .policy_updates_denied };
    out[4] = .{ .idx = slot.cnc_slot_policy_version, .field = .policy_version };
    for (c_abi.currency.all, 0..) |cur, i| {
        out[5 + i] = .{ .idx = slot.cnc_slot_limit0 + cur.index(), .field = .policy_limit_cents, .lane = @intCast(cur.index()) };
    }
    const final = out;
    break :blk &final;
};

/// A tile's part in the diagnostic fan-in (plans/v2.10-s14-tkdiag-fan-in.md).
/// A `producer` may have one extra, optional output link to tkdiag, which is
/// not part of its pipeline link count (`in_cnt`/`out_cnt`); the `collector`
/// (tkdiag) takes one such link from each producer and has no pipeline link.
pub const DiagRole = enum { none, producer, collector };

pub const TileEntry = struct {
    id: rt.tile.TileId,
    counters: []const CounterSchemaEntry = &.{},
    /// Expected link cardinality (v2.14.S8 registry responsibility).
    /// v2.14.S8.T2 wires these into real validation: validate(topo) below
    /// fails closed if a topology's actual per-tile channel count for this
    /// id doesn't match.
    in_cnt: u8 = 0,
    out_cnt: u8 = 0,
    /// Number of processes of this tile type a topology may configure, each
    /// with a distinct compact `kind_id` (Topology.validateIdentities). Only
    /// tkmodl is multi-instance; its per-instance link shape (in_cnt/out_cnt)
    /// is checked for each descriptor separately.
    max_instances: u8 = 1,
    /// How the expected link counts follow from the configured tkmodl
    /// instances. `.fixed` uses in_cnt/out_cnt as written.
    cardinality: Cardinality = .fixed,
    /// Role in the diagnostic fan-in. Links to and from tkdiag are validated
    /// separately from `in_cnt`/`out_cnt`; see `validate`.
    diag: DiagRole = .none,
};

/// Link-count rule for a tile whose links depend on how many tkmodl instances a
/// topology configures (N).
pub const Cardinality = enum {
    /// in_cnt / out_cnt as written.
    fixed,
    /// tkaudt: one model-audit link per tkmodl plus one agent-audit link per
    /// tkagnt, one idle link per tktool and tkadpt, the payment chain's link
    /// from each tkpoly, the case-audit link from each tkcase, and the
    /// replay-result link from tkrepl when it has a capsule to replay
    /// (`replayLinks`); with no tkmodl, `in_cnt` (the payment-pipeline chain
    /// end).
    audit_fan_in,
    /// tknorm/tkdedu carry a direct rejection link to tkaudt when another
    /// spine tile consumes their accepted events; tkpoly may also feed tkdisp.
    spine_fan,
    /// tkcase: `in_cnt` inputs; `out_cnt` outputs plus the capsule link to
    /// each tkrepl.
    case_fan,
    /// tkrepl: the replay side-channel, `replayLinks` inputs (the capsule from
    /// tkcase) and as many outputs (the verdict to tkaudt); none in a topology
    /// without tkcase.
    replay,
    /// tkagnt: one request input plus one result input per tkmodl; one request
    /// output per tkmodl plus the audit and terminal-result outputs, and one idle
    /// output to each tktool.
    agent_fan,
};

/// The tile a topology's externally fed link enters: tkgate when the topology
/// has one, otherwise tkings.
pub fn ingressTile(topo: rt.topology.Topology) rt.tile.TileId {
    for (topo.tiles) |t| {
        if (t.name.eql(tile_ids.tkgate)) return tile_ids.tkgate;
    }
    return tile_ids.tkings;
}

fn id(comptime s: []const u8) rt.tile.TileId {
    return tile_ids.lookup(s) orelse unreachable;
}

// ---------------------------------------------------------------------------
// Registry.
// ---------------------------------------------------------------------------

/// Supported Phase 0 tiles. A configured topology may contain a subset in
/// any order; launch and validation look up entries by tile identity.
pub const entries = [_]TileEntry{
    .{
        .id = tile_ids.tkings,
        // Its one input is its only source: tkgate's output where the topology
        // has tkgate, otherwise a link fed from outside the tile graph (a test
        // harness, later tkrepl).
        .counters = &.{ .{ .idx = 0, .field = .produced }, .{ .idx = 1, .field = .ingest_invalid } },
        .in_cnt = 1,
        .out_cnt = 1,
        .diag = .producer,
    },
    // tknorm migrated to fd_stem tile — lifecycle owned by
    // TK_NORM_RUN's privileged_init / stem_run.
    .{
        .id = tile_ids.tknorm,
        .counters = &.{ .{ .idx = 0, .field = .normalized }, .{ .idx = 1, .field = .invalid } },
        .in_cnt = 1,
        .out_cnt = 1,
        .cardinality = .spine_fan,
        .diag = .producer,
    },
    // tkdedu migrated to fd_stem tile — lifecycle owned by
    // TK_DEDU_RUN's privileged_init / stem_run.
    .{
        .id = tile_ids.tkdedu,
        .counters = &.{.{ .idx = 0, .field = .duplicates }},
        .in_cnt = 1,
        .out_cnt = 1,
        .cardinality = .spine_fan,
        .diag = .producer,
    },
    .{
        .id = tile_ids.tkpoly,
        .counters = tkpoly_counters,
        .in_cnt = 1,
        .out_cnt = 1,
        .cardinality = .spine_fan,
        .diag = .producer,
    },
    // tkaudt migrated to fd_stem tile (Phase 4.1) — lifecycle owned by
    // TK_AUDIT_RUN's privileged_init / stem_run.
    .{
        .id = tile_ids.tkaudt,
        .counters = &.{.{ .idx = 0, .field = .audited }},
        .in_cnt = 1,
        .cardinality = .audit_fan_in,
        .diag = .producer,
    },
    // tkrepl: the replay side-channel (tk_repl_stem.c). Where the topology has
    // tkcase, one input (the case capsule tkcase streams it) and one output
    // (the replay verdict, RECORD_REPLAY_RESULT, to tkaudt); otherwise no link,
    // and it stops on CNC HALT. Slots 0/1 are replay_checked and replay_match,
    // which tkdiag also reads.
    .{
        .id = tile_ids.tkrepl,
        .counters = &.{ .{ .idx = 0, .field = .replay_checked }, .{ .idx = 1, .field = .replay_match } },
        .cardinality = .replay,
    },
    // metric: fd_stem tile — delegates to fd_metric_tile.c's stem loop via
    // tk_metric_run → fd_tile_metric.run. No pipeline links (observer only).
    // Slot 1 is unused: the tile has no output link, so it can never be
    // back-pressured, and a counter that can only read 0 is not published.
    .{
        .id = tile_ids.metric,
        .counters = &.{
            .{ .idx = 0, .field = .metric_snapshots },
            .{ .idx = 2, .field = .metric_boot_timestamp },
        },
        .in_cnt = 0,
        .out_cnt = 0,
    },
    // tkdiag migrated to fd_stem tile — lifecycle owned by
    // TK_DIAG_RUN's privileged_init / stem_run. The diagnostic collector:
    // no pipeline link and no output;
    // its inputs are the unreliable diagnostic links of the diagnostic
    // producers (DiagRole), when the topology wires them. tk_diag_stem.c is the
    // sole writer of these five slots. Slot 0 counts the tiles that died
    // abnormally or reported a fatal fault (the supervisor's diag_crash_count);
    // slot 1 those that died before they ran. The field names predate the
    // fan-in.
    .{
        .id = tile_ids.tkdiag,
        .counters = &.{
            .{ .idx = 0, .field = .diag_crashed_tile },
            .{ .idx = 1, .field = .diag_sandbox_failures },
            .{ .idx = 2, .field = .diag_tiles_reporting },
            .{ .idx = 3, .field = .diag_fragments_accepted },
            .{ .idx = 4, .field = .diag_fragments_rejected },
        },
        .diag = .collector,
    },
    // tkmodl: fd_stem tile, fixture/replay only (no provider I/O). One request
    // link in; an audit link (tkaudt) and a result link (tkagnt) out.
    // Slots 0/1 are allowed (served from a captured result) and denied.
    .{
        .id = tile_ids.tkmodl,
        .counters = &.{ .{ .idx = 0, .field = .allowed }, .{ .idx = 1, .field = .denied } },
        .in_cnt = 1,
        .out_cnt = 2,
        .max_instances = rt.model_tier.max_model_instances,
        .diag = .producer,
    },
    // tkagnt: the agent worker. One agent-request input and one result input
    // per configured tkmodl; one request output per tkmodl plus the audit
    // (tkaudt) and terminal-result (tkdisp) outputs. Its counters are written
    // by the tile; slots follow tk_agent_stem.c.
    .{
        .id = tile_ids.tkagnt,
        .counters = &.{
            .{ .idx = 0, .field = .agent_dispatched },
            .{ .idx = 1, .field = .agent_results },
            .{ .idx = 2, .field = .agent_denied },
            .{ .idx = 3, .field = .agent_tokens },
            .{ .idx = 4, .field = .agent_embeddings },
        },
        .cardinality = .agent_fan,
        .diag = .producer,
    },
    // tkdisp: the agent dispatch scheduler. The event link from tkcase and
    // tkagnt's terminal results in; the agent request link to tkagnt out. Its
    // committed results are read from scratch; slot 0 is the count of agent
    // requests it has sent.
    .{
        .id = tile_ids.tkdisp,
        .counters = &.{.{ .idx = 0, .field = .dispatch_scheduled }},
        .in_cnt = 2,
        .out_cnt = 1,
        .diag = .producer,
    },
    // tkcase: the case router (tk_case_stem.c). One event input from tkdedu;
    // outputs to tkpoly and tkdisp (every event, stamped with the run's case
    // id), to tkaudt (the case creation and completion records) and, where the
    // topology has tkrepl, to tkrepl (the case capsule). Slot 0 is the
    // forwarded event fragment count (tkpoly and tkdisp).
    .{
        .id = tile_ids.tkcase,
        .counters = &.{.{ .idx = 0, .field = .forwarded }},
        .in_cnt = 1,
        .out_cnt = 2,
        .cardinality = .case_fan,
        .diag = .producer,
    },
    // tktool and tkadpt: config-driven placeholders of the full workflow
    // (tk_pass_stem.c). They carry no tool or adapter logic: idle bounded
    // consumers. Nothing is published on their audit links. Slot 0 is the
    // count of input fragments consumed.
    .{
        .id = tile_ids.tktool,
        .counters = &.{.{ .idx = 0, .field = .tool_consumed }},
        .in_cnt = 1,
        .out_cnt = 2,
    },
    .{
        .id = tile_ids.tkadpt,
        .counters = &.{.{ .idx = 0, .field = .adapter_consumed }},
        .in_cnt = 1,
        .out_cnt = 1,
    },
    // tkgate: the API tile in front of tkings. Its one input comes from the
    // terminal tile (fed from outside the tile graph until that tile exists);
    // its one output is tkings's input, a reliable link.
    .{
        .id = tile_ids.tkgate,
        .counters = &.{ .{ .idx = 0, .field = .api_published }, .{ .idx = 1, .field = .api_wire_invalid } },
        .in_cnt = 1,
        .out_cnt = 1,
        .diag = .producer,
    },
};

pub fn findById(tile_id: rt.tile.TileId) ?*const TileEntry {
    for (&entries) |*e| {
        if (e.id.eql(tile_id)) return e;
    }
    return null;
}

fn countTilesNamed(topo: rt.topology.Topology, name: rt.tile.TileId) usize {
    var n: usize = 0;
    for (topo.tiles) |t| {
        if (t.name.eql(name)) n += 1;
    }
    return n;
}

/// Links of the replay side-channel: tkcase -> tkrepl and tkrepl -> tkaudt
/// each, when the topology has both tkcase and tkrepl (one of each at most).
pub fn replayLinks(topo: rt.topology.Topology) usize {
    return @min(countTilesNamed(topo, tile_ids.tkcase), countTilesNamed(topo, tile_ids.tkrepl));
}

fn spineAuditInputs(topo: rt.topology.Topology) usize {
    const norm = countTilesNamed(topo, tile_ids.tknorm);
    const dedu = countTilesNamed(topo, tile_ids.tkdedu);
    if (countTilesNamed(topo, tile_ids.tkpoly) > 0) return 1 + norm + dedu;
    if (dedu > 0) return 1 + norm;
    if (norm > 0 or countTilesNamed(topo, tile_ids.tkings) > 0) return 1;
    return 0;
}

/// Inbound links this entry expects for one descriptor of the topology.
pub fn expectedInCnt(entry: *const TileEntry, topo: rt.topology.Topology) usize {
    const models = countTilesNamed(topo, tile_ids.tkmodl);
    return switch (entry.cardinality) {
        .fixed, .case_fan, .spine_fan => entry.in_cnt,
        .audit_fan_in => @max(entry.in_cnt, models + countTilesNamed(topo, tile_ids.tkagnt) +
            countTilesNamed(topo, tile_ids.tktool) + countTilesNamed(topo, tile_ids.tkadpt) +
            countTilesNamed(topo, tile_ids.tkcase) + replayLinks(topo) + spineAuditInputs(topo)),
        .agent_fan => 1 + models,
        .replay => replayLinks(topo),
    };
}

/// Outbound links this entry expects for one descriptor of the topology.
pub fn expectedOutCnt(entry: *const TileEntry, topo: rt.topology.Topology) usize {
    return switch (entry.cardinality) {
        .fixed, .audit_fan_in => entry.out_cnt,
        .spine_fan => if (entry.id.eql(tile_ids.tknorm))
            1 + @as(usize, @intFromBool(countTilesNamed(topo, tile_ids.tkdedu) > 0))
        else if (entry.id.eql(tile_ids.tkdedu))
            1 + @as(usize, @intFromBool(countTilesNamed(topo, tile_ids.tkcase) > 0 or countTilesNamed(topo, tile_ids.tkpoly) > 0))
        else
            1 + @as(usize, @intFromBool(countTilesNamed(topo, tile_ids.tkdisp) > 0)),
        .agent_fan => countTilesNamed(topo, tile_ids.tkmodl) + 2 + countTilesNamed(topo, tile_ids.tktool),
        .case_fan => entry.out_cnt + countTilesNamed(topo, tile_ids.tkrepl),
        .replay => replayLinks(topo),
    };
}

/// Checks tile registration and instance identity: every tile is registered,
/// only tiles with `max_instances > 1` repeat, and repeated tiles carry
/// distinct compact `kind_id`s in descriptor order.
pub fn validateInstances(topo: rt.topology.Topology) !void {
    for (topo.tiles) |t| {
        const entry = findById(t.name) orelse return error.UnregisteredTopologyTile;
        const instances = countTilesNamed(topo, t.name);
        if (instances > entry.max_instances) {
            return if (entry.max_instances == 1) error.DuplicateTopologyTile else error.TooManyTileInstances;
        }
    }
    try topo.validateIdentities();
}

/// Validates each configured tile against its registry entry and link shape.
/// The registry can contain tiles absent from a particular topology.
///
/// Diagnostic links (channels whose destination is tkdiag) are checked apart
/// from the pipeline cardinality: they must come from a `.producer` tile, at
/// most one per producer, be `.lossy` so a slow tkdiag can never backpressure
/// the event path, and be the producer's last output so a process tile finds it
/// at a fixed position. tkdiag's own input count is whatever diagnostic links
/// the topology wires, so only its pipeline links and outputs are compared.
///
/// A link fed from outside the tile graph (`rt.link.external_src`) may enter
/// only the topology's ingress boundary: tkgate where the topology has tkgate,
/// otherwise tkings. That tile's one input it then is.
pub fn validate(topo: rt.topology.Topology) !void {
    try validateInstances(topo);
    const ingress = ingressTile(topo);
    for (topo.channels) |ch| {
        if (ch.hasProducerTile()) continue;
        if (ch.dst_idx >= topo.tiles.len or !topo.tiles[ch.dst_idx].name.eql(ingress)) return error.ExternalLinkNotIngest;
    }
    for (topo.tiles, 0..) |t, i| {
        const entry = findById(t.name).?;
        var in_cnt: usize = 0;
        var out_cnt: usize = 0;
        var diag_out_cnt: usize = 0;
        var last_pipeline_out: ?usize = null;
        var diag_out_pos: usize = 0;
        for (topo.channels, 0..) |ch, ch_idx| {
            if (ch.dst_idx >= topo.tiles.len) return error.LinkCardinalityMismatch;
            const to_diag = topo.tiles[ch.dst_idx].name.eql(tile_ids.tkdiag);
            if (to_diag and ch.reliability != .lossy) return error.DiagLinkMustBeLossy;
            if (ch.dst_idx == i and !to_diag) in_cnt += 1;
            if (ch.src_idx == i) {
                if (to_diag) {
                    diag_out_cnt += 1;
                    diag_out_pos = ch_idx;
                } else {
                    out_cnt += 1;
                    last_pipeline_out = ch_idx;
                }
            }
        }
        const in_expected = expectedInCnt(entry, topo);
        const out_expected = expectedOutCnt(entry, topo);
        if (in_cnt != in_expected or out_cnt != out_expected) return error.LinkCardinalityMismatch;
        if (diag_out_cnt > 0 and (entry.diag != .producer or diag_out_cnt > 1)) return error.LinkCardinalityMismatch;
        if (last_pipeline_out) |pipeline_pos| {
            if (diag_out_cnt == 1 and diag_out_pos < pipeline_pos) return error.DiagLinkNotLast;
        }
    }
}

test {
    _ = @import("tile_registry_test.zig");
}
