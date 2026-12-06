//! Per-tile configuration handoff: what the supervisor writes beside a run's
//! topology.spec for a tile that needs configuration, and what that tile's
//! child installs before its C harness starts.
//!
//! `handoffs` below is the one place that knows which tiles take a handoff.
//! The supervisor calls `validate` and `write` for the whole topology, and
//! tile_main.zig calls `install` for its own tile; neither names a tile.
//! A tile without an entry needs no handoff (tkpoly, for one, holds no policy
//! until an allowed policy update event creates one).
//!
//! The files: `tkmodl.<kind_id>.config` (each tkmodl's limits, allowlist and
//! fixture table), `tkagnt.prompts` (tkagnt's prompt table), `tkagnt.tier`
//! (the tier tkagnt starts serving chat requests at) and `tkdisp.template`
//! (tkdisp's dispatch template), each written only when the topology has that
//! tile. A child installs before its C harness runs because
//! neither privileged_init nor a fragment callback may read a file. A missing,
//! malformed, mismatched or live-enabled file installs nothing and the child
//! exits nonzero.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const tiles = @import("tiles");
const model_instances = @import("model_instances.zig");
const agent_prompts = @import("agent_prompts.zig");
const agent_tier = @import("agent_tier.zig");
const terminal_session = @import("terminal_session.zig");
const logger = @import("logger");

/// The run inputs the handoffs carry, as the supervisor's caller supplies them.
pub const RunInputs = struct {
    /// One configuration per tkmodl instance of the topology.
    model_configs: []const model_instances.InstanceConfig = &.{},
    /// tkdisp's request template; required where the topology has tkdisp.
    dispatch_template: ?tiles.model_request_source.ModelRequestSource = null,
    /// tkagnt's prompt table; empty is allowed where the topology has tkagnt.
    agent_prompts: []const []const u8 = &.{},
    /// The tier tkagnt starts serving chat requests at; required where the
    /// topology has tkagnt, refused elsewhere. A chat tier one of
    /// `model_configs` serves. An allowed agent tier update event changes it
    /// while the run is live.
    agent_tier: ?rt.model_tier.TkAgntModelTier = null,
    terminal_session: ?terminal_session.TerminalSession = null,
};

const Handoff = struct {
    tile: rt.tile.TileId,
    /// Refuses inputs the tile cannot run with, and inputs for this tile when
    /// the topology has none: a handoff no tile will read is a misconfigured
    /// run. Runs before any workspace or child exists.
    validate: *const fn (inputs: RunInputs, topo: rt.topology.Topology) anyerror!void,
    /// Writes the tile's files into `run_dir`; called only when the topology
    /// has the tile.
    write: *const fn (io: std.Io, dir: std.Io.Dir, run_dir: []const u8, inputs: RunInputs, topo: rt.topology.Topology) anyerror!void,
    /// Installs the handoff in this tile process before its C harness runs.
    install: *const fn (io: std.Io, spec: *const rt.launch_spec.LaunchSpec, topo: rt.topology.Topology, allocator: std.mem.Allocator) anyerror!void,
};

const handoffs = [_]Handoff{
    .{ .tile = rt.tile_ids.tkterm, .validate = validateTerminal, .write = writeTerminal, .install = installTerminal },
    .{ .tile = rt.tile_ids.tkmodl, .validate = validateModel, .write = writeModel, .install = installModel },
    .{ .tile = rt.tile_ids.tkrepl, .validate = validateNone, .write = writeNone, .install = installReplay },
    .{ .tile = rt.tile_ids.tkport, .validate = validateNone, .write = writeNone, .install = installPortfolio },
    .{ .tile = rt.tile_ids.tkagnt, .validate = validateAgent, .write = writeAgent, .install = installAgent },
    .{ .tile = rt.tile_ids.tkdisp, .validate = validateDispatch, .write = writeDispatch, .install = installDispatch },
};

