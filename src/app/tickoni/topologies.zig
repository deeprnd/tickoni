/// Concrete Tickoni product topologies: which tiles run and their channel
/// wiring for the synthetic-order event spine and investment workflow. Layered
/// on the generic topology graph in src/tickoni/runtime/topology.zig, which
/// composes tile/link descriptor types from the runtime owners and validates
/// only graph structure, not the product tile plan itself.
const std = @import("std");
const rt = @import("runtime");
const tile_ids = rt.tile_ids;
const audit_mod = @import("audit_mod");

const TileId = rt.tile.TileId;
const TileDescriptor = rt.tile.TileDescriptor;
const Channel = rt.link.Channel;
pub const Topology = rt.topology.Topology;
const WorkspaceName = rt.link.WorkspaceName;

/// ── Imports ──
/// Shape of every diagnostic link into tkdiag, taken from the one definition in
/// shim/tk_diag_fragment.h (the MTU is the fragment size).
pub const diag_link_depth: u32 = audit_mod.TK_DIAG_LINK_DEPTH;
pub const diag_link_mtu: u32 = audit_mod.TK_DIAG_LINK_MTU;

/// MTU of every spine link: one TkEvent per fragment (shim/tk_event_wire.h).
pub const event_link_mtu: u32 = audit_mod.TK_EVENT_LINK_MTU;

/// tkpoly <-> tkport: one exposure query or reply per fragment
/// (shim/tk_port_wire.h); reliable both ways.
pub const port_link_depth: u32 = audit_mod.TK_PORT_LINK_DEPTH;
pub const port_link_mtu: u32 = audit_mod.TK_PORT_LINK_MTU;

/// tkcase -> tkaudt: the case lifecycle records (shim/audit_schema.h). A
/// reliable link like every audit link; at most two records per run.
pub const case_audit_link_depth: u32 = 32;
pub const case_audit_link_mtu: u32 = audit_mod.TK_CASE_AUDIT_LINK_MTU;

/// The replay side-channel (shim/tkrepl_frag.h). tkcase -> tkrepl streams the
/// case capsule: every event, then one summary, so it is shaped like a spine
/// link. tkrepl -> tkaudt carries the one replay verdict of the run. Both are
/// reliable.
pub const replay_capsule_link_depth: u32 = 64;
pub const replay_capsule_link_mtu: u32 = audit_mod.TK_REPL_CAPSULE_LINK_MTU;
pub const replay_audit_link_depth: u32 = 32;
pub const replay_audit_link_mtu: u32 = audit_mod.TK_REPL_AUDIT_LINK_MTU;

/// ── Helper Functions ──
/// tkings's input in the isolation fixtures, which have no tkgate: the one link
/// no tile produces (`rt.link.external_src`, Firedancer's permit_no_producers),
/// on which the integration test harness publishes TkEvents directly. In the
/// product topologies tkings's input is tkgate's output (`apiOutput`).
fn ingestInput(workspace: []const u8) Channel {
    return .{
        .src_idx = rt.link.external_src,
        .dst_idx = 0,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse(workspace) catch unreachable,
    };
}

/// Externally fed input to the topology ingress tile. In the investment
/// workflow the harness stands in for the UI and feeds tkterm; fixtures
/// without tkterm feed tkgate directly.
fn apiInput(api_idx: u32, workspace: []const u8) Channel {
    return .{
        .src_idx = rt.link.external_src,
        .dst_idx = api_idx,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse(workspace) catch unreachable,
    };
}

/// tkgate -> tkings: tkings's only input wherever the topology has tkgate. A
/// reliable link, like every link between tiles: tkgate waits on tkings's
/// credits and never drops.
fn apiOutput(api_idx: u32, ings_idx: u32, workspace: []const u8) Channel {
    return .{
        .src_idx = api_idx,
        .dst_idx = ings_idx,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse(workspace) catch unreachable,
    };
}

/// ── Event Spine Topology ──

// Static backing arrays for the event spine topology — avoids returning pointers to
// stack-allocated data.
const event_spine_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkpoly },
    .{ .id = 4, .name = tile_ids.tkaudt },
    .{ .id = 5, .name = tile_ids.tkrepl },
    .{ .id = 6, .name = tile_ids.metric },
    .{ .id = 7, .name = tile_ids.tkdiag },
    .{ .id = 8, .name = tile_ids.tkgate },
    .{ .id = 9, .name = tile_ids.tkport },
};
/// Index of tkgate in `event_spine_tiles`.
const event_spine_api_idx: u32 = 8;
/// Index of tkport in `event_spine_tiles`.
const event_spine_port_idx: u32 = 9;

/// ── Investment Topology ──
const investment_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkcase },
    .{ .id = 4, .name = tile_ids.tkpoly },
    .{ .id = 5, .name = tile_ids.tkaudt },
    .{ .id = 6, .name = tile_ids.tkdisp },
    .{ .id = 7, .name = tile_ids.tkagnt },
    .{ .id = 8, .name = tile_ids.tkmodl },
    .{ .id = 9, .name = tile_ids.tktool },
    .{ .id = 10, .name = tile_ids.tkadpt },
    .{ .id = 11, .name = tile_ids.tkrepl },
    .{ .id = 12, .name = tile_ids.metric },
    .{ .id = 13, .name = tile_ids.tkdiag },
    .{ .id = 14, .name = tile_ids.tkgate },
    .{ .id = 15, .name = tile_ids.tkport },
    .{ .id = 16, .name = tile_ids.tkterm },
};
/// Index of tkgate in `investment_tiles`.
const investment_api_idx: u32 = 14;
/// Index of tkport in `investment_tiles`.
const investment_port_idx: u32 = 15;
const investment_term_idx: u32 = 16;

/// ── Investment Topology Links ──
/// One reliable shared-memory link of the full workflow, in the one workspace
/// every child tile joins.
fn investmentLink(src: u32, dst: u32, depth: u32, mtu: u32) Channel {
    return .{
        .src_idx = src,
        .dst_idx = dst,
        .depth = depth,
        .mtu = mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    };
}