fn hasTile(topo: rt.topology.Topology, name: rt.tile.TileId) bool {
    for (topo.tiles) |t| {
        if (t.name.eql(name)) return true;
    }
    return false;
}

/// Supervisor side: refuses run inputs that do not match the topology.
pub fn validate(inputs: RunInputs, topo: rt.topology.Topology) !void {
    for (handoffs) |h| try h.validate(inputs, topo);
}

/// Supervisor side: writes the handoff files of every tile in the topology
/// that takes one.
pub fn write(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, inputs: RunInputs, topo: rt.topology.Topology) !void {
    for (handoffs) |h| {
        if (hasTile(topo, h.tile)) try h.write(io, dir, run_dir, inputs, topo);
    }
}

/// Child side: installs this tile's handoff, if it takes one.
pub fn install(io: std.Io, spec: *const rt.launch_spec.LaunchSpec, topo: rt.topology.Topology, allocator: std.mem.Allocator) !void {
    for (handoffs) |h| {
        if (h.tile.eql(spec.tile_id)) return h.install(io, spec, topo, allocator);
    }
}

fn validateNone(_: RunInputs, _: rt.topology.Topology) anyerror!void {}

fn writeNone(_: std.Io, _: std.Io.Dir, _: []const u8, _: RunInputs, _: rt.topology.Topology) anyerror!void {}

fn validateTerminal(inputs: RunInputs, topo: rt.topology.Topology) anyerror!void {
    if (hasTile(topo, rt.tile_ids.tkterm)) {
        try terminal_session.validate(inputs.terminal_session orelse return error.MissingTerminalSession);
    } else if (inputs.terminal_session != null) return error.UnexpectedTerminalSession;
}

fn writeTerminal(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, inputs: RunInputs, _: rt.topology.Topology) anyerror!void {
    try terminal_session.write(io, dir, run_dir, inputs.terminal_session.?);
}

fn installTerminal(io: std.Io, spec: *const rt.launch_spec.LaunchSpec, _: rt.topology.Topology, _: std.mem.Allocator) anyerror!void {
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    _ = try terminal_session.install(io, std.Io.Dir.cwd(), try terminal_session.path(&path_buf, spec.shmemPath()));
}

fn validateModel(inputs: RunInputs, topo: rt.topology.Topology) anyerror!void {
    try model_instances.validate(inputs.model_configs, topo);
}

fn writeModel(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, inputs: RunInputs, topo: rt.topology.Topology) anyerror!void {
    try model_instances.writeAll(io, dir, run_dir, inputs.model_configs, topo);
}

fn installModel(io: std.Io, spec: *const rt.launch_spec.LaunchSpec, topo: rt.topology.Topology, allocator: std.mem.Allocator) anyerror!void {
    _ = try loadModelConfig(io, spec, model_instances.instanceCount(topo), null, allocator);
}

fn installReplay(_: std.Io, _: *const rt.launch_spec.LaunchSpec, _: rt.topology.Topology, _: std.mem.Allocator) anyerror!void {
    try loadReplaySetup();
}

/// Prepares this tkport child before the C harness runs: registers the
/// Zig-owned portfolio answers (tiles/portfolio/stub.zig). The tile refuses to
/// start without them.
fn installPortfolio(_: std.Io, _: *const rt.launch_spec.LaunchSpec, _: rt.topology.Topology, _: std.mem.Allocator) anyerror!void {
    try c_abi.tkport.setHooks(&tiles.portfolio_stub.hooks);
}

pub fn validateAgent(inputs: RunInputs, topo: rt.topology.Topology) anyerror!void {
    const has_agent = hasTile(topo, rt.tile_ids.tkagnt);
    if (!has_agent and inputs.agent_prompts.len > 0) return error.UnexpectedAgentPrompts;
    try agent_prompts.validate(inputs.agent_prompts);
    if (!has_agent) {
        if (inputs.agent_tier != null) return error.UnexpectedAgentTier;
        return;
    }
    const tier = inputs.agent_tier orelse return error.MissingAgentTier;
    try agent_tier.validate(tier, inputs.model_configs);
}