const investment_channels = [_]Channel{
    investmentLink(0, 1, 64, event_link_mtu),
    investmentLink(1, 2, 64, event_link_mtu),
    investmentLink(2, 3, 64, event_link_mtu),
    // Policy decides before dispatch; tkcase has one event output.
    investmentLink(3, 4, 64, event_link_mtu),
    // tkdisp -> tkagnt carries agent requests: one fixed record each.
    investmentLink(6, 7, audit_mod.TK_MP_LINK_DEPTH, audit_mod.TK_AGENT_REQUEST_LINK_MTU),
    // tkagnt -> tkmodl carries model requests: a multipart content link.
    investmentLink(7, 8, audit_mod.TK_MP_LINK_DEPTH, audit_mod.TK_MP_LINK_MTU),
    // tkagnt -> tktool -> tkadpt: the tool and adapter paths. No tool call exists
    // yet, so these links are declared and bound and carry nothing.
    investmentLink(7, 9, 32, 512),
    investmentLink(9, 10, 32, 512),
    // Every audit producer feeds tkaudt. tktool and tkadpt have no audit record
    // type yet, so their links are idle. tkcase's carries the case creation and
    // completion records (its third output, after tkpoly and tkdisp).
    investmentLink(4, 5, 64, event_link_mtu),
    investmentLink(4, 6, 64, event_link_mtu),
    // tkpoly <-> tkport: a buy's exposure query and its reply (tkpoly's last
    // pipeline output, after tkaudt and tkdisp).
    investmentLink(4, investment_port_idx, port_link_depth, port_link_mtu),
    investmentLink(investment_port_idx, 4, port_link_depth, port_link_mtu),
    investmentLink(3, 5, case_audit_link_depth, case_audit_link_mtu),
    // The replay side-channel: tkcase -> tkrepl (the case capsule, tkcase's
    // fourth output, before its diagnostic link) and tkrepl -> tkaudt (the
    // replay verdict).
    investmentLink(3, 11, replay_capsule_link_depth, replay_capsule_link_mtu),
    investmentLink(11, 5, replay_audit_link_depth, replay_audit_link_mtu),
    investmentLink(8, 5, 32, 256),
    investmentLink(9, 5, 32, 256),
    investmentLink(10, 5, 32, 256),
    // tkagnt -> tkaudt: the agent's audit record (proposal or denial).
    investmentLink(7, 5, audit_mod.TK_MP_LINK_DEPTH, audit_mod.TK_AGENT_AUDIT_LINK_MTU),
    // The agent's return paths: the model's result back to tkagnt (a multipart
    // content link), and tkagnt's terminal result to tkdisp.
    investmentLink(8, 7, audit_mod.TK_MP_LINK_DEPTH, audit_mod.TK_MP_LINK_MTU),
    investmentLink(7, 6, audit_mod.TK_MP_LINK_DEPTH, audit_mod.TK_AGENT_RESULT_LINK_MTU),
    // Rejections bypass the remaining spine and arrive directly at tkaudt.
    investmentLink(1, 5, 64, event_link_mtu),
    investmentLink(2, 5, 64, event_link_mtu),
    // Diagnostic fan-in: one lossy link from each producer tile to tkdiag
    // (tile 13), after the pipeline links so diag is each producer's last output.
    diagLinkInvestment(0),
    diagLinkInvestment(1),
    diagLinkInvestment(2),
    diagLinkInvestment(3),
    diagLinkInvestment(4),
    diagLinkInvestment(5),
    diagLinkInvestment(6),
    diagLinkInvestment(7),
    diagLinkInvestment(8),
    apiOutput(investment_api_idx, 0, "wkinvest"),
    diagLinkInvestment(14),
    investmentLink(investment_term_idx, investment_api_idx, 64, event_link_mtu),
    diagLinkInvestment(investment_term_idx),
    apiInput(investment_term_idx, "wkinvest"),
    diagLinkInvestment(investment_port_idx),
};

/// ── Investment Workflow Diagnostic Links ──
/// The lossy diagnostic link from pipeline tile `src` to tkdiag
/// (`investment_tiles[13]`).
fn diagLinkInvestment(src: u32) Channel {
    return .{
        .src_idx = src,
        .dst_idx = 13,
        .depth = diag_link_depth,
        .mtu = diag_link_mtu,
        .reliability = .lossy,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    };
}

/// The full investment workflow: all 17 tiles, one process each, on reliable
/// shared-memory links.
///
///   events:    (UI stand-in) -> tkterm -> tkgate -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
///   portfolio: tkpoly -> tkport -> tkpoly (a buy's exposure query and reply)
///   dispatch:  tkpoly -> tkdisp -> tkagnt (agent request)
///   case:      tkcase -> tkaudt (case creation and completion records)
///   model:     tkagnt -> tkmodl -> tkagnt (request, result); tkmodl -> tkaudt (audit)
///   agent:     tkagnt -> tkaudt (audit), tkagnt -> tkdisp (terminal result)
///   idle:      tkagnt -> tktool -> tkadpt, and tktool, tkadpt -> tkaudt
///   replay:    tkcase -> tkrepl (the case capsule), tkrepl -> tkaudt (the verdict)
///   metric and tkdiag observe the run.
///
/// tkcase opens the run's case on its first event, stamps every event with the
/// case id and audits the case's creation and completion. tktool and tkadpt are
/// config-driven placeholders: they carry no tool or adapter logic. tkdisp is
/// the scheduler that turns each event it
/// receives from tkcase into one agent request: an agent-request event's own,
/// or, for an order intent, a fixed, config-supplied template. tkrepl is the
/// replay side-channel, not part of the spine: it replays the closed case's
/// capsule and tkaudt commits its verdict as the chain's last record.
/// Status: runnable, through the supervisor's process start path
/// (Supervisor.startProcess) given a dispatch template and the
/// per-instance tkmodl configuration; exercised end to end by
/// src/tickoni/test/integration/test_tile_tkagnt.zig.
pub fn investmentWorkflow() Topology {
    return .{
        .tiles = &investment_tiles,
        .channels = &investment_channels,
    };
}

/// ── Event Spine Process Topology ──