fn writeAgent(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, inputs: RunInputs, _: rt.topology.Topology) anyerror!void {
    try agent_prompts.write(io, dir, run_dir, inputs.agent_prompts);
    try agent_tier.write(io, dir, run_dir, inputs.agent_tier.?);
}

fn installAgent(io: std.Io, spec: *const rt.launch_spec.LaunchSpec, topo: rt.topology.Topology, allocator: std.mem.Allocator) anyerror!void {
    try loadAgentSetup(io, topo, spec.shmemPath(), null, allocator);
}

pub fn validateDispatch(inputs: RunInputs, topo: rt.topology.Topology) anyerror!void {
    const has_disp = hasTile(topo, rt.tile_ids.tkdisp);
    if (has_disp and inputs.dispatch_template == null) return error.MissingDispatchTemplate;
    if (!has_disp and inputs.dispatch_template != null) return error.UnexpectedDispatchTemplate;
}

fn writeDispatch(io: std.Io, dir: std.Io.Dir, run_dir: []const u8, inputs: RunInputs, _: rt.topology.Topology) anyerror!void {
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const path = try tiles.dispatch_template.path(&path_buf, run_dir);
    try tiles.dispatch_template.write(inputs.dispatch_template.?, io, dir, path);
}

fn installDispatch(io: std.Io, spec: *const rt.launch_spec.LaunchSpec, _: rt.topology.Topology, allocator: std.mem.Allocator) anyerror!void {
    try loadDispatchTemplate(io, spec, null, allocator);
}

/// Reads this child's own `tkmodl.<kind_id>.config` beside its topology.spec,
/// checks that it is bound to the `(tkmodl, kind_id)` this process was launched
/// as and to this run's configured instance count, and installs it in the C
/// tile. Returns the semantic tier the supervisor assigned to this instance.
/// `dir` defaults to cwd (tests pass a temp dir).
///
/// Fail closed: a missing, short, long, swapped, stale, mis-versioned or
/// live-enabled file installs nothing.
pub fn loadModelConfig(
    io: std.Io,
    spec: *const rt.launch_spec.LaunchSpec,
    instance_cnt: usize,
    dir: ?std.Io.Dir,
    allocator: std.mem.Allocator,
) !rt.model_tier.TkAgntModelTier {
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const path = try model_instances.path(&path_buf, spec.shmemPath(), spec.tile_kind_id);
    var inst = try model_instances.read(io, dir orelse std.Io.Dir.cwd(), path, spec.tile_kind_id, instance_cnt, allocator);
    defer inst.deinit(allocator);
    try c_abi.tkmodl.configure(&inst.config);
    // The captured responses are checked against each fixture's response_hash
    // as they are installed; a capture that does not match installs nothing and
    // the child exits before it can serve a request.
    for (inst.contents) |content| try c_abi.tkmodl.setFixtureContent(content.key, content.bytes);
    logger.get().kvFmt("tile_main", "loadModelConfig", "tkmodl#{d} tier={s} config loaded from {s} ({d} captures)", .{ spec.tile_kind_id, inst.tier.name(), path, inst.contents.len });
    return inst.tier;
}

/// Prepares this tkrepl child before the C harness runs: registers the
/// Zig-owned replay verdict (tiles/replay/decision.zig). The tile never decides
/// a divergence itself and refuses to replay a capsule without it.
pub fn loadReplaySetup() !void {
    try c_abi.tkrepl.setHooks(&tiles.replay_decision.hooks);
}

/// Prepares this tkagnt child before the C harness runs: registers the Zig-owned
/// decision hooks, installs the run's prompt table from `tkagnt.prompts` and
/// its starting tier from `tkagnt.tier`, and declares which tkmodl instance
/// serves which tier by reading each instance's identity-bound config header. The tile binds its request and result links
/// from these declarations and the verified channel endpoints, and refuses to
/// start without hooks.
///
/// Fail closed: a missing or malformed prompt file, a prompt that does not
/// hash to its reference, an instance whose file is missing, swapped or stale,
/// a tier declared twice, or an unconfigured topology installs a partial table
/// no further; the child exits nonzero.
pub fn loadAgentSetup(
    io: std.Io,
    topo: rt.topology.Topology,
    shmem_path: []const u8,
    dir: ?std.Io.Dir,
    allocator: std.mem.Allocator,
) !void {
    try c_abi.tkagnt.setHooks(&tiles.agent_decision.hooks);
    var prompts_path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const prompts_path = try agent_prompts.path(&prompts_path_buf, shmem_path);
    const installed = try agent_prompts.install(io, dir orelse std.Io.Dir.cwd(), prompts_path, allocator);
    logger.get().kvFmt("tile_main", "loadAgentSetup", "tkagnt prompt table: {d} prompt(s)", .{installed});
    var tier_path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const tier_path = try agent_tier.path(&tier_path_buf, shmem_path);
    const starting_tier = try agent_tier.install(io, dir orelse std.Io.Dir.cwd(), tier_path);
    logger.get().kvFmt("tile_main", "loadAgentSetup", "tkagnt starting tier={s}", .{starting_tier.name()});
    const instance_cnt = model_instances.instanceCount(topo);
    if (instance_cnt == 0) return error.AgentWithoutModels;
    for (topo.tiles) |t| {
        if (!t.name.eql(rt.tile_ids.tkmodl)) continue;
        var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
        const path = try model_instances.path(&path_buf, shmem_path, t.kind_id);
        const tier = try model_instances.readTier(io, dir orelse std.Io.Dir.cwd(), path, t.kind_id, instance_cnt);
        try c_abi.tkagnt.setRoute(@backingInt(tier), t.kind_id);
        logger.get().kvFmt("tile_main", "loadAgentSetup", "tkagnt route tier={s} -> tkmodl#{d}", .{ tier.name(), t.kind_id });
    }
}

/// Reads the dispatch template from the supervisor-written `tkdisp.template`
/// and installs it in tkdisp: the request tkdisp sends for every order event
/// it receives (decision O2). Tier, scope and prompt reference come from the
/// run configuration; the event contributes only its offset and trace id.
///
/// Fail closed: a missing or malformed file, a production build (the synthetic
/// source is the only template author today) or a template the C tile refuses
/// installs nothing and the child exits nonzero.
pub fn loadDispatchTemplate(
    io: std.Io,
    spec: *const rt.launch_spec.LaunchSpec,
    dir: ?std.Io.Dir,
    allocator: std.mem.Allocator,
) !void {
    var path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
    const path = try tiles.dispatch_template.path(&path_buf, spec.shmemPath());
    const source = try tiles.dispatch_template.read(io, dir orelse std.Io.Dir.cwd(), path);
    if (!rt.test_build.enabled) return error.DispatchTemplateRequiresTestBuild;

    const src = tiles.model_request_source;
    const scratch = try allocator.alloc(u8, source.shape.prompt_bytes);
    defer allocator.free(scratch);
    const request = src.buildAgentRequest(source, 0, scratch);
    try c_abi.tkdisp.setTemplate(&request);
    logger.get().kvFmt("tile_main", "loadDispatchTemplate", "tkdisp dispatch template tier={d} prompt_bytes={d}", .{ source.tierAt(0), source.shape.prompt_bytes });
}

// ---------------------------------------------------------------------------
// tkmodl per-instance config handoff — fail closed: a missing, short, long, swapped, stale, mis-magic'd,
// mis-versioned, or live-enabled file installs nothing and the child exits
// nonzero before the C harness runs. The file format and its identity checks
// are covered in model_instances.zig; these tests cover the loader that
// installs the config into the C tile.
// ---------------------------------------------------------------------------