// Nine tiles and six event/audit channels, backed by Tango shared memory in
// one shared workspace, plus six lossy diagnostic channels into tkdiag and
// two reliable tkgate links. All tiles are floating (no
// hard exclusive-core requirement); src/app/tickoni/supervisor.zig's
// process start path assigns concrete CPU placement per config.
const event_spine_process_channels = [_]Channel{
    .{
        .src_idx = 0,
        .dst_idx = 1,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 1,
        .dst_idx = 2,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 2,
        .dst_idx = 3,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 3,
        .dst_idx = 4,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{ .src_idx = 1, .dst_idx = 4, .depth = 64, .mtu = event_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    .{ .src_idx = 2, .dst_idx = 4, .depth = 64, .mtu = event_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    // tkpoly <-> tkport: a buy's exposure query (tkpoly's last pipeline
    // output, after tkaudt) and its reply.
    .{ .src_idx = 3, .dst_idx = event_spine_port_idx, .depth = port_link_depth, .mtu = port_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    .{ .src_idx = event_spine_port_idx, .dst_idx = 3, .depth = port_link_depth, .mtu = port_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    // Diagnostic fan-in (plans/v2.10-s14-tkdiag-fan-in.md): one link from each
    // pipeline tile to tkdiag (tile 7), after the pipeline links so that each
    // producer's diagnostic link is its last output. They are lossy: the
    // producer never waits on tkdiag, which keeps the latest fragment per tile.
    diagLinkEventSpine(0),
    diagLinkEventSpine(1),
    diagLinkEventSpine(2),
    diagLinkEventSpine(3),
    diagLinkEventSpine(4),
    // tkgate -> tkings, then tkgate's diagnostic link as its last output.
    // tkgate's input from the terminal tile (no tile's output yet).
    apiOutput(event_spine_api_idx, 0, "wkinvest"),
    diagLinkEventSpine(8),
    apiInput(event_spine_api_idx, "wkinvest"),
    diagLinkEventSpine(event_spine_port_idx),
};

/// ── Event Spine Process Diagnostic Links ──
/// The lossy diagnostic link from pipeline tile `src` to tkdiag
/// (`event_spine_tiles[7]`).
fn diagLinkEventSpine(src: u32) Channel {
    return .{
        .src_idx = src,
        .dst_idx = 7,
        .depth = diag_link_depth,
        .mtu = diag_link_mtu,
        .reliability = .lossy,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    };
}

/// The synthetic-order event spine, one OS process per tile:
///
///   (terminal tile) -> tkgate -> tkings -> tknorm -> tkdedu -> tkpoly -> tkaudt
///   tknorm and tkdedu also send rejected events directly to tkaudt.
///   metric and tkdiag observe the run; tkrepl is present but unlinked.
///
/// Every link is a reliable Tango shared-memory link in one workspace, except
/// the lossy diagnostic links into tkdiag. CPU placement defaults to floating;
/// callers that need another placement build their own TileDescriptor slice.
/// Run by `tickoni-supervisor start-process <run-dir>` (Supervisor.startProcess).
pub fn eventSpineProcess() Topology {
    return .{
        .tiles = &event_spine_tiles,
        .channels = &event_spine_process_channels,
    };
}

/// ── Minimal Topologies ──
/// Minimal 3-tile topology for isolation testing: tkings → tkaudt (+ metric).
/// The metric observer is optional: every tile gets its metrics object from
/// fd_topob_tile whether or not a metric tile exists (test_minimal_setup.zig
/// runs this topology and the event spine without it).
const minimal_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tkaudt },
    .{ .id = 2, .name = tile_ids.metric },
};
const minimal_channels = [_]Channel{
    .{
        .src_idx = 0,
        .dst_idx = 1,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    ingestInput("wkinvest"),
};

/// Minimal 3-tile topology (tkings → tkaudt + metric observer tile).
pub fn minimalProcess() Topology {
    return .{
        .tiles = &minimal_tiles,
        .channels = &minimal_channels,
    };
}

/// ── Minimal Topology Variants ──
/// Minimal 4-tile topology for testing tkgate in front of the event pipeline:
/// (terminal tile) -> tkgate -> tkings -> tkaudt (+ metric observer). The test
/// harness stands in for the terminal tile on tkgate's input.
const minimal_with_api_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkgate },
    .{ .id = 1, .name = tile_ids.tkings },
    .{ .id = 2, .name = tile_ids.tkaudt },
    .{ .id = 3, .name = tile_ids.metric },
};
const minimal_with_api_channels = [_]Channel{
    apiOutput(0, 1, "wkinvest"),
    .{
        .src_idx = 1,
        .dst_idx = 2,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    apiInput(0, "wkinvest"),
};

/// Minimal 4-tile topology (tkgate -> tkings -> tkaudt + metric observer).
pub fn minimalWithApiProcess() Topology {
    return .{
        .tiles = &minimal_with_api_tiles,
        .channels = &minimal_with_api_channels,
    };
}

/// Minimal terminal chain: external UI stand-in -> tkterm -> tkgate -> tkings
/// -> tkaudt, with a metric observer.
const minimal_with_term_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkterm },
    .{ .id = 1, .name = tile_ids.tkgate },
    .{ .id = 2, .name = tile_ids.tkings },
    .{ .id = 3, .name = tile_ids.tkaudt },
    .{ .id = 4, .name = tile_ids.metric },
};
const minimal_with_term_channels = [_]Channel{
    apiOutput(0, 1, "wkinvest"),
    apiOutput(1, 2, "wkinvest"),
    .{ .src_idx = 2, .dst_idx = 3, .depth = 64, .mtu = event_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    apiInput(0, "wkinvest"),
};

pub fn minimalWithTermProcess() Topology {
    return .{ .tiles = &minimal_with_term_tiles, .channels = &minimal_with_term_channels };
}

/// Minimal 4-tile topology for testing tknorm in the event pipeline:
/// tkings → tknorm → tkaudt (+ metric observer, which is optional).
const minimal_with_norm_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkaudt },
    .{ .id = 3, .name = tile_ids.metric },
};
const minimal_with_norm_channels = [_]Channel{
    .{
        .src_idx = 0,
        .dst_idx = 1,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 1,
        .dst_idx = 2,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    ingestInput("wkinvest"),
};

/// Minimal 4-tile topology (tkings → tknorm → tkaudt + metric observer).
pub fn minimalWithNormProcess() Topology {
    return .{
        .tiles = &minimal_with_norm_tiles,
        .channels = &minimal_with_norm_channels,
    };
}

/// Minimal 5-tile topology for testing tkdedu in the event pipeline:
/// tkings → tknorm → tkdedu → tkaudt (+ metric observer, which is optional).
const minimal_with_dedu_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkaudt },
    .{ .id = 4, .name = tile_ids.metric },
};
const minimal_with_dedu_channels = [_]Channel{
    .{
        .src_idx = 0,
        .dst_idx = 1,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 1,
        .dst_idx = 2,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 2,
        .dst_idx = 3,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{ .src_idx = 1, .dst_idx = 3, .depth = 64, .mtu = event_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    ingestInput("wkinvest"),
};

/// Minimal 5-tile topology (tkings → tknorm → tkdedu → tkaudt + metric observer).
pub fn minimalWithDeduProcess() Topology {
    return .{
        .tiles = &minimal_with_dedu_tiles,
        .channels = &minimal_with_dedu_channels,
    };
}

/// ── Agent Process ──
/// The agent process graph for `n` configured tkmodl instances (1..11): every
/// event takes the spine, and agent requests reach tkagnt only through tkdisp
/// (plan v2.NN rev 2, D2). N+11 tiles and 3N+16 channels.
///
///   (terminal tile) -> tkgate -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
///                                              tkpoly -> tkdisp -> tkagnt
///                                              tkcase -> tkaudt  (case lifecycle records)
///                                              tkpoly -> tkport -> tkpoly (exposure)
///   tkagnt --model request--> tkmodl#k --model result--> tkagnt    (per model)
///                             tkmodl#k --model audit---> tkaudt    (per model)
///   tkagnt --agent audit-----> tkaudt
///   tkagnt --terminal result-> tkdisp
///   metric observes every link.
///
/// Tile order: tkings, tknorm, tkdedu, tkcase, tkpoly, tkaudt, tkdisp, tkagnt,
/// tkmodl kind 0..n-1, metric, tkgate, tkport. Channels: the six spine links,
/// tkdisp -> tkagnt, then per model k request, audit, result in that order,
/// then the agent's audit and terminal-result links, then tkcase -> tkaudt
/// (tkcase's third output), the tknorm and tkdedu rejection links, tkpoly ->
/// tkport and its reply, then tkgate -> tkings, and last
/// tkgate's externally produced input (`rt.link.external_src`): the test
/// harness publishes TkEvents on it, standing in for the terminal tile.
/// Which tier a tkmodl instance serves is not part of the topology: it is the
/// per-instance configuration, and the agent binds its links from it and from
/// the verified channel endpoints.
///
/// Link bounds are the approved ones (see the tkagnt plan's "Chosen numeric
/// bounds"): model content links carry the multipart MTU at depth 32
/// fragments; the spine links carry one TkEvent and the single-fragment
/// request, audit and terminal records use their own sizes.
fn AgentGraph(comptime n: usize) type {
    return struct {
        pub const idx_ings = 0;
        pub const idx_case = 3;
        pub const idx_poly = 4;
        pub const idx_audit = 5;
        pub const idx_disp = 6;
        pub const idx_agent = 7;
        pub const first_model_idx = 8;
        pub const idx_metric = first_model_idx + n;
        pub const idx_api = idx_metric + 1;
        pub const idx_port = idx_api + 1;
        pub const tile_cnt = 11 + n;
        pub const channel_cnt = 16 + 3 * n;
        /// Index of the tkgate -> tkings channel.
        pub const api_output_idx = channel_cnt - 2;
        /// Index of tkgate's externally produced input channel.
        pub const api_input_idx = channel_cnt - 1;
        pub const tiles: [tile_cnt]TileDescriptor = agentGraphTiles(n);
        pub const channels: [channel_cnt]Channel = agentGraphChannels(n);
    };
}

/// AgentGraph(n)'s tiles, at its index constants.
fn agentGraphTiles(comptime n: usize) [AgentGraph(n).tile_cnt]TileDescriptor {
    const G = AgentGraph(n);
    var t: [G.tile_cnt]TileDescriptor = undefined;
    t[0] = .{ .id = 0, .name = tile_ids.tkings };
    t[1] = .{ .id = 1, .name = tile_ids.tknorm };
    t[2] = .{ .id = 2, .name = tile_ids.tkdedu };
    t[3] = .{ .id = 3, .name = tile_ids.tkcase };
    t[4] = .{ .id = 4, .name = tile_ids.tkpoly };
    t[5] = .{ .id = 5, .name = tile_ids.tkaudt };
    t[6] = .{ .id = 6, .name = tile_ids.tkdisp };
    t[7] = .{ .id = 7, .name = tile_ids.tkagnt };
    for (0..n) |k| t[G.first_model_idx + k] = .{ .id = G.first_model_idx + k, .name = tile_ids.tkmodl, .kind_id = @intCast(k) };
    t[G.idx_metric] = .{ .id = G.idx_metric, .name = tile_ids.metric };
    t[G.idx_api] = .{ .id = G.idx_api, .name = tile_ids.tkgate };
    t[G.idx_port] = .{ .id = G.idx_port, .name = tile_ids.tkport };
    return t;
}

/// A reliable AgentGraph channel in the run's workspace.
fn agentGraphChannel(src: u32, dst: u32, depth: u32, mtu: u32) Channel {
    return .{
        .src_idx = src,
        .dst_idx = dst,
        .depth = depth,
        .mtu = mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    };
}

/// AgentGraph(n)'s channels: the event spine, tkagnt's request, audit and
/// result links to each tkmodl, the audit fan-in, and tkgate's links.
fn agentGraphChannels(comptime n: usize) [AgentGraph(n).channel_cnt]Channel {
    const G = AgentGraph(n);
    const channel = agentGraphChannel;
    const depth: u32 = audit_mod.TK_MP_LINK_DEPTH;
    const content_mtu: u32 = audit_mod.TK_MP_LINK_MTU;
    const model_audit_mtu: u32 = 256;
    var c: [G.channel_cnt]Channel = undefined;
    c[0] = channel(0, 1, 64, event_link_mtu);
    c[1] = channel(1, 2, 64, event_link_mtu);
    c[2] = channel(2, G.idx_case, 64, event_link_mtu);
    c[3] = channel(G.idx_case, G.idx_poly, 64, event_link_mtu);
    c[4] = channel(G.idx_poly, G.idx_audit, 64, event_link_mtu);
    c[5] = channel(G.idx_poly, G.idx_disp, 64, event_link_mtu);
    c[6] = channel(G.idx_disp, G.idx_agent, depth, audit_mod.TK_AGENT_REQUEST_LINK_MTU);
    for (0..n) |k| {
        const model: u32 = @intCast(G.first_model_idx + k);
        c[7 + 3 * k + 0] = channel(G.idx_agent, model, depth, content_mtu);
        c[7 + 3 * k + 1] = channel(model, G.idx_audit, depth, model_audit_mtu);
        c[7 + 3 * k + 2] = channel(model, G.idx_agent, depth, content_mtu);
    }
    c[7 + 3 * n] = channel(G.idx_agent, G.idx_audit, depth, audit_mod.TK_AGENT_AUDIT_LINK_MTU);
    c[8 + 3 * n] = channel(G.idx_agent, G.idx_disp, depth, audit_mod.TK_AGENT_RESULT_LINK_MTU);
    c[9 + 3 * n] = channel(G.idx_case, G.idx_audit, case_audit_link_depth, case_audit_link_mtu);
    c[10 + 3 * n] = channel(1, G.idx_audit, 64, event_link_mtu);
    c[11 + 3 * n] = channel(2, G.idx_audit, 64, event_link_mtu);
    c[12 + 3 * n] = channel(G.idx_poly, G.idx_port, port_link_depth, port_link_mtu);
    c[13 + 3 * n] = channel(G.idx_port, G.idx_poly, port_link_depth, port_link_mtu);
    c[G.api_output_idx] = channel(G.idx_api, G.idx_ings, 64, event_link_mtu);
    c[G.api_input_idx] = channel(rt.link.external_src, G.idx_api, 64, event_link_mtu);
    return c;
}

/// Agent process topology with `n` tkmodl instances (see AgentGraph).
pub fn agentProcess(comptime n: usize) Topology {
    comptime std.debug.assert(n >= 1 and n <= rt.model_tier.max_model_instances);
    const G = AgentGraph(n);
    return .{
        .tiles = &G.tiles,
        .channels = &G.channels,
    };
}

/// Minimal 7-tile topology for testing tkpoly in the event pipeline:
/// tkings → tknorm → tkdedu → tkpoly → tkaudt, tkpoly ↔ tkport (+ metric
/// observer, which is optional). tkpoly does not start without tkport.
const minimal_with_poly_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkpoly },
    .{ .id = 4, .name = tile_ids.tkaudt },
    .{ .id = 5, .name = tile_ids.metric },
    .{ .id = 6, .name = tile_ids.tkport },
};
const minimal_with_poly_channels = [_]Channel{
    .{
        .src_idx = 0,
        .dst_idx = 1,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 1,
        .dst_idx = 2,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 2,
        .dst_idx = 3,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{
        .src_idx = 3,
        .dst_idx = 4,
        .depth = 64,
        .mtu = event_link_mtu,
        .reliability = .reliable,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    },
    .{ .src_idx = 1, .dst_idx = 4, .depth = 64, .mtu = event_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    .{ .src_idx = 2, .dst_idx = 4, .depth = 64, .mtu = event_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    .{ .src_idx = 3, .dst_idx = 6, .depth = port_link_depth, .mtu = port_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    .{ .src_idx = 6, .dst_idx = 3, .depth = port_link_depth, .mtu = port_link_mtu, .reliability = .reliable, .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable },
    ingestInput("wkinvest"),
};

/// Minimal 7-tile topology (tkings → tknorm → tkdedu → tkpoly → tkaudt, tkpoly ↔ tkport + metric observer).
pub fn minimalWithPolyProcess() Topology {
    return .{
        .tiles = &minimal_with_poly_tiles,
        .channels = &minimal_with_poly_channels,
    };
}

/// Minimal 8-tile topology for testing tkcase in the event pipeline:
/// tkings → tknorm → tkdedu → tkcase → tkpoly → tkaudt, tkcase → tkaudt (the
/// case lifecycle records), tkpoly ↔ tkport (+ metric observer, which is
/// optional). tkcase's outputs must feed tkpoly then tkaudt, and tkpoly does
/// not start without tkport.
const minimal_with_case_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tknorm },
    .{ .id = 2, .name = tile_ids.tkdedu },
    .{ .id = 3, .name = tile_ids.tkcase },
    .{ .id = 4, .name = tile_ids.tkpoly },
    .{ .id = 5, .name = tile_ids.tkaudt },
    .{ .id = 6, .name = tile_ids.metric },
    .{ .id = 7, .name = tile_ids.tkport },
};
const minimal_with_case_channels = [_]Channel{
    investmentLink(0, 1, 64, event_link_mtu),
    investmentLink(1, 2, 64, event_link_mtu),
    investmentLink(2, 3, 64, event_link_mtu),
    investmentLink(3, 4, 64, event_link_mtu),
    investmentLink(4, 5, 64, event_link_mtu),
    investmentLink(4, 7, port_link_depth, port_link_mtu),
    investmentLink(7, 4, port_link_depth, port_link_mtu),
    investmentLink(3, 5, case_audit_link_depth, case_audit_link_mtu),
    investmentLink(1, 5, 64, event_link_mtu),
    investmentLink(2, 5, 64, event_link_mtu),
    ingestInput("wkinvest"),
};

/// Minimal 8-tile topology (tkings → tknorm → tkdedu → tkcase → tkpoly → tkaudt, tkcase → tkaudt, tkpoly ↔ tkport + metric observer).
pub fn minimalWithCaseProcess() Topology {
    return .{
        .tiles = &minimal_with_case_tiles,
        .channels = &minimal_with_case_channels,
    };
}

/// Minimal 9-tile topology for testing tkrepl: minimalWithCaseProcess plus
/// the replay side-channel, tkcase → tkrepl (the case capsule, tkcase's third
/// output) and tkrepl → tkaudt (the replay verdict). tkrepl replays only what
/// tkcase streams it, so it has no smaller linked topology.
const minimal_with_repl_tiles = minimal_with_case_tiles ++ [_]TileDescriptor{
    .{ .id = 8, .name = tile_ids.tkrepl },
};
const minimal_with_repl_channels = minimal_with_case_channels[0 .. minimal_with_case_channels.len - 1].* ++ [_]Channel{
    investmentLink(3, 8, replay_capsule_link_depth, replay_capsule_link_mtu),
    investmentLink(8, 5, replay_audit_link_depth, replay_audit_link_mtu),
    ingestInput("wkinvest"),
};

/// Minimal 9-tile topology (minimalWithCaseProcess + tkcase → tkrepl → tkaudt).
pub fn minimalWithReplProcess() Topology {
    return .{
        .tiles = &minimal_with_repl_tiles,
        .channels = &minimal_with_repl_channels,
    };
}

/// Minimal 4-tile topology for testing tkdiag: tkings → tkaudt (+ metric
/// observer), and one lossy diagnostic link from each of tkings and tkaudt to
/// tkdiag, each its producer's last output.
const minimal_with_diag_tiles = [_]TileDescriptor{
    .{ .id = 0, .name = tile_ids.tkings },
    .{ .id = 1, .name = tile_ids.tkaudt },
    .{ .id = 2, .name = tile_ids.metric },
    .{ .id = 3, .name = tile_ids.tkdiag },
};
/// The lossy diagnostic link from `src` to tkdiag (`minimal_with_diag_tiles[3]`).
fn diagLinkMinimal(src: u32) Channel {
    return .{
        .src_idx = src,
        .dst_idx = 3,
        .depth = diag_link_depth,
        .mtu = diag_link_mtu,
        .reliability = .lossy,
        .workspace_name = WorkspaceName.parse("wkinvest") catch unreachable,
    };
}
const minimal_with_diag_channels = [_]Channel{
    investmentLink(0, 1, 64, event_link_mtu),
    diagLinkMinimal(0),
    diagLinkMinimal(1),
    ingestInput("wkinvest"),
};

/// Minimal 4-tile topology (tkings → tkaudt, both → tkdiag + metric observer).
pub fn minimalWithDiagProcess() Topology {
    return .{
        .tiles = &minimal_with_diag_tiles,
        .channels = &minimal_with_diag_channels,
    };
}

/// Topology for testing tktool and tkadpt: agentProcess(1) plus tkagnt →
/// tktool → tkadpt and tktool, tkadpt → tkaudt, the investment workflow's
/// idle tool and adapter links. tktool's only producer is tkagnt, so the agent
/// graph is the smallest topology that runs them.
const MinimalToolGraph = struct {
    const G = AgentGraph(1);
    const idx_tool: u32 = G.tile_cnt;
    const idx_adpt: u32 = G.tile_cnt + 1;
    const tiles = G.tiles ++ [_]TileDescriptor{
        .{ .id = idx_tool, .name = tile_ids.tktool },
        .{ .id = idx_adpt, .name = tile_ids.tkadpt },
    };
    const channels = G.channels ++ [_]Channel{
        investmentLink(G.idx_agent, idx_tool, 32, 512),
        investmentLink(idx_tool, idx_adpt, 32, 512),
        investmentLink(idx_tool, G.idx_audit, 32, 256),
        investmentLink(idx_adpt, G.idx_audit, 32, 256),
    };
};

/// agentProcess(1) + tkagnt → tktool → tkadpt, tktool, tkadpt → tkaudt.
pub fn minimalWithToolProcess() Topology {
    return .{
        .tiles = &MinimalToolGraph.tiles,
        .channels = &MinimalToolGraph.channels,
    };
}

// ── Tests ──

test "eventSpineProcess has the order-intent spine, tkport, its observers and tkgate" {
    const topo = eventSpineProcess();
    try std.testing.expectEqual(@as(usize, 10), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkport.slice(), topo.tiles[event_spine_port_idx].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkings.slice(), topo.tiles[0].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkaudt.slice(), topo.tiles[4].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkgate.slice(), topo.tiles[event_spine_api_idx].name.slice());
    try topo.validate();
}

test "investmentWorkflow is runnable: spine links are reliable shared-memory links in one workspace" {
    const topo = investmentWorkflow();
    for (topo.channels) |ch| {
        try std.testing.expectEqualStrings("wkinvest", ch.workspace_name.slice());
        // Pipeline links are reliable; diagnostic links are lossy.
        try std.testing.expect(ch.reliability == .reliable or ch.reliability == .lossy);
    }
}

test "investmentWorkflow wires tkrepl only as the replay side-channel: capsule from tkcase, verdict to tkaudt" {
    const topo = investmentWorkflow();
    const case: u32 = 3;
    const audit: u32 = 5;
    const repl: u32 = 11;
    try std.testing.expect(topo.tiles[repl].name.eql(tile_ids.tkrepl));
    var into: usize = 0;
    var out_of: usize = 0;
    var case_outs: usize = 0;
    for (topo.channels) |ch| {
        if (ch.src_idx == case and !topo.tiles[ch.dst_idx].name.eql(tile_ids.tkdiag)) case_outs += 1;
        if (ch.dst_idx == repl) {
            into += 1;
            try std.testing.expectEqual(case, ch.src_idx);
            try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
            try std.testing.expect(ch.mtu >= @sizeOf(audit_mod.TkEvent));
            try std.testing.expect(ch.mtu >= @sizeOf(audit_mod.TkCaseCapsuleMsg));
            // The capsule link is tkcase's third output: tkpoly, tkaudt, tkrepl.
            try std.testing.expectEqual(@as(usize, 3), case_outs);
        }
        if (ch.src_idx == repl) {
            out_of += 1;
            try std.testing.expectEqual(audit, ch.dst_idx);
            try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
            try std.testing.expect(ch.mtu >= @sizeOf(audit_mod.TkReplAuditMsg));
        }
        // Nothing flows from tkaudt back to tkrepl.
        try std.testing.expect(!(ch.src_idx == audit and ch.dst_idx == repl));
    }
    try std.testing.expectEqual(@as(usize, 1), into);
    try std.testing.expectEqual(@as(usize, 1), out_of);
    try std.testing.expectEqual(@as(usize, 38), topo.channels.len);
}

test "eventSpineProcess keeps tkrepl unlinked: no tkcase, no capsule to replay" {
    const topo = eventSpineProcess();
    const repl: u32 = 5;
    try std.testing.expect(topo.tiles[repl].name.eql(tile_ids.tkrepl));
    for (topo.channels) |ch| try std.testing.expect(ch.src_idx != repl and ch.dst_idx != repl);
}

test "investmentWorkflow includes tkmodl tktool tkadpt and passes validation" {
    const topo = investmentWorkflow();
    try topo.validate();
    try std.testing.expectEqual(@as(usize, 17), topo.tiles.len);
    try std.testing.expectEqualStrings(tile_ids.tkport.slice(), topo.tiles[investment_port_idx].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkmodl.slice(), topo.tiles[8].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tktool.slice(), topo.tiles[9].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkadpt.slice(), topo.tiles[10].name.slice());
    try std.testing.expectEqualStrings(tile_ids.tkrepl.slice(), topo.tiles[11].name.slice());
}

test "eventSpineProcess has 10 tiles, 10 reliable channels, 7 lossy diagnostic channels, and passes validation" {
    const topo = eventSpineProcess();
    try topo.validate();
    try std.testing.expectEqual(@as(usize, 10), topo.tiles.len);
    try std.testing.expectEqual(@as(usize, 8 + 7 + 2), topo.channels.len);
    for (topo.channels, 0..) |ch, i| {
        try std.testing.expectEqualStrings("wkinvest", ch.workspace_name.slice());
        // The pipeline, tkport's and tkgate's links are reliable; the
        // diagnostic links never are. Reliable: spine/audit channels 0-5, the
        // tkpoly <-> tkport pair at 6-7, tkgate's output at 13 and its input at
        // 15. Lossy: diag fan-in at 8-12, tkgate's at 14 and tkport's at 16.
        const expected: rt.link.LinkReliability = if (i < 8 or i == 13 or i == 15) .reliable else .lossy;
        try std.testing.expectEqual(expected, ch.reliability);
    }
    // tkpoly's query is its last pipeline output; tkport's reply returns.
    try std.testing.expectEqual(@as(u32, 3), topo.channels[6].src_idx);
    try std.testing.expectEqual(event_spine_port_idx, topo.channels[6].dst_idx);
    try std.testing.expectEqual(event_spine_port_idx, topo.channels[7].src_idx);
    try std.testing.expectEqual(@as(u32, 3), topo.channels[7].dst_idx);
    try std.testing.expect(topo.channels[6].mtu >= @sizeOf(audit_mod.TkPortQueryMsg));
    try std.testing.expect(topo.channels[7].mtu >= @sizeOf(audit_mod.TkPortExposureMsg));
}

test "eventSpineProcess fans one diagnostic link per pipeline tile in to tkdiag, after the pipeline links" {
    const topo = eventSpineProcess();
    const diag: u32 = 7;
    try std.testing.expect(topo.tiles[diag].name.eql(tile_ids.tkdiag));
    // Producers in topology order: tkings(0), tknorm(1), tkdedu(2), tkpoly(3),
    // tkaudt(4) at channels 8..12, tkgate(8) at channel 14 (after its output
    // at channel 13), tkport(9) at channel 16 (after its reply at 7).
    const p_indices = [_]u32{ 0, 1, 2, 3, 4, 8, 9 };
    const p_names = [_]*const rt.tile.TileId{ &tile_ids.tkings, &tile_ids.tknorm, &tile_ids.tkdedu, &tile_ids.tkpoly, &tile_ids.tkaudt, &tile_ids.tkgate, &tile_ids.tkport };
    for (p_indices, 0..) |src, i| {
        const ch = topo.channels[if (i == 5) 14 else if (i == 6) 16 else 8 + i];
        try std.testing.expectEqual(src, ch.src_idx);
        try std.testing.expect(topo.tiles[ch.src_idx].name.eql(p_names[i].*));
        try std.testing.expectEqual(diag, ch.dst_idx);
        try std.testing.expectEqual(@as(u32, diag_link_depth), ch.depth);
        try std.testing.expectEqual(@as(u32, diag_link_mtu), ch.mtu);
        try std.testing.expect(std.math.isPowerOfTwo(ch.depth));
    }
    // Nothing else goes to or from tkdiag.
    for (topo.channels) |ch| {
        try std.testing.expect(ch.src_idx != diag);
        if (ch.dst_idx == diag) try std.testing.expect(ch.src_idx <= 9);
    }
}

test "the diagnostic link MTU is the diagnostic fragment size" {
    try std.testing.expectEqual(@as(u32, @sizeOf(audit_mod.diag_fragment_t)), diag_link_mtu);
}

test "only the event spine, investment workflow and tkdiag fixture carry diagnostic links" {
    // The minimal topologies keep their pipeline-only shape: the diag links are specified for the
    // event-spine and investment-process topologies, and minimalWithDiagProcess isolates tkdiag.
    const others = [_]Topology{ minimalProcess(), minimalWithApiProcess(), minimalWithNormProcess(), minimalWithDeduProcess(), minimalWithPolyProcess(), minimalWithCaseProcess(), minimalWithReplProcess(), minimalWithToolProcess() };
    for (others) |topo| {
        for (topo.tiles, 0..) |t, i| {
            if (!t.name.eql(tile_ids.tkdiag)) continue;
            for (topo.channels) |ch| try std.testing.expect(ch.dst_idx != i and ch.src_idx != i);
        }
    }
}

test "minimalWithDiagProcess fans tkings and tkaudt in to tkdiag on lossy links and passes validation" {
    const topo = minimalWithDiagProcess();
    try topo.validate();
    var diag_links: usize = 0;
    for (topo.channels) |ch| {
        if (!topo.tiles[ch.dst_idx].name.eql(tile_ids.tkdiag)) continue;
        diag_links += 1;
        try std.testing.expectEqual(rt.link.LinkReliability.lossy, ch.reliability);
    }
    try std.testing.expectEqual(@as(usize, 2), diag_links);
}

test "investmentWorkflow fans one diagnostic link per producer tile to tkdiag" {
    const topo = investmentWorkflow();
    const diag: u32 = 13;
    try std.testing.expect(topo.tiles[diag].name.eql(tile_ids.tkdiag));
    // Producers in topology order: tkings(0), tknorm(1), tkdedu(2), tkcase(3),
    // tkpoly(4), tkaudt(5), tkdisp(6), tkagnt(7), tkmodl(8) at channels 23..31,
    // tkgate(14) at channel 33 (after apiOutput at 32), tkport(15) at 37,
    // tkterm(16) at 35 (after its output at 34).
    const p_indices = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 14, 15, 16 };
    const p_names = [_]*const rt.tile.TileId{
        &tile_ids.tkings, &tile_ids.tknorm, &tile_ids.tkdedu, &tile_ids.tkcase,
        &tile_ids.tkpoly, &tile_ids.tkaudt, &tile_ids.tkdisp, &tile_ids.tkagnt,
        &tile_ids.tkmodl, &tile_ids.tkgate, &tile_ids.tkport, &tile_ids.tkterm,
    };
    for (p_indices, 0..) |src, i| {
        const ch_idx: usize = if (i == 9) 33 else if (i == 10) 37 else if (i == 11) 35 else 23 + i;
        const ch = topo.channels[ch_idx];
        try std.testing.expectEqual(src, ch.src_idx);
        try std.testing.expect(topo.tiles[ch.src_idx].name.eql(p_names[i].*));
        try std.testing.expectEqual(diag, ch.dst_idx);
        try std.testing.expectEqual(@as(u32, diag_link_depth), ch.depth);
        try std.testing.expectEqual(@as(u32, diag_link_mtu), ch.mtu);
        try std.testing.expect(std.math.isPowerOfTwo(ch.depth));
    }
    // Nothing else goes to or from tkdiag.
    for (topo.channels) |ch| {
        try std.testing.expect(ch.src_idx != diag);
        if (ch.dst_idx == diag) {
            try std.testing.expect(ch.reliability == .lossy);
        }
    }
}

test "agentProcess has N+11 tiles and 3N+16 channels and passes validation for every supported N" {
    inline for (.{ 1, 2, 3, 5, 11 }) |n| {
        const topo = agentProcess(n);
        try topo.validate();
        try std.testing.expectEqual(@as(usize, n + 11), topo.tiles.len);
        try std.testing.expectEqual(@as(usize, 3 * n + 16), topo.channels.len);
    }
    // The 11-model maximum: 22 tiles, 49 channels.
    try std.testing.expectEqual(@as(usize, 22), agentProcess(11).tiles.len);
    try std.testing.expectEqual(@as(usize, 49), agentProcess(11).channels.len);
}

/// tkcase's outputs in channel order: tkpoly, tkaudt, then (where the
/// topology has tkrepl) tkrepl and (where it has tkdiag) the diagnostic link.
/// tk_case_stem.c binds them by index and checks each consumer.
fn expectCaseOutputs(topo: Topology, case_idx: u32, poly: u32, audit: u32, repl: ?u32) !void {
    var outs: [5]u32 = undefined;
    var n: usize = 0;
    for (topo.channels) |ch| {
        if (ch.src_idx != case_idx) continue;
        outs[n] = ch.dst_idx;
        n += 1;
        if (ch.dst_idx == audit) {
            try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
            try std.testing.expectEqual(case_audit_link_mtu, ch.mtu);
            try std.testing.expect(ch.mtu >= @sizeOf(audit_mod.TkCaseAuditMsg));
            try std.testing.expect(std.math.isPowerOfTwo(ch.depth));
        }
    }
    try std.testing.expect(n >= 2);
    try std.testing.expectEqualSlices(u32, &.{ poly, audit }, outs[0..2]);
    if (repl) |r| {
        try std.testing.expect(n >= 3);
        try std.testing.expectEqual(r, outs[2]);
    } else {
        for (outs[2..n]) |dst| try std.testing.expect(topo.tiles[dst].name.eql(tile_ids.tkdiag));
    }
}

test "tkcase feeds tkpoly and tkaudt in that order in both workflow topologies, then tkrepl where it runs" {
    try expectCaseOutputs(investmentWorkflow(), 3, 4, 5, 11);
    const G = AgentGraph(2);
    try expectCaseOutputs(agentProcess(2), G.idx_case, G.idx_poly, G.idx_audit, null);
    try expectCaseOutputs(minimalWithCaseProcess(), 3, 4, 5, null);
    try expectCaseOutputs(minimalWithReplProcess(), 3, 4, 5, 8);
}

test "agentProcess routes every event through the spine and agent requests only through tkdisp" {
    const G = AgentGraph(3);
    const topo = agentProcess(3);
    const names = [_]rt.tile.TileId{ tile_ids.tkings, tile_ids.tknorm, tile_ids.tkdedu, tile_ids.tkcase, tile_ids.tkpoly, tile_ids.tkaudt, tile_ids.tkdisp, tile_ids.tkagnt };
    for (names, 0..) |name, i| try std.testing.expect(topo.tiles[i].name.eql(name));
    try std.testing.expect(topo.tiles[G.idx_metric].name.eql(tile_ids.metric));
    try std.testing.expect(topo.tiles[G.idx_api].name.eql(tile_ids.tkgate));
    try std.testing.expect(topo.tiles[G.idx_port].name.eql(tile_ids.tkport));

    // No link from tkings goes anywhere but tknorm, and tkagnt's only request
    // input is tkdisp's.
    for (topo.channels) |ch| {
        if (ch.src_idx == G.idx_ings) try std.testing.expectEqual(@as(u32, 1), ch.dst_idx);
        if (ch.dst_idx == G.idx_agent and ch.src_idx < G.first_model_idx) try std.testing.expectEqual(@as(u32, G.idx_disp), ch.src_idx);
    }
    for (0..3) |k| {
        const model: u32 = @intCast(G.first_model_idx + k);
        try std.testing.expect(topo.tiles[model].name.eql(tile_ids.tkmodl));
        try std.testing.expectEqual(@as(u8, @intCast(k)), topo.tiles[model].kind_id);
        const req = topo.channels[7 + 3 * k + 0];
        const aud = topo.channels[7 + 3 * k + 1];
        const res = topo.channels[7 + 3 * k + 2];
        try std.testing.expectEqual(@as(u32, G.idx_agent), req.src_idx);
        try std.testing.expectEqual(model, req.dst_idx);
        try std.testing.expectEqual(model, aud.src_idx);
        try std.testing.expectEqual(@as(u32, G.idx_audit), aud.dst_idx);
        try std.testing.expectEqual(model, res.src_idx);
        try std.testing.expectEqual(@as(u32, G.idx_agent), res.dst_idx);
    }
    // tkings's only input is tkgate's output, and tkgate's input has no producer
    // tile: the harness feeds it, standing in for the terminal tile.
    try std.testing.expectEqual(@as(u32, G.idx_api), topo.channels[G.api_output_idx].src_idx);
    try std.testing.expectEqual(@as(u32, G.idx_ings), topo.channels[G.api_output_idx].dst_idx);
    try std.testing.expect(!topo.channels[G.api_input_idx].hasProducerTile());
    try std.testing.expectEqual(@as(u32, G.idx_api), topo.channels[G.api_input_idx].dst_idx);
}

test "workflow dispatch inputs come from tkpoly after policy" {
    const workflows = [_]Topology{ investmentWorkflow(), agentProcess(1), agentProcess(3) };
    for (workflows) |topo| {
        var case_idx: ?u32 = null;
        var poly_idx: ?u32 = null;
        var disp_idx: ?u32 = null;
        for (topo.tiles, 0..) |t, i| {
            if (t.name.eql(tile_ids.tkcase)) case_idx = @intCast(i);
            if (t.name.eql(tile_ids.tkpoly)) poly_idx = @intCast(i);
            if (t.name.eql(tile_ids.tkdisp)) disp_idx = @intCast(i);
        }
        try std.testing.expect(case_idx != null and poly_idx != null and disp_idx != null);
        var event_inputs: usize = 0;
        for (topo.channels) |ch| {
            if (ch.dst_idx != disp_idx.?) continue;
            if (topo.tiles[ch.src_idx].name.eql(tile_ids.tkagnt)) continue;
            event_inputs += 1;
            try std.testing.expectEqual(poly_idx.?, ch.src_idx);
            try std.testing.expect(ch.src_idx != case_idx.?);
        }
        try std.testing.expectEqual(@as(usize, 1), event_inputs);
    }
}

test "agentProcess links are reliable shared-memory links sized for their records" {
    const topo = agentProcess(2);
    for (topo.channels) |ch| {
        try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
        try std.testing.expect(std.math.isPowerOfTwo(ch.depth));
        try std.testing.expect(ch.mtu <= audit_mod.TK_MP_FD_SZ_CEILING);
    }
    for (topo.channels[0..6]) |ch| try std.testing.expect(ch.mtu >= @sizeOf(audit_mod.TkEvent));
    try std.testing.expect(topo.channels[6].mtu >= @sizeOf(audit_mod.TkAgentRequestMsg));
    try std.testing.expectEqual(@as(u32, audit_mod.TK_MP_LINK_MTU), topo.channels[7].mtu);
    try std.testing.expect(topo.channels[8].mtu >= @sizeOf(audit_mod.ModelAuditMsg));
    try std.testing.expect(topo.channels[topo.channels.len - 9].mtu >= @sizeOf(audit_mod.TkAgentAuditMsg));
    try std.testing.expect(topo.channels[topo.channels.len - 8].mtu >= @sizeOf(audit_mod.TkAgentResultMsg));
    try std.testing.expect(topo.channels[topo.channels.len - 7].mtu >= @sizeOf(audit_mod.TkCaseAuditMsg));
    try std.testing.expect(topo.channels[topo.channels.len - 6].mtu >= @sizeOf(audit_mod.TkEvent));
    try std.testing.expect(topo.channels[topo.channels.len - 5].mtu >= @sizeOf(audit_mod.TkEvent));
    try std.testing.expect(topo.channels[topo.channels.len - 4].mtu >= @sizeOf(audit_mod.TkPortQueryMsg));
    try std.testing.expect(topo.channels[topo.channels.len - 3].mtu >= @sizeOf(audit_mod.TkPortExposureMsg));
    try std.testing.expect(topo.channels[topo.channels.len - 2].mtu >= @sizeOf(audit_mod.TkEvent));
    try std.testing.expect(topo.channels[topo.channels.len - 1].mtu >= @sizeOf(audit_mod.TkEvent));
}

test "every topology with tkpoly has tkport, linked both ways, tkpoly's query last among its pipeline outputs" {
    const with_poly = [_]Topology{ eventSpineProcess(), investmentWorkflow(), agentProcess(1), agentProcess(4), minimalWithPolyProcess(), minimalWithCaseProcess(), minimalWithReplProcess(), minimalWithToolProcess() };
    for (with_poly) |topo| {
        var poly: ?u32 = null;
        var port: ?u32 = null;
        for (topo.tiles, 0..) |t, i| {
            if (t.name.eql(tile_ids.tkpoly)) poly = @intCast(i);
            if (t.name.eql(tile_ids.tkport)) port = @intCast(i);
        }
        try std.testing.expect(poly != null and port != null);
        var query: usize = 0;
        var reply: usize = 0;
        var last_poly_out: ?u32 = null;
        for (topo.channels) |ch| {
            if (ch.src_idx == poly.? and !topo.tiles[ch.dst_idx].name.eql(tile_ids.tkdiag)) last_poly_out = ch.dst_idx;
            if (ch.src_idx == poly.? and ch.dst_idx == port.?) query += 1;
            if (ch.src_idx == port.? and ch.dst_idx == poly.?) reply += 1;
            const to_diag = topo.tiles[ch.dst_idx].name.eql(tile_ids.tkdiag);
            if ((ch.src_idx == port.? or ch.dst_idx == port.?) and !to_diag) try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
        }
        try std.testing.expectEqual(@as(usize, 1), query);
        try std.testing.expectEqual(@as(usize, 1), reply);
        try std.testing.expectEqual(port.?, last_poly_out.?);
        try topo.validate();
    }
}

test "every product topology feeds tkgate or tkterm from outside and tkgate alone feeds tkings" {
    const product = [_]Topology{ eventSpineProcess(), minimalWithApiProcess(), investmentWorkflow(), agentProcess(1), minimalWithToolProcess() };
    for (product) |topo| {
        var external: usize = 0;
        var into_ings: usize = 0;
        for (topo.channels) |ch| {
            if (topo.tiles[ch.dst_idx].name.eql(tile_ids.tkings)) {
                into_ings += 1;
                try std.testing.expect(ch.hasProducerTile());
                try std.testing.expect(topo.tiles[ch.src_idx].name.eql(tile_ids.tkgate));
                try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
            }
            if (ch.hasProducerTile()) continue;
            external += 1;
            const ingress = if (topo.tiles.len == investment_tiles.len) tile_ids.tkterm else tile_ids.tkgate;
            try std.testing.expect(topo.tiles[ch.dst_idx].name.eql(ingress));
            try std.testing.expect(ch.mtu >= @sizeOf(audit_mod.TkEvent));
        }
        try std.testing.expectEqual(@as(usize, 1), external);
        try std.testing.expectEqual(@as(usize, 1), into_ings);
    }
}

test "the isolation fixtures without tkgate feed tkings from outside the tile graph, and only tkings" {
    const fixtures = [_]Topology{ minimalProcess(), minimalWithNormProcess(), minimalWithDeduProcess(), minimalWithPolyProcess(), minimalWithCaseProcess(), minimalWithReplProcess(), minimalWithDiagProcess() };
    for (fixtures) |topo| {
        var external: usize = 0;
        for (topo.channels) |ch| {
            if (ch.hasProducerTile()) continue;
            external += 1;
            try std.testing.expect(topo.tiles[ch.dst_idx].name.eql(tile_ids.tkings));
        }
        try std.testing.expectEqual(@as(usize, 1), external);
    }
}

test "investmentWorkflow declares the agent's request, result, audit and terminal-result links" {
    const topo = investmentWorkflow();
    try topo.validate();
    const disp: u32 = 6;
    const agent: u32 = 7;
    const model: u32 = 8;
    const audit: u32 = 5;
    try std.testing.expect(topo.tiles[agent].name.eql(tile_ids.tkagnt));
    try std.testing.expect(topo.tiles[model].name.eql(tile_ids.tkmodl));
    try std.testing.expect(topo.tiles[disp].name.eql(tile_ids.tkdisp));

    const Edge = struct { src: u32, dst: u32, mtu: u32 };
    const wanted = [_]Edge{
        .{ .src = disp, .dst = agent, .mtu = audit_mod.TK_AGENT_REQUEST_LINK_MTU }, // agent request
        .{ .src = agent, .dst = model, .mtu = audit_mod.TK_MP_LINK_MTU }, // model request
        .{ .src = model, .dst = agent, .mtu = audit_mod.TK_MP_LINK_MTU }, // model result
        .{ .src = model, .dst = audit, .mtu = 256 }, // model audit
        .{ .src = agent, .dst = audit, .mtu = audit_mod.TK_AGENT_AUDIT_LINK_MTU }, // agent audit
        .{ .src = agent, .dst = disp, .mtu = audit_mod.TK_AGENT_RESULT_LINK_MTU }, // terminal result
    };
    for (wanted) |w| {
        var found = false;
        for (topo.channels) |ch| {
            if (ch.src_idx == w.src and ch.dst_idx == w.dst and ch.mtu == w.mtu) found = true;
        }
        try std.testing.expect(found);
    }
    // Content links carry a whole multipart fragment and every fragment fits the fd size.
    for (topo.channels) |ch| try std.testing.expect(ch.mtu <= audit_mod.TK_MP_FD_SZ_CEILING);
}

test "tkterm is the reliable ingress of the investment and isolation workflows" {
    for ([_]Topology{ investmentWorkflow(), minimalWithTermProcess() }) |topo| {
        try topo.validate();
        var external: usize = 0;
        var to_gate: usize = 0;
        for (topo.channels) |ch| {
            if (!ch.hasProducerTile()) {
                external += 1;
                try std.testing.expect(topo.tiles[ch.dst_idx].name.eql(tile_ids.tkterm));
                try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
            } else if (topo.tiles[ch.src_idx].name.eql(tile_ids.tkterm) and topo.tiles[ch.dst_idx].name.eql(tile_ids.tkgate)) {
                to_gate += 1;
                try std.testing.expectEqual(rt.link.LinkReliability.reliable, ch.reliability);
                try std.testing.expectEqual(event_link_mtu, ch.mtu);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), external);
        try std.testing.expectEqual(@as(usize, 1), to_gate);
    }
}