fn modelSpec(kind_id: u8) !rt.launch_spec.LaunchSpec {
    return rt.launch_spec.LaunchSpec.init(.{
        .tile_idx = kind_id,
        .tile_id = rt.tile_ids.tkmodl,
        .tile_kind_id = kind_id,
        .cpu_placement = .floating,
        .workspace_name = try rt.link.WorkspaceName.parse("wkinvest"),
        .cnc_gaddr = 0,
        .shmem_path = "",
        .heartbeat_interval_ns = 1,
        .tick_per_ns = .{ .mu = 1, .sigma = 0 },
    });
}

fn validModelConfig() c_abi.tkmodl.TkModlRuntimeConfig {
    var cfg = std.mem.zeroes(c_abi.tkmodl.TkModlRuntimeConfig);
    cfg.magic = c_abi.tkmodl.config_magic;
    cfg.version = c_abi.tkmodl.config_version;
    // SEC-19: all limits must be non-zero (deny-by-default).
    cfg.hard_max_output_tokens = 1024;
    cfg.hard_max_context_tokens = 4096;
    cfg.hard_max_retry_count = 3;
    cfg.hard_timeout_ms = 30_000;
    cfg.per_run_token_budget = 2048;
    // One default model on the allowlist so configure does not reject it.
    cfg.allowed_model_count = 1;
    @memset(&cfg.allowed_model_ids[0], 0);
    cfg.allowed_model_ids[0][0] = 'x';
    return cfg;
}

fn writeInstanceFile(tmp: anytype, kind_id: u8, tier: rt.model_tier.TkAgntModelTier, cfg: c_abi.tkmodl.TkModlRuntimeConfig, instance_cnt: u8) !void {
    const bytes = model_instances.encode(.{ .kind_id = kind_id, .tier = tier, .config = cfg }, instance_cnt);
    var name_buf: [64]u8 = undefined;
    var file = try tmp.dir.createFile(std.testing.io, try model_instances.path(&name_buf, "", kind_id), .{});
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, &bytes, 0);
}

test "tile_handoff: loadModelConfig installs this instance's config and returns its tier" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spec = try modelSpec(1);
    try writeInstanceFile(&tmp, 0, .classifier_fast, validModelConfig(), 2);
    try writeInstanceFile(&tmp, 1, .embedding, validModelConfig(), 2);
    const tier = try loadModelConfig(std.testing.io, &spec, 2, tmp.dir, std.testing.allocator);
    try std.testing.expectEqual(rt.model_tier.TkAgntModelTier.embedding, tier);
}

test "tile_handoff: loadModelConfig fails on a missing file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spec = try modelSpec(0);
    try std.testing.expectError(error.FileNotFound, loadModelConfig(std.testing.io, &spec, 1, tmp.dir, std.testing.allocator));
}

test "tile_handoff: loadModelConfig reads only its own instance's file" {
    // Instance 1's file is present; instance 0 must not fall back to it.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeInstanceFile(&tmp, 1, .embedding, validModelConfig(), 2);
    const spec = try modelSpec(0);
    try std.testing.expectError(error.FileNotFound, loadModelConfig(std.testing.io, &spec, 2, tmp.dir, std.testing.allocator));
}

test "tile_handoff: loadModelConfig fails on a swapped or stale file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spec = try modelSpec(0);

    // Bytes written for instance 1 saved under instance 0's name.
    const swapped = model_instances.encode(.{ .kind_id = 1, .tier = .embedding, .config = validModelConfig() }, 2);
    var file = try tmp.dir.createFile(std.testing.io, "tkmodl.0.config", .{});
    try file.writePositionalAll(std.testing.io, &swapped, 0);
    file.close(std.testing.io);
    try std.testing.expectError(error.ConfigKindIdMismatch, loadModelConfig(std.testing.io, &spec, 2, tmp.dir, std.testing.allocator));

    // Right instance, written for a run with three instances.
    try writeInstanceFile(&tmp, 0, .classifier_fast, validModelConfig(), 3);
    try std.testing.expectError(error.ConfigInstanceCountMismatch, loadModelConfig(std.testing.io, &spec, 2, tmp.dir, std.testing.allocator));
}

test "tile_handoff: loadModelConfig fails on bad magic, bad version, and a live provider" {
    const spec = try modelSpec(0);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var cfg = validModelConfig();
    cfg.magic = 0xdeadbeef;
    try writeInstanceFile(&tmp, 0, .low, cfg, 1);
    try std.testing.expectError(error.BadMagic, loadModelConfig(std.testing.io, &spec, 1, tmp.dir, std.testing.allocator));

    cfg = validModelConfig();
    cfg.version = c_abi.tkmodl.config_version + 1;
    try writeInstanceFile(&tmp, 0, .low, cfg, 1);
    try std.testing.expectError(error.BadVersion, loadModelConfig(std.testing.io, &spec, 1, tmp.dir, std.testing.allocator));

    cfg = validModelConfig();
    cfg.live_provider_enabled = 1;
    try writeInstanceFile(&tmp, 0, .low, cfg, 1);
    try std.testing.expectError(error.LiveProviderEnabled, loadModelConfig(std.testing.io, &spec, 1, tmp.dir, std.testing.allocator));
}

// ---------------------------------------------------------------------------
// tkdisp dispatch-template handoff (SEC-18): the loader refuses a missing or
// malformed tkdisp.template before anything reaches the C tile. The record's
// field-by-field checks are covered in tiles/event_spine/dispatch_template.zig.
// ---------------------------------------------------------------------------

test "tile_handoff: loadDispatchTemplate fails on a malformed template and on a missing file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const spec = try modelSpec(0);

    try std.testing.expectError(error.FileNotFound, loadDispatchTemplate(std.testing.io, &spec, tmp.dir, std.testing.allocator));

    var template = tiles.model_request_source.ModelRequestSource{};
    template.shape.fixtures = 1;
    var f = try tiles.dispatch_template.encode(template);
    f.tiers[0] = 0xff; // not a TkAgntModelTier
    var file = try tmp.dir.createFile(std.testing.io, tiles.dispatch_template.file_name, .{});
    try file.writePositionalAll(std.testing.io, std.mem.asBytes(&f), 0);
    file.close(std.testing.io);
    try std.testing.expectError(error.TemplateMalformed, loadDispatchTemplate(std.testing.io, &spec, tmp.dir, std.testing.allocator));
}

test "terminal session is required with tkterm and refused without it" {
    const term_tiles = [_]rt.tile.TileDescriptor{.{ .id = 0, .name = rt.tile_ids.tkterm }};
    const gate_tiles = [_]rt.tile.TileDescriptor{.{ .id = 0, .name = rt.tile_ids.tkgate }};
    const with_term = rt.topology.Topology{ .tiles = &term_tiles, .channels = &.{} };
    const without = rt.topology.Topology{ .tiles = &gate_tiles, .channels = &.{} };
    const good = terminal_session.TerminalSession{ .actor_id = 42, .role = .trading_ops_reviewer, .workflow = .trading_control };
    try std.testing.expectError(error.MissingTerminalSession, validateTerminal(.{}, with_term));
    try validateTerminal(.{ .terminal_session = good }, with_term);
    try std.testing.expectError(error.UnexpectedTerminalSession, validateTerminal(.{ .terminal_session = good }, without));
    try std.testing.expectError(error.InvalidTerminalSession, validateTerminal(.{ .terminal_session = .{ .actor_id = 0, .role = .trading_ops_reviewer, .workflow = .trading_control } }, with_term));
}

test {
    _ = model_instances;
    _ = agent_prompts;
    _ = agent_tier;
    _ = terminal_session;
}
