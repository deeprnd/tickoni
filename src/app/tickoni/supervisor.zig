/// Tickoni supervisor: starts every tile of one topology as its own OS process
/// over Firedancer Tango shared memory, watches their heartbeats and exits,
/// reads their CNC counters, and stops them.
///
/// It names no tile. What it knows of a tile comes from the topology (identity,
/// links, CPU placement), the tile registry (counters, link shape, event
/// gating) and tile_handoff.zig (per-tile configuration files). Every array
/// here is indexed by topology position except where a comment says Firedancer
/// index; `tile_cnc_idx` maps one to the other by `(name, kind_id)`.
const std = @import("std");
const builtin = @import("builtin");
const rt = @import("runtime");
const tiles_mod = @import("tiles");
const c_abi = @import("c_abi");
const util = @import("util");
const topologies = @import("topologies");
/// Tile registry for link cardinality, counters, event gating and launch validation.
pub const tile_registry = @import("tile_registry.zig");
/// Per-instance tkmodl configuration set; tests build `ProcessConfig.model_configs` from it.
pub const model_instances = @import("model_instances.zig");
pub const agent_prompts = @import("agent_prompts.zig");
pub const tile_handoff = @import("tile_handoff.zig");
const logger = @import("logger");

const Topology = rt.topology.Topology;
const TileHandle = rt.tile.TileHandle;
const TileState = rt.tile.TileState;

/// The run's identity: this binary's release under the configured manifest.
fn runIdentity(config: ProcessConfig) !rt.run_identity.RunIdentity {
    return rt.run_identity.RunIdentity.init(rt.release.version, rt.release.commit, config.manifest);
}

/// Configuration of one process-mode run.
pub const ProcessConfig = struct {
    /// Directory used for per-tile launch-spec files and as FD_SHMEM_PATH
    /// for the shared Tango workspace. Caller-owned and required — no
    /// silent default, per the fail-closed environment-configuration rule.
    run_dir: []const u8,
    /// The deployment manifest (rt.manifest), loaded and checked by the
    /// caller: `start-process --manifest <path>` in production, and
    /// `rt.manifest.testing` in tests. Required — no default, so no run starts
    /// without an approved environment. Its environment and id travel to every
    /// tile, and tkaudt records the id on every audit record.
    manifest: rt.manifest.Manifest,
    heartbeat_interval_ns: u64 = 20_000_000, // 20ms
    /// Supervisor classifies a tile as stale when its cnc heartbeat has
    /// not advanced for longer than this. 0 means derive a conservative
    /// default from heartbeat_interval_ns. The resolved value must remain
    /// below 2^31 milliseconds so wrapping heartbeat age is unambiguous.
    heartbeat_stale_after_ns: u64 = 0,
    /// Test-build faults, each aimed at one tile by its `(name, kind_id)`
    /// identity, never by its topology position. A fault for a tile the
    /// topology does not have is refused before anything starts.
    faults: []const TileFault = &.{},
    /// Test-build hook, every stem tile: the idle park timeout in nanoseconds
    /// instead of the default 10 ms (LaunchSpec.park_timeout_ns). 0 means the
    /// default. A run that raises it must raise heartbeat_stale_after_ns above
    /// it, since an idle parked tile heartbeats once per timeout.
    park_timeout_ns: u64 = 0,
    /// The run's event count: every event-gated tile (TileEntry.event_gated)
    /// stops once it has processed this many. The events themselves are not
    /// configuration: a producer publishes them on the ingress link. Nor is the
    /// trading policy: tkpoly starts with none and changes it only through an
    /// allowed policy update event from the terminal. At most
    /// `rt.topology_spec.max_event_count`.
    event_count: u64 = 10_000,
    /// Seed of tkcase's case-id generator. 0, the default, seeds it from the
    /// tile's tick counter, so every run opens its case under a fresh random
    /// id. A nonzero seed makes the case id, and so the audit chain, repeat
    /// across runs of the same inputs (the determinism tests fix it). Travels
    /// in TopologySpec.case_rng_seed.
    case_rng_seed: u64 = 0,
    /// Per-instance tkmodl configuration (tile_handoff.zig). Must match the
    /// topology's tkmodl tiles one-to-one.
    model_configs: []const model_instances.InstanceConfig = &.{},
    /// tkdisp's dispatch template (tile_handoff.zig). Required where the
    /// topology has tkdisp, refused elsewhere.
    dispatch_template: ?tiles_mod.model_request_source.ModelRequestSource = null,
    /// tkagnt's prompt table (tile_handoff.zig). Refused where the topology
    /// has no tkagnt.
    agent_prompts: []const []const u8 = &.{},
    /// The tier tkagnt starts serving chat requests at (tile_handoff.zig).
    /// Required where the topology has tkagnt, refused elsewhere; a chat tier
    /// one of `model_configs` serves.
    agent_tier: ?rt.model_tier.TkAgntModelTier = null,
    terminal_session: ?@import("terminal_session.zig").TerminalSession = null,
    /// Path to the tickoni-supervisor binary to self-exec per tile.
    /// Defaults to this process's own executable. Callers that are not that
    /// binary — such as `zig build integration-test`'s test runner — must set
    /// this explicitly, or every `__stem-run` re-exec would fail with
    /// "unrecognized command line argument".
    tile_exe_path: ?[]const u8 = null,
    /// When true, passes --verbose to child tile processes so their
    /// structured logger emits debug-level messages for troubleshooting.
    verbose: bool = false,
    /// Explicit name for the run's Tango workspace. Null takes the
    /// topology's workspace name and suffixes this process's PID, so parallel
    /// runs do not collide on one shared-memory region. Tests set a unique name.
    workspace_name: ?[]const u8 = null,
    /// Port for the metric tile's Prometheus HTTP server. Each integration
    /// test file should use a distinct port to avoid EADDRINUSE from
    /// TIME_WAIT on the previous test's socket.
    metric_port: u16 = 7999,

    fn handoffInputs(self: *const ProcessConfig) tile_handoff.RunInputs {
        return .{
            .model_configs = self.model_configs,
            .dispatch_template = self.dispatch_template,
            .agent_prompts = self.agent_prompts,
            .agent_tier = self.agent_tier,
            .terminal_session = self.terminal_session,
        };
    }

    fn faultFor(self: *const ProcessConfig, identity: rt.tile.TileIdentity) TileFault {
        for (self.faults) |f| {
            if (f.tile.eql(identity)) return f;
        }
        return .{ .tile = identity };
    }
};

/// A test-build fault for one tile, carried in its LaunchSpec.
pub const TileFault = struct {
    tile: rt.tile.TileIdentity,
    /// The tile exits(1) at this heartbeat; 0 never.
    crash_after_heartbeats: u32 = 0,
    /// The tile blocks forever after this many heartbeats; null never.
    stuck_after_heartbeats: ?u32 = null,
    /// SEC-20: what the tile does right after the allocation guard arms.
    alloc_guard_self_test: rt.launch_spec.AllocGuardSelfTest = .off,
};

pub const ChildOwnership = enum { vacant, owned, reaped, detached };

pub const ChildRecord = struct {
    child: ?std.process.Child = null,
    ownership: ChildOwnership = .vacant,
    numeric_pid: u64 = 0,
    halt_timestamp: ?i64 = null,
    force_action: ?util.process_api.TerminationAction = null,
    force_timestamp: ?i64 = null,
    terminal_observation: ?util.process_api.Observation = null,
    last_reap_error: ?util.process_api.ProcessError = null,
    reap_error_count: u32 = 0,
};

/// Firedancer tile index of each topology position, matched by `(name, kind_id)`.
/// Caller owns the result.
fn tileCncIndices(allocator: std.mem.Allocator, tiles: []const rt.tile.TileDescriptor, built: *const rt.topo_build.BuiltTopo) ![]usize {
    const out = try allocator.alloc(usize, tiles.len);
    errdefer allocator.free(out);
    for (tiles, out) |t, *fd_idx| {
        fd_idx.* = built.tileIdxByIdentity(t.identity());
        if (fd_idx.* == c_abi.topob.not_found) return error.TileKindIdMismatch;
    }
    return out;
}

/// Supervisor-owned state of a running process-mode topology.
const ProcessState = struct {
    /// The fd_topob-built topology backing this run's object layout.
    built_topo: rt.topo_build.BuiltTopo,
    /// Every workspace of the topology, attached here; indexed like the
    /// topology's own workspace list (`built_topo.wksp_idx` is the one the
    /// links and CNCs live in).
    wksps: []?*c_abi.wksp.Wksp,
    workspace_name: []u8,
    run_dir: []u8,
    /// Indexed by Firedancer tile index, like `cncs` and
    /// `built_topo.tile_infos`.
    cnc_gaddrs: []usize,
    /// Parent-side cnc joins, used to send the halt signal during stop.
    /// Indexed by Firedancer tile index; see `tile_cnc_idx`.
    cncs: []?*c_abi.cnc.Cnc,
    /// Firedancer tile index of the tile at each topology position. `children`
    /// and the supervisor's `handles` are indexed by topology position, but
    /// topo_build registers some tiles out of descriptor order, so the two
    /// orders can differ. Every lookup that pairs a handle or child with its
    /// CNC goes through this map.
    tile_cnc_idx: []usize,
    children: []ChildRecord,
    heartbeat_stale_after_ms: u32,
    /// Grace period between requesting HALT and force-terminating tiles already
    /// classified stale. Lets slow but healthy children observe HALT and exit
    /// cleanly before stopProcess escalates to the platform kill path.
    stop_grace_ns: u64,
    /// Whether this run's layout is shared-core and how many tiles are
    /// exclusive, shared and floating.
    placement_report: rt.cpu_placement.PlacementReport,
    /// Set true when any child has crashed. deinit then skips the CNC leaves:
    /// a crashed child may have torn its mappings down mid-write.
    has_child_crashed: bool = false,
    /// Per-refresh scratch for refreshProcessHealth, indexed by Firedancer
    /// tile index: true where this refresh must not read the tile's CNC.
    suppress_cnc: []bool,

    fn mainWksp(self: *const ProcessState) *c_abi.wksp.Wksp {
        return self.wksps[self.built_topo.wksp_idx].?;
    }

    /// Tears down resources only. Process ownership must have been resolved
    /// by stopProcess before shared memory can be released. boot.halt() frees
    /// the shared-memory segments even after a crash; skipping it would leave
    /// stale regions behind that poison the next run on the same run_dir.
    fn deinit(self: *ProcessState, allocator: std.mem.Allocator) void {
        if (!self.has_child_crashed) {
            for (self.cncs) |maybe_cnc| {
                if (maybe_cnc) |cnc| _ = c_abi.cnc.cncLeave(cnc);
            }
        }
        for (self.wksps) |maybe_wksp| {
            if (maybe_wksp) |wksp| _ = c_abi.wksp.wkspDetach(wksp);
        }
        c_abi.boot.halt();
        self.built_topo.deinit(allocator);
        allocator.free(self.wksps);
        allocator.free(self.cnc_gaddrs);
        allocator.free(self.cncs);
        allocator.free(self.tile_cnc_idx);
        allocator.free(self.children);
        allocator.free(self.suppress_cnc);
        allocator.free(self.workspace_name);
        allocator.free(self.run_dir);
    }
};

fn resolvedHeartbeatStaleAfterNs(config: ProcessConfig) u64 {
    if (config.heartbeat_stale_after_ns != 0) return config.heartbeat_stale_after_ns;
    return resolvedHeartbeatIntervalNs(config, 5);
}

/// Resolves one channel's mcache/dcache/fseq (created by topoWkspNew's
/// .new callbacks) into the gaddr-based LinkHandles shape children and
/// external producers join, with the wake object of every consumer tile of
/// the link, which a producer outside the tile graph rings after publishing.
/// Fails closed when a consumer has no wake object in the link's workspace.
fn channelHandles(state: *const ProcessState, ch: rt.link.Channel, i: usize) !rt.link.LinkHandles {
    const built_topo = state.built_topo;
    const ids = built_topo.link_obj_id[i];
    const wksp = state.mainWksp();
    var handles: rt.link.LinkHandles = .{
        .mcache_gaddr = c_abi.wksp.wkspGaddr(wksp, c_abi.topob.topoObjLaddr(built_topo.topo, ids.mcache_obj_id)),
        .dcache_gaddr = c_abi.wksp.wkspGaddr(wksp, c_abi.topob.topoObjLaddr(built_topo.topo, ids.dcache_obj_id)),
        .fseq_gaddr = c_abi.wksp.wkspGaddr(wksp, c_abi.topob.topoObjLaddr(built_topo.topo, ids.fseq_obj_id)),
        .depth = ch.depth,
        .mtu = ch.mtu,
    };
    var wake_obj: [rt.link.LinkHandles.max_consumer_wakes]usize = undefined;
    const wake_cnt = try c_abi.topob.topoLinkConsumerWakes(built_topo.topo, ids.mcache_obj_id, &wake_obj);
    for (wake_obj[0..wake_cnt], 0..) |obj, k| {
        if (c_abi.topob.topoObjWkspId(built_topo.topo, obj) != built_topo.wksp_idx) return error.WakeObjectOutsideLinkWorkspace;
        handles.wake_gaddrs[k] = c_abi.wksp.wkspGaddr(wksp, c_abi.topob.topoObjLaddr(built_topo.topo, obj));
    }
    return handles;
}

fn resolvedHeartbeatStaleAfterMs(config: ProcessConfig) !u32 {
    const stale_after_ns = resolvedHeartbeatStaleAfterNs(config);
    const stale_after_ms = stale_after_ns / std.time.ns_per_ms +
        @intFromBool(stale_after_ns % std.time.ns_per_ms != 0);
    if (stale_after_ms > std.math.maxInt(i32)) return error.HeartbeatStaleThresholdTooLarge;
    return @intCast(stale_after_ms);
}

fn heartbeatNowMs(now_ns: i64) ?u32 {
    if (now_ns < 0) return null;
    return @truncate(@as(u64, @intCast(now_ns)) / std.time.ns_per_ms);
}

fn heartbeatAgeMs(now_ms: u32, heartbeat_ms: u32) ?u32 {
    const age_ms: i32 = @bitCast(now_ms -% heartbeat_ms);
    if (age_ms <= 0) return null;
    return @intCast(age_ms);
}

fn resolvedStopGraceNs(config: ProcessConfig) u64 {
    const from_heartbeat = resolvedHeartbeatIntervalNs(config, 5);
    return @min(@max(from_heartbeat, 500 * std.time.ns_per_ms), 2 * std.time.ns_per_s);
}

fn resolvedHeartbeatIntervalNs(config: ProcessConfig, multiplier: u64) u64 {
    return std.math.mul(u64, config.heartbeat_interval_ns, multiplier) catch std.math.maxInt(u64);
}

/// Refuses a fault aimed at a tile the topology does not have.
fn validateFaults(topo: Topology, faults: []const TileFault) !void {
    for (faults) |f| {
        const found = for (topo.tiles) |t| {
            if (t.identity().eql(f.tile)) break true;
        } else false;
        if (!found) return error.FaultTileNotInTopology;
    }
}

/// Room for the widest decimal PID any supported OS issues (a u32 on Windows
/// and macOS, at most 2^22 on Linux), with its separator.
const pid_suffix_cap: usize = 1 + std.fmt.comptimePrint("{d}", .{std.math.maxInt(u32)}).len;
/// Longest workspace name `rt.link.WorkspaceName.parse` accepts.
const workspace_name_cap: usize = 32;

/// `<base>-<pid>`: the default workspace name of a run, unique per supervisor
/// process. Fails closed when the result does not fit `buf`.
fn pidSuffixedName(buf: []u8, base: []const u8, pid: u32) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}-{d}", .{ base, pid });
}

/// `<run_dir>/logs/supervisor.log`. Fails closed when the path does not fit
/// `buf`: a supervisor without its log is not started.
fn supervisorLogPath(buf: []u8, run_dir: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/logs/supervisor.log", .{run_dir});
}

/// Creates `run_dir`, its `.normal` FD_SHMEM_PATH and its `logs` directory;
/// fd_wksp_new_named and fd_log create neither.
fn createRunDirs(io: std.Io, allocator: std.mem.Allocator, run_dir: []const u8) !void {
    for ([_][]const u8{ "", "/.normal", "/logs" }) |sub| {
        const dir_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ run_dir, sub });
        defer allocator.free(dir_path);
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{});
        dir.close(io);
    }
}

/// Creates, attaches and formats every workspace of `built`, deleting a stale
/// one a crashed run left behind first (fd_wksp_new_named uses O_EXCL). Each
/// workspace is sized from fd_topob_finish's footprint plus 16 pages of
/// headroom and joined in `wksps[i]`, its topology index. On error every
/// workspace created so far is detached; `wksps` stays caller-owned.
fn createWorkspaces(built: *const rt.topo_build.BuiltTopo, wksps: []?*c_abi.wksp.Wksp) !void {
    const log = logger.get();
    std.debug.assert(wksps.len == c_abi.topob.topoWkspCnt(built.topo));
    @memset(wksps, null);
    errdefer for (wksps) |maybe_wksp| {
        if (maybe_wksp) |wksp| _ = c_abi.wksp.wkspDetach(wksp);
    };
    for (wksps, 0..) |*slot, wksp_idx| {
        var name_buf: [rt.topo_build.concrete_workspace_name_cap]u8 = undefined;
        const name_z = try rt.topo_build.concreteWorkspaceName(&name_buf, c_abi.topob.topoWkspName(built.topo, wksp_idx));
        if (c_abi.wksp.wkspExistsNamed(name_z)) _ = c_abi.wksp.wkspDeleteNamed(name_z);

        const footprint = c_abi.topob.topoWkspFootprint(built.topo, wksp_idx);
        if (footprint == 0) return error.WkspEmptyFootprint;
        const page_cnt = footprint / c_abi.wksp.shmem_normal_page_sz + 16;
        var sub_page_cnt = [_]usize{page_cnt};
        var sub_cpu_idx = [_]usize{0};
        const part_max = c_abi.topob.topoWkspPartMax(built.topo, wksp_idx);
        log.kvFmt("supervisor", "createWorkspaces", "workspace {s}: footprint={d} pages={d} part_max={d}", .{ name_z, footprint, page_cnt, part_max });
        if (c_abi.wksp.wkspNewNamed(name_z, c_abi.wksp.shmem_normal_page_sz, 1, &sub_page_cnt, &sub_cpu_idx, 0o600, 1, part_max) != 0) return error.WkspCreateFailed;
        const wksp = c_abi.wksp.wkspAttach(name_z) orelse return error.WkspAttachFailed;
        slot.* = wksp;

        // The fd_topo_wksp_t fields Firedancer's fd_topo_create_workspace sets,
        // so a child reading them during fd_topo_workspace_fill gets real values.
        c_abi.topob.topoWkspSetPtr(built.topo, wksp_idx, wksp);
        c_abi.topob.topoWkspSetPageCnt(built.topo, wksp_idx, page_cnt);
        c_abi.topob.topoWkspSetKnownFootprint(built.topo, wksp_idx, footprint);
        c_abi.topob.topoWkspSetNumaIdx(built.topo, wksp_idx, 0);
        // Instantiates every object of the workspace (mcache/dcache/fseq/
        // metrics/cnc; "tile" has no .new) through the topob callbacks that
        // computed the layout.
        c_abi.topob.topoWkspNew(built.topo, wksp_idx);
        // An error, not an assert: a release build compiles asserts out.
        if (!c_abi.topob.topoValidateWorkspaceJoined(built.topo, wksp_idx)) return error.WkspNotJoined;
    }
}

pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    handles: []TileHandle,
    /// Non-null while a process-mode topology is running.
    process_state: ?*ProcessState = null,
    /// The topology this supervisor runs, stored from init.
    topo: Topology,

    /// Runs topo.validate()'s structural checks (duplicate tile ids, channel
    /// depth/MTU shape, exclusive/shared CPU placement conflicts) and the tile
    /// registry's link-shape checks. Host-aware checks (is a declared CPU id
    /// available on this host) belong to startProcess.
    pub fn init(allocator: std.mem.Allocator, topo: Topology) !Supervisor {
        try topo.validate();
        try tile_registry.validate(topo);
        return initValidated(allocator, topo);
    }

    /// Test-only init for topologies the registry's link-shape rules do not
    /// describe (isolation tests that wire fewer links). Still runs
    /// topo.validate()'s structural checks; startProcess still refuses an
    /// unregistered tile.
    pub fn initForTest(allocator: std.mem.Allocator, topo: Topology) !Supervisor {
        try topo.validate();
        return initValidated(allocator, topo);
    }

    fn initValidated(allocator: std.mem.Allocator, topo: Topology) !Supervisor {
        const handles = try allocator.alloc(TileHandle, topo.tiles.len);
        for (handles, 0..) |*h, i| h.* = TileHandle.init(@intCast(i));
        return .{
            .allocator = allocator,
            .handles = handles,
            .topo = topo,
        };
    }

    /// A caller that started a run should stop it first; deinit stops a run
    /// still in flight (stopProcess failed with UnresolvedChild, or was never
    /// called) so the processes and shared memory are not leaked.
    pub fn deinit(self: *Supervisor) void {
        if (self.process_state != null) {
            self.stopProcess() catch |err| logger.get().err("supervisor", "deinit", @errorName(err));
        }
        std.debug.assert(self.process_state == null);
        self.allocator.free(self.handles);
    }

    // ── Process Spawning ──

    /// Starts every tile of the topology as a separate OS process connected by
    /// Firedancer Tango shared memory. Validates everything it can before it
    /// creates anything; on any error after that, everything it created is
    /// released.
    pub fn startProcess(self: *Supervisor, io: std.Io, config: ProcessConfig) !void {
        var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
        const test_id = if (rt.test_build.enabled) try rt.integration_log.inheritedId(&test_id_buf) else null;
        var test_log_path_buf: [rt.integration_log.path_cap]u8 = undefined;
        const test_log_path = if (test_id) |id| try rt.integration_log.path(&test_log_path_buf, id, if (builtin.is_test) .@"test" else .supervisor, @intCast(c_abi.sandbox.getpid())) else null;
        if (test_log_path) |path| try logger.get().attachFile(path);
        const log = logger.get();
        log.enter("supervisor", "startProcess");
        defer log.exit("supervisor", "startProcess");
        std.debug.assert(self.process_state == null);

        const placement_report = try self.validateStart(config);
        const heartbeat_stale_after_ms = try resolvedHeartbeatStaleAfterMs(config);

        var name_buf: [workspace_name_cap + pid_suffix_cap]u8 = undefined;
        const workspace_name = try self.runWorkspaceName(&name_buf, config);
        const channels = try self.runChannels(workspace_name);
        defer self.allocator.free(channels);
        const run_topo = Topology{ .tiles = self.topo.tiles, .channels = channels };

        try createRunDirs(io, self.allocator, config.run_dir);
        var log_path_buf: [rt.launch_spec.shmem_path_cap + 32]u8 = undefined;
        // The supervisor boots fd_util (logging, shared memory) without
        // becoming a tile; each child boots itself as its own tile.
        try rt.boot.bootLite(config.run_dir, if (test_log_path) |path| path else try supervisorLogPath(&log_path_buf, config.run_dir));
        var boot_needs_halt = true;
        errdefer if (boot_needs_halt) c_abi.boot.halt();

        // One tick rate for the whole run, measured here while no tile runs
        // and adopted by every tile from its launch spec (tile-orchestration.md,
        // "One tick rate per run").
        var tick_per_ns: rt.launch_spec.TickRate = undefined;
        tick_per_ns.mu = c_abi.tempo.tickPerNs(&tick_per_ns.sigma);
        log.kvFmt("supervisor", "startProcess", "tick_per_ns mu={e} sigma={e}", .{ tick_per_ns.mu, tick_per_ns.sigma });

        // Every self-exec'd child rebuilds this same topology with the same
        // inputs and gets byte-identical object offsets (topo_build.zig).
        const identity = try runIdentity(config);
        log.kvFmt("supervisor", "startProcess", "release={s} commit={s} environment={t} manifest={s}", .{
            identity.versionSlice(), identity.commitSlice(), config.manifest.environment, &identity.manifest_id,
        });
        var built = try rt.topo_build.build(self.allocator, run_topo, workspace_name, .{
            .metric_port = config.metric_port,
            .event_count = config.event_count,
            .case_seed = config.case_rng_seed,
            .identity = identity,
        });
        var built_owned_by_state = false;
        errdefer if (!built_owned_by_state) built.deinit(self.allocator);

        const wksps = try self.allocator.alloc(?*c_abi.wksp.Wksp, c_abi.topob.topoWkspCnt(built.topo));
        var wksps_owned_by_state = false;
        errdefer if (!wksps_owned_by_state) self.allocator.free(wksps);
        try createWorkspaces(&built, wksps);
        errdefer if (!wksps_owned_by_state) for (wksps) |maybe_wksp| {
            if (maybe_wksp) |wksp| _ = c_abi.wksp.wkspDetach(wksp);
        };

        const state = try self.allocator.create(ProcessState);
        errdefer if (!built_owned_by_state) self.allocator.destroy(state);
        state.* = try self.initProcessState(built, wksps, workspace_name, config, heartbeat_stale_after_ms, placement_report);
        built_owned_by_state = true;
        wksps_owned_by_state = true;
        self.process_state = state;
        boot_needs_halt = false;
        // stopProcess is best-effort cleanup; the outer error is what the caller sees.
        errdefer self.stopProcess() catch |err| log.err("supervisor", "startProcess", @errorName(err));

        try joinCncs(state);
        try self.writeHandoffs(io, config, workspace_name);
        try self.spawnTiles(io, state, config, channels, tick_per_ns);
    }

    /// Everything startProcess can check before it creates anything: the run
    /// inputs against the topology, the event count, the test faults, every
    /// tile's registration, and CPU placement against this host.
    fn validateStart(self: *const Supervisor, config: ProcessConfig) !rt.cpu_placement.PlacementReport {
        try tile_handoff.validate(config.handoffInputs(), self.topo);
        try rt.topology_spec.checkEventCount(config.event_count);
        try validateFaults(self.topo, config.faults);
        for (self.topo.tiles) |t| {
            _ = tile_registry.findById(t.name) orelse return error.UnregisteredTile;
        }
        // Fail closed on any tile placed on a CPU id this process cannot use,
        // before spawning anything (nothing is pinned; placement is declared
        // and validated only). Also runs topo.validate()'s structural
        // checks and reports the layout for diagnostics.
        var available_cpus: util.cpu.CpuSet = undefined;
        try util.cpu.getAffinity(0, &available_cpus);
        return rt.cpu_placement.validate(self.topo, &available_cpus);
    }

    /// The run's workspace name: `config.workspace_name`, or the topology's
    /// own workspace name suffixed with this process's PID.
    fn runWorkspaceName(self: *const Supervisor, buf: []u8, config: ProcessConfig) ![]const u8 {
        if (config.workspace_name) |name| return name;
        if (self.topo.channels.len == 0) return error.MissingWorkspaceName;
        const base = self.topo.channels[0].workspace_name.slice();
        if (base.len == 0) return error.MissingWorkspaceName;
        return pidSuffixedName(buf, base, @intCast(c_abi.sandbox.getpid()));
    }

    /// The topology's channels with every tango_shm link moved into the run's
    /// workspace. Caller owns the result.
    fn runChannels(self: *const Supervisor, workspace_name: []const u8) ![]rt.link.Channel {
        const parsed = try rt.link.WorkspaceName.parse(workspace_name);
        const channels = try self.allocator.alloc(rt.link.Channel, self.topo.channels.len);
        for (self.topo.channels, channels) |ch, *copy| {
            copy.* = ch;
            copy.workspace_name = parsed;
        }
        return channels;
    }

    fn initProcessState(
        self: *const Supervisor,
        built: rt.topo_build.BuiltTopo,
        wksps: []?*c_abi.wksp.Wksp,
        workspace_name: []const u8,
        config: ProcessConfig,
        heartbeat_stale_after_ms: u32,
        placement_report: rt.cpu_placement.PlacementReport,
    ) !ProcessState {
        const tile_cnt = self.topo.tiles.len;
        const a = self.allocator;
        const tile_cnc_idx = try tileCncIndices(a, self.topo.tiles, &built);
        errdefer a.free(tile_cnc_idx);
        const cnc_gaddrs = try a.alloc(usize, tile_cnt);
        errdefer a.free(cnc_gaddrs);
        const cncs = try a.alloc(?*c_abi.cnc.Cnc, tile_cnt);
        errdefer a.free(cncs);
        const children = try a.alloc(ChildRecord, tile_cnt);
        errdefer a.free(children);
        const suppress_cnc = try a.alloc(bool, tile_cnt);
        errdefer a.free(suppress_cnc);
        const name_copy = try a.dupe(u8, workspace_name);
        errdefer a.free(name_copy);
        const run_dir_copy = try a.dupe(u8, config.run_dir);
        @memset(cnc_gaddrs, 0);
        @memset(cncs, null);
        @memset(children, .{});
        @memset(suppress_cnc, false);
        return .{
            .built_topo = built,
            .wksps = wksps,
            .workspace_name = name_copy,
            .run_dir = run_dir_copy,
            .cnc_gaddrs = cnc_gaddrs,
            .cncs = cncs,
            .tile_cnc_idx = tile_cnc_idx,
            .children = children,
            .heartbeat_stale_after_ms = heartbeat_stale_after_ms,
            .stop_grace_ns = resolvedStopGraceNs(config),
            .placement_report = placement_report,
            .suppress_cnc = suppress_cnc,
        };
    }

    /// Resolves every tile's CNC (created by topoWkspNew) into the gaddr form
    /// LaunchSpec carries, and joins it parent-side so stopProcess can signal
    /// HALT. Both arrays are indexed by Firedancer tile index.
    fn joinCncs(state: *ProcessState) !void {
        const built = state.built_topo;
        for (state.cnc_gaddrs, state.cncs, 0..) |*gaddr, *maybe_cnc, fd_idx| {
            const laddr = c_abi.topob.topoObjLaddr(built.topo, built.cnc_obj_id[fd_idx]);
            gaddr.* = c_abi.wksp.wkspGaddr(state.mainWksp(), laddr);
            maybe_cnc.* = c_abi.cnc.cncJoin(laddr) orelse return error.CncJoinFailed;
        }
    }

    /// Writes the files every child reads back before it starts: the topology
    /// spec it rebuilds the layout from, and each tile's configuration handoff.
    fn writeHandoffs(self: *const Supervisor, io: std.Io, config: ProcessConfig, workspace_name: []const u8) !void {
        try tile_handoff.write(io, std.Io.Dir.cwd(), config.run_dir, config.handoffInputs(), self.topo);

        const topology_spec_path = try std.fmt.allocPrint(self.allocator, "{s}/topology.spec", .{config.run_dir});
        defer self.allocator.free(topology_spec_path);
        var topology_spec = try rt.topology_spec.TopologySpec.fromTopology(self.topo, config.metric_port, config.event_count, try runIdentity(config));
        topology_spec.case_rng_seed = config.case_rng_seed;
        // The run's workspace name, so each child joins this run's region.
        topology_spec.workspace_name = try rt.link.WorkspaceName.parse(workspace_name);
        try topology_spec.writeToFile(io, std.Io.Dir.cwd(), topology_spec_path);
    }

    /// Writes each tile's LaunchSpec, carrying the run's `tick_per_ns`, and
    /// spawns it: this executable, re-run as `__stem-run <spec>`, with an
    /// explicit minimal environment.
    fn spawnTiles(self: *Supervisor, io: std.Io, state: *ProcessState, config: ProcessConfig, channels: []const rt.link.Channel, tick_per_ns: rt.launch_spec.TickRate) !void {
        const log = logger.get();
        const link_handles = try self.allocator.alloc(rt.link.LinkHandles, channels.len);
        defer self.allocator.free(link_handles);
        for (link_handles, channels, 0..) |*lh, ch, i| lh.* = try channelHandles(state, ch, i);

        var self_exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_exe_path = config.tile_exe_path orelse try util.process.selfExePath(&self_exe_path_buf);
        const launch_workspace_name = try rt.link.WorkspaceName.parse(state.workspace_name);

        log.kvFmt("supervisor", "spawnTiles", "starting tiles: tile_cnt={d}", .{self.topo.tiles.len});
        for (self.handles, self.topo.tiles, 0..) |*h, tile, i| {
            const fault = config.faultFor(tile.identity());
            const spec = try rt.launch_spec.LaunchSpec.init(.{
                .tile_idx = @intCast(i),
                .tile_id = tile.name,
                .tile_kind_id = tile.kind_id,
                .cpu_placement = tile.cpu_placement,
                .workspace_name = launch_workspace_name,
                .cnc_gaddr = state.cnc_gaddrs[state.tile_cnc_idx[i]],
                .shmem_path = config.run_dir,
                .heartbeat_interval_ns = config.heartbeat_interval_ns,
                .tick_per_ns = tick_per_ns,
                .crash_after_heartbeats = fault.crash_after_heartbeats,
                .stuck_after_heartbeats = fault.stuck_after_heartbeats,
                .alloc_guard_self_test = fault.alloc_guard_self_test,
                .park_timeout_ns = config.park_timeout_ns,
                .channels = channels,
                .link_handles = link_handles,
            });
            const spec_path = try std.fmt.allocPrint(self.allocator, "{s}/tile_{d}.spec", .{ config.run_dir, i });
            defer self.allocator.free(spec_path);
            try spec.writeToFile(io, std.Io.Dir.cwd(), spec_path);

            var env = try self.childEnvironment();
            defer env.deinit();
            var argv_buf: TileArgvBuf = undefined;
            const child = try std.process.spawn(io, .{
                .argv = tileArgv(&argv_buf, self_exe_path, spec_path, config.verbose or (rt.test_build.enabled and logger.isDebugConfigured())),
                .environ_map = &env,
            });
            log.kvFmt("supervisor", "spawnTiles", "tile={s}#{d} tile_idx={d} pid={any} spec={s}", .{ tile.name.slice(), tile.kind_id, i, child.id, spec_path });
            h.pid = child.id;
            h.cpu_placement = tile.cpu_placement;
            h.state = .running;
            state.children[i] = .{
                .child = child,
                .ownership = .owned,
                .numeric_pid = if (child.id) |pid| util.os_api.processDiagnosticPid(pid) else 0,
            };
        }
    }

    /// A tile's explicit, minimal environment: the tile reads its shmem path
    /// from its launch spec, not from an inherited environment (no inherited
    /// PATH, secrets, or parent env state). Two exceptions follow.
    fn childEnvironment(self: *const Supervisor) !std.process.Environ.Map {
        var env = std.process.Environ.Map.init(self.allocator);
        errdefer env.deinit();
        // Test builds only: ZIG_* vars from the parent, so Zig's debug
        // allocator, sanitizer config and leak detection apply to tile
        // children (SEC-20). Production children get none.
        if (rt.test_build.enabled) try util.os_api.putEnvWithPrefix(&env, "ZIG_");
        if (rt.test_build.enabled) {
            var test_id_buf: [rt.integration_log.max_id_len]u8 = undefined;
            if (try rt.integration_log.inheritedId(&test_id_buf)) |id| try env.put(rt.integration_log.env_name, id);
        }
        // Winsock provider DLL initialization on Windows requires the
        // Windows runtime root variables.
        if (builtin.os.tag == .windows) {
            if (std.c.getenv("SystemRoot")) |value| try env.put("SystemRoot", std.mem.span(value));
            if (std.c.getenv("WINDIR")) |value| try env.put("WINDIR", std.mem.span(value));
            if (std.c.getenv("SystemDrive")) |value| try env.put("SystemDrive", std.mem.span(value));
            if (std.c.getenv("PATH")) |value| try env.put("PATH", std.mem.span(value));
        }
        return env;
    }

    // ── Child Lifecycle ──

    fn updateHandleForOutcome(self: *Supervisor, i: usize, outcome: util.process_api.ProcessOutcome) void {
        // Preserve a real crash: once the supervisor has classified a tile as
        // crashed, subsequent reaps (e.g. during stopProcess teardown) must not
        // overwrite it. The stale-recovery paths below are only valid for tiles
        // that were stale when stopProcess started.
        if (self.handles[i].state == .crashed) return;
        switch (outcome) {
            .clean_stop, .intentional_termination => {
                // A clean exit after stopProcess() is a normal stop even if
                // refreshProcessHealth() transiently marked the tile stale
                // before the halt/reap completed.
                self.handles[i].state = .stopped;
                self.handles[i].crashed_because = .none;
            },
            .crash_exit => |code| {
                // A non-zero process exit is definitive crash evidence. A
                // stale heartbeat may be how we first noticed the tile, but
                // must not hide its eventual exit status.
                self.handles[i].state = .crashed;
                self.handles[i].exit_code = code;
                self.handles[i].crashed_because = .exit_code;
            },
            .crash_signal => {
                self.handles[i].state = .crashed;
                self.handles[i].crashed_because = .signal;
            },
            .nonterminal_stop => {},
        }
    }

    fn retainObservation(handle: *TileHandle, observation: util.process_api.Observation) void {
        handle.observation = switch (observation) {
            .exited => |code| .{ .exited = code },
            .signaled => |signal| .{ .signaled = signal },
            .stopped => |signal| .{ .stopped = signal },
        };
    }

    fn retainAction(handle: *TileHandle, action: util.process_api.TerminationAction) void {
        handle.termination_action = switch (action) {
            .signal => |signal| .{ .signal = signal },
            .exit_code => |code| .{ .exit_code = code },
        };
    }

    fn retainError(handle: *TileHandle, err: util.process_api.ProcessError) void {
        handle.last_process_error = .{
            .category = @backingInt(err.category),
            .native_code = err.native_code,
        };
    }

    fn recordPollResult(self: *Supervisor, i: usize, result: util.process_api.PollResult) void {
        const state = self.process_state orelse return;
        const record = &state.children[i];
        switch (result) {
            .running => {},
            .no_child => {
                record.ownership = .detached;
                record.child = null;
                if (self.handles[i].state != .crashed) self.handles[i].state = .detached;
            },
            .failed => |err| {
                record.last_reap_error = err;
                record.reap_error_count +|= 1;
                retainError(&self.handles[i], err);
            },
            .observation => |observation| {
                retainObservation(&self.handles[i], observation);
                switch (observation) {
                    .stopped => {},
                    .exited, .signaled => {
                        record.terminal_observation = observation;
                        record.ownership = .reaped;
                        record.child = null;
                        self.updateHandleForOutcome(i, util.process_api.classify(observation, record.force_action));
                    },
                }
            },
        }
        if (self.handles[i].state == .crashed) state.has_child_crashed = true;
    }

    /// Polls child `i` once if this supervisor still owns it, and returns what
    /// the poll observed (null when there was nothing to poll).
    fn pollChild(self: *Supervisor, i: usize) ?util.process_api.PollResult {
        const state = self.process_state orelse return null;
        const record = &state.children[i];
        if (record.ownership != .owned) return null;
        const child = &(record.child orelse return null);
        const result = util.process_api.tryReapNoHang(child);
        self.recordPollResult(i, result);
        return result;
    }

    /// Polls every owned child once; true while any is still owned.
    fn pollAllOwned(self: *Supervisor) bool {
        const state = self.process_state orelse return false;
        for (state.children, 0..) |_, i| _ = self.pollChild(i);
        return for (state.children) |record| {
            if (record.ownership == .owned) break true;
        } else false;
    }

    pub fn reapExitedChildrenNoHang(self: *Supervisor) void {
        _ = self.pollAllOwned();
    }

    // ── Health Monitoring ──

    /// Reaps every child, then marks stale each running tile whose CNC
    /// heartbeat has not advanced for longer than the stale threshold.
    pub fn refreshProcessHealth(self: *Supervisor) void {
        const state = self.process_state orelse return;
        const now_ms = heartbeatNowMs(util.process.monotonicNanos()) orelse return;
        @memset(state.suppress_cnc, false);
        for (state.children, 0..) |_, i| {
            const fd_idx = state.tile_cnc_idx[i];
            const result = self.pollChild(i) orelse {
                state.suppress_cnc[fd_idx] = true;
                continue;
            };
            if (result != .running or self.handles[i].state == .crashed) state.suppress_cnc[fd_idx] = true;
        }
        for (self.handles, 0..) |*h, i| {
            const fd_idx = state.tile_cnc_idx[i];
            if (h.state != .starting and h.state != .running) continue;
            if (state.suppress_cnc[fd_idx]) continue;
            const cnc = state.cncs[fd_idx] orelse continue;
            if (heartbeatIsStale(cnc, now_ms, state.heartbeat_stale_after_ms)) {
                logger.get().kvFmt("supervisor", "refreshProcessHealth", "tile {d} marked stale", .{i});
                h.state = .stale;
                h.crashed_because = .stale;
            }
        }
    }

    /// Whether a tile's CNC heartbeat is older than `stale_after_ms`. A process
    /// can spend substantial time rebuilding and joining the topology before
    /// its tile reaches RUN (notably on the Windows ARM lane), so staleness is
    /// judged only once the tile has entered RUN. Tickoni stores wrapping u32
    /// milliseconds in the heartbeat; a signed modular delta keeps wraparound
    /// unambiguous while the threshold stays below half the u32 range.
    fn heartbeatIsStale(cnc: *c_abi.cnc.Cnc, now_ms: u32, stale_after_ms: u32) bool {
        if (c_abi.cnc.signalQuery(cnc) != c_abi.cnc.signal_run) return false;
        const heartbeat_age_ms = heartbeatAgeMs(now_ms, c_abi.cnc.heartbeatQuery(cnc)) orelse return false;
        return heartbeat_age_ms > stale_after_ms;
    }

    /// Whether the run is complete: every event-gated tile (one that stops
    /// itself once it has processed the run's event count,
    /// TileEntry.event_gated) has exited cleanly. A topology without an
    /// event-gated tile never completes on its own; it runs until stopped.
    /// Reaps every child first.
    pub fn runComplete(self: *Supervisor) bool {
        self.reapExitedChildrenNoHang();
        return runCompleteFor(self.topo, self.handles);
    }

    // ── Metrics Snapshotting ──

    /// Every tile's CNC counters, as the registry maps them, read across the
    /// process boundary. Must be called before stopProcess, which leaves every
    /// cnc join and detaches the workspaces.
    pub const ProcessMetricSnapshot = struct {
        /// Events tkgate forwarded to tkings.
        api_published: u64 = 0,
        /// Fragments tkgate dropped for their wire shape (never reached tkings).
        api_wire_invalid: u64 = 0,
        term_forwarded: u64 = 0,
        term_stamped: u64 = 0,
        transport_dropped: u64 = 0,
        // Spine counters (tkings → tknorm → tkdedu → tkpoly → tkaudt).
        produced: u64 = 0,
        /// Fragments tkings dropped for their framing (never entered the spine).
        ingest_invalid: u64 = 0,
        normalized: u64 = 0,
        invalid: u64 = 0,
        duplicates: u64 = 0,
        /// Summed over every tile that publishes it: tkpoly's order decisions
        /// and each tkmodl's served and refused requests.
        allowed: u64 = 0,
        denied: u64 = 0,
        /// tkpoly: policy update events applied and denied, and the trading policy
        /// it holds: a limit per currency (0 while that currency has none).
        policy_updates_applied: u64 = 0,
        policy_updates_denied: u64 = 0,
        /// One limit per currency, indexed by Currency.index().
        policy_limit_cents: [c_abi.currency.count]u64 = @splat(0),
        policy_version: u64 = 0,
        audited: u64 = 0,
        // Observer counters (tkrepl, metric, tkdiag)
        replay_checked: u64 = 0,
        replay_match: u64 = 0,
        metric_snapshots: u64 = 0,
        diag_crash_count: u64 = 0,
        diag_sandbox_count: u64 = 0,
        // tkdiag fan-in counters: tiles that reported, and fragments accepted
        // and refused (tk_diag_stem.c)
        diag_tiles_reporting: u64 = 0,
        diag_fragments_accepted: u64 = 0,
        diag_fragments_rejected: u64 = 0,
        metric_boot_timestamp: u64 = 0,
        // tkagnt agent-worker counters
        agent_dispatched: u64 = 0,
        agent_results: u64 = 0,
        agent_denied: u64 = 0,
        agent_tokens: u64 = 0,
        agent_embeddings: u64 = 0,
        /// tkcase: event fragments forwarded, summed over tkpoly and tkdisp.
        forwarded: u64 = 0,
        // tkdisp agent requests sent; tktool and tkadpt fragments consumed
        dispatch_scheduled: u64 = 0,
        tool_consumed: u64 = 0,
        adapter_consumed: u64 = 0,
        // tkport exposure replies
        port_answered: u64 = 0,
        port_unknown: u64 = 0,
        port_rejected: u64 = 0,

        /// Records `value`, read from the CNC slot `c` names. `allowed` and
        /// `denied` are summed over the tiles that publish them; every other
        /// field has one writer, and its value is set.
        pub fn apply(self: *@This(), c: tile_registry.CounterSchemaEntry, value: u64) void {
            switch (c.field) {
                .produced => self.produced = value,
                .ingest_invalid => self.ingest_invalid = value,
                .api_published => self.api_published = value,
                .api_wire_invalid => self.api_wire_invalid = value,
                .term_forwarded => self.term_forwarded = value,
                .term_stamped => self.term_stamped = value,
                .transport_dropped => self.transport_dropped = value,
                .normalized => self.normalized = value,
                .invalid => self.invalid = value,
                .duplicates => self.duplicates = value,
                .allowed => self.allowed += value,
                .denied => self.denied += value,
                .policy_updates_applied => self.policy_updates_applied = value,
                .policy_updates_denied => self.policy_updates_denied = value,
                .policy_limit_cents => self.policy_limit_cents[c.lane] = value,
                .policy_version => self.policy_version = value,
                .audited => self.audited = value,
                .replay_checked => self.replay_checked = value,
                .replay_match => self.replay_match = value,
                .metric_snapshots => self.metric_snapshots = value,
                .diag_crashed_tile => self.diag_crash_count = value,
                .diag_sandbox_failures => self.diag_sandbox_count = value,
                .diag_tiles_reporting => self.diag_tiles_reporting = value,
                .diag_fragments_accepted => self.diag_fragments_accepted = value,
                .diag_fragments_rejected => self.diag_fragments_rejected = value,
                .metric_boot_timestamp => self.metric_boot_timestamp = value,
                .agent_dispatched => self.agent_dispatched = value,
                .agent_results => self.agent_results = value,
                .agent_denied => self.agent_denied = value,
                .agent_tokens => self.agent_tokens = value,
                .agent_embeddings => self.agent_embeddings = value,
                .forwarded => self.forwarded = value,
                .dispatch_scheduled => self.dispatch_scheduled = value,
                .tool_consumed => self.tool_consumed = value,
                .adapter_consumed => self.adapter_consumed = value,
                .port_answered => self.port_answered = value,
                .port_unknown => self.port_unknown = value,
                .port_rejected => self.port_rejected = value,
            }
        }

        /// The limit tkpoly holds for `cur`, 0 while it has none.
        pub fn policyLimitCents(self: *const @This(), cur: c_abi.currency.Currency) u64 {
            return self.policy_limit_cents[cur.index()];
        }

        /// Whether tkpoly holds a policy for `cur` (a created or updated limit
        /// is > 0, so a nonzero gauge means present).
        pub fn policyPresent(self: *const @This(), cur: c_abi.currency.Currency) bool {
            return self.policy_limit_cents[cur.index()] != 0;
        }
    };

    /// One tile's registry counters and their current values, in registry order.
    pub const TileCounters = struct {
        entry: *const tile_registry.TileEntry,
        values: [rt.cnc_counters.app_counter_cap]u64 = @splat(0),

        pub fn value(self: *const TileCounters, i: usize) u64 {
            return self.values[i];
        }
    };

    /// What a snapshot may read of a tile's CNC: its live counters, its final
    /// counters (the process has exited and its CNC is still mapped here), or
    /// nothing.
    const CncReadable = enum { live, final, none };

    /// Polls child `i` and says what of its CNC may be read. A crashed tile's
    /// live counters are not read; its final ones are.
    fn cncReadable(self: *Supervisor, i: usize) CncReadable {
        const state = self.process_state.?;
        const record = &state.children[i];
        if (record.ownership != .owned) {
            const observation = record.terminal_observation orelse return .none;
            return switch (observation) {
                .exited, .signaled => .final,
                .stopped => .none,
            };
        }
        const result = self.pollChild(i) orelse return .none;
        const readable: CncReadable = switch (result) {
            .running => .live,
            .observation => |observation| switch (observation) {
                .stopped => .none,
                .exited, .signaled => .final,
            },
            .no_child, .failed => .none,
        };
        if (readable == .live and self.handles[i].state == .crashed) return .none;
        return readable;
    }

    /// The registry entry and CNC of the tile at topology position `i`, or null
    /// when it has no CNC join.
    fn tileCnc(self: *const Supervisor, i: usize) ?struct { entry: *const tile_registry.TileEntry, cnc: *c_abi.cnc.Cnc } {
        const state = self.process_state.?;
        const fd_idx = state.tile_cnc_idx[i];
        const cnc = state.cncs[fd_idx] orelse return null;
        const entry = tile_registry.findById(state.built_topo.tile_infos[fd_idx].tile_id) orelse return null;
        return .{ .entry = entry, .cnc = cnc };
    }

    pub fn snapshotProcessMetrics(self: *Supervisor) ProcessMetricSnapshot {
        var snap = ProcessMetricSnapshot{};
        const state = self.process_state orelse return snap;
        for (state.children, 0..) |_, i| {
            if (self.cncReadable(i) == .none) continue;
            const tile = self.tileCnc(i) orelse continue;
            for (tile.entry.counters) |c| snap.apply(c, rt.cnc_counters.appCounterRead(tile.cnc, c.idx));
        }
        return snap;
    }

    /// The live registry counters of the tile at topology position
    /// `tile_idx`. error.CncUnreadable when the tile has stopped, crashed or
    /// was never started.
    pub fn tileCounters(self: *Supervisor, tile_idx: usize) !TileCounters {
        if (self.process_state == null) return error.NoProcessState;
        if (self.cncReadable(tile_idx) != .live) return error.CncUnreadable;
        const tile = self.tileCnc(tile_idx) orelse return error.CncUnreadable;
        var out = TileCounters{ .entry = tile.entry };
        for (tile.entry.counters, 0..) |c, i| out.values[i] = rt.cnc_counters.appCounterRead(tile.cnc, c.idx);
        return out;
    }

    /// The CPU placement layout validated at start time (exclusive/shared/
    /// floating counts and whether the layout is shared-core). Null when no
    /// process-mode topology has been started.
    pub fn processPlacementReport(self: *const Supervisor) ?rt.cpu_placement.PlacementReport {
        const state = self.process_state orelse return null;
        return state.placement_report;
    }

    /// The shared-memory handles of topology channel `channel_idx`, resolved in
    /// the supervisor's own workspace join. This is how a producer outside the
    /// tile graph (a test harness, later tkrepl replay) joins a link whose
    /// `src_idx` is `rt.link.external_src`. Fails when no process-mode
    /// topology has been started, the index is out of range, or a consumer of
    /// the link has no wake object.
    pub fn linkHandles(self: *const Supervisor, channel_idx: usize) !rt.link.LinkHandles {
        const state = self.process_state orelse return error.NoProcessState;
        if (channel_idx >= self.topo.channels.len) return error.ChannelOutOfRange;
        return channelHandles(state, self.topo.channels[channel_idx], channel_idx);
    }

    /// The workspace the run's links and CNCs live in, joined by this process.
    /// This is what a producer outside the tile graph joins `linkHandles`
    /// against. Null when no process-mode topology has been started.
    pub fn mainWorkspace(self: *const Supervisor) ?*c_abi.wksp.Wksp {
        const state = self.process_state orelse return null;
        return state.mainWksp();
    }

    /// Returns the underlying fd_topo_t built at start time, for post-run
    /// verification (workspace join, object placement). Null when no
    /// process-mode topology has been started.
    pub fn getTopo(self: *const Supervisor) ?*c_abi.topob.Topo {
        const state = self.process_state orelse return null;
        return state.built_topo.topo;
    }

    // ── Shutdown Coordination ──

    /// Signals every tile to halt via its cnc (crash-only shutdown, not a
    /// POSIX signal — matches fd_cnc's own command/control model), waits for
    /// exit within a grace period, force-terminates survivors, and tears down
    /// the shared workspaces. Sibling tiles are not touched by one tile's
    /// crash. A second call is a no-op.
    pub fn stopProcess(self: *Supervisor) !void {
        const log = logger.get();
        log.enter("supervisor", "stopProcess");
        defer log.exit("supervisor", "stopProcess");
        const state = self.process_state orelse return;

        // Observe every child before touching CNC memory; HALT goes only to
        // children this supervisor still owns.
        _ = self.pollAllOwned();
        signalHalt(state);
        self.waitForOwned(state.stop_grace_ns);
        self.forceTerminateSurvivors(state);
        // One collective deadline bounds all survivors, rather than granting
        // five seconds independently to each child.
        self.waitForOwned(5 * std.time.ns_per_s);
        _ = self.pollAllOwned();

        const unresolved = self.markUnresolved(state);
        state.deinit(self.allocator);
        // Null after deinit so a second call hits the early return above
        // instead of double-freeing.
        self.process_state = null;
        self.allocator.destroy(state);
        if (unresolved) return error.UnresolvedChild;
    }

    /// Sets HALT in every owned tile's CNC, then wakes each one, so an idle
    /// topology shuts down without waiting out its park timeouts (plan
    /// doc/execution/plans/stem-idle-park-wake.md, "HALT and external
    /// producers"). The fence orders every HALT before the rings: a tile that
    /// parked before it is rung, one that parks after it sees HALT in its
    /// re-check. A tile whose wake object cannot be joined still sees HALT
    /// within one park timeout.
    fn signalHalt(state: *ProcessState) void {
        const log = logger.get();
        const halt_time = util.process.monotonicNanos();
        for (state.children, 0..) |*record, i| {
            if (record.ownership != .owned) continue;
            record.halt_timestamp = halt_time;
            if (state.cncs[state.tile_cnc_idx[i]]) |cnc| c_abi.cnc.signal(cnc, c_abi.cnc.signal_halt);
        }
        c_abi.wake.fence();
        for (state.children, 0..) |*record, i| {
            if (record.ownership != .owned) continue;
            var w = c_abi.wake.joinTile(state.built_topo.topo, state.tile_cnc_idx[i]) catch {
                var msg_buf: [128]u8 = undefined;
                log.err("supervisor", "signalHalt", std.fmt.bufPrint(&msg_buf, "no wake object joined for tile {d}; it sees HALT within one park timeout", .{i}) catch "no wake object joined for a tile");
                continue;
            };
            c_abi.wake.ring(&w);
            c_abi.wake.leave(&w);
        }
    }

    /// Polls every 5 ms until no child is owned or `timeout_ns` has passed.
    fn waitForOwned(self: *Supervisor, timeout_ns: u64) void {
        const deadline = util.process.monotonicNanos() + @as(i64, @intCast(timeout_ns));
        while (util.process.monotonicNanos() < deadline) {
            if (!self.pollAllOwned()) break;
            util.process.sleepNanos(5 * std.time.ns_per_ms);
        }
    }

    /// One force request per survivor, each immediately after a final poll
    /// that closes the poll/force race.
    fn forceTerminateSurvivors(self: *Supervisor, state: *ProcessState) void {
        for (state.children, 0..) |*record, i| {
            _ = self.pollChild(i);
            if (record.ownership != .owned) continue;
            const child = record.child orelse continue;
            const pid = child.id orelse continue;
            switch (util.process_api.forceTerminate(pid)) {
                .accepted => |action| {
                    record.force_action = action;
                    record.force_timestamp = util.process.monotonicNanos();
                    retainAction(&self.handles[i], action);
                },
                .failed => {},
            }
        }
    }

    /// Marks and logs every child still owned after the force deadline; true
    /// when there is one.
    fn markUnresolved(self: *Supervisor, state: *ProcessState) bool {
        var unresolved = false;
        for (state.children, 0..) |*record, i| {
            if (record.ownership != .owned) continue;
            unresolved = true;
            self.handles[i].state = .unresolved;
            var buf: [128]u8 = undefined;
            // The fixed text fits; only the numbers vary, and they are bounded.
            const msg = std.fmt.bufPrint(&buf, "unresolved child: tile_idx={d} pid={d} retries={d}", .{ i, record.numeric_pid, record.reap_error_count }) catch unreachable;
            logger.get().err("supervisor", "stopProcess", msg);
        }
        return unresolved;
    }

    /// Returns the current handle slice — a read-only snapshot of tile states.
    pub fn monitor(self: *const Supervisor) []const TileHandle {
        return self.handles;
    }

    /// The topology position (and handle index) of the tile with `identity`,
    /// or null when the topology has no such tile.
    pub fn positionOf(self: *const Supervisor, identity: rt.tile.TileIdentity) ?usize {
        for (self.topo.tiles, 0..) |t, i| {
            if (t.identity().eql(identity)) return i;
        }
        return null;
    }

    // ── Operator Reporting ──

    /// Writes one line per tile whose state differs from `last[i]`, then
    /// records the current state in `last`. Pair it with `hasCrashed`, which
    /// reaps and refreshes the handles first. `last` has one entry per tile.
    pub fn writeTileStateChanges(self: *const Supervisor, last: []TileState, w: *std.Io.Writer) std.Io.Writer.Error!void {
        std.debug.assert(last.len == self.handles.len);
        for (self.handles, last) |h, *prev| {
            if (h.state == prev.*) continue;
            try w.print("  tile={s} idx={d} state={s}->{s}", .{
                self.topo.tiles[h.tile_idx].name.slice(), h.tile_idx, @tagName(prev.*), @tagName(h.state),
            });
            try writeCrashCause(h, w);
            try w.writeAll("\n");
            prev.* = h.state;
        }
    }

    /// Writes one line per crashed tile, with why it is crashed, and returns
    /// how many there are. The handles outlive `stopProcess`, so this reports
    /// a run after it has been stopped.
    pub fn writeCrashedTiles(self: *const Supervisor, w: *std.Io.Writer) std.Io.Writer.Error!usize {
        var crashed: usize = 0;
        for (self.handles) |h| {
            if (h.state != .crashed) continue;
            crashed += 1;
            try w.print("  crashed: tile={s} idx={d} pid={?}", .{ self.topo.tiles[h.tile_idx].name.slice(), h.tile_idx, h.pid });
            try writeCrashCause(h, w);
            try w.writeAll("\n");
        }
        return crashed;
    }

    /// ` crashed_because=<reason>` plus the exit code or signal that proves
    /// it, for a crashed or stale tile; nothing otherwise.
    fn writeCrashCause(h: TileHandle, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (h.state != .crashed and h.state != .stale) return;
        try w.print(" crashed_because={s}", .{@tagName(h.crashed_because)});
        switch (h.crashed_because) {
            .exit_code => try w.print(" exit_code={d}", .{h.exit_code}),
            .signal => if (h.observation) |o| switch (o) {
                .signaled => |sig| try w.print(" signal={d}", .{sig}),
                .exited, .stopped => {},
            },
            .none, .stale => {},
        }
    }

    /// Check if any tile has crashed. Reaps children and refreshes health
    /// before checking so stale children that died during the poll window
    /// are detected. Returns true if any tile is in .crashed state.
    pub fn hasCrashed(self: *Supervisor) bool {
        self.refreshProcessHealth();
        for (self.handles) |h| {
            if (h.state == .crashed) return true;
        }
        return false;
    }
};

/// The completion rule `runComplete` applies to the handles.
fn runCompleteFor(topo: Topology, handles: []const TileHandle) bool {
    std.debug.assert(topo.tiles.len == handles.len);
    var gated: usize = 0;
    for (topo.tiles, handles) |t, h| {
        const entry = tile_registry.findById(t.name) orelse return false;
        if (!entry.event_gated) continue;
        gated += 1;
        if (h.state != .stopped) return false;
    }
    return gated > 0;
}

const TileArgvBuf = [4][]const u8;

/// The argv a tile child is spawned with: this executable, the stem launch
/// verb, its launch spec, and --verbose when requested.
fn tileArgv(
    buf: *TileArgvBuf,
    self_exe_path: []const u8,
    spec_path: []const u8,
    verbose: bool,
) []const []const u8 {
    buf[0] = self_exe_path;
    buf[1] = "__stem-run";
    buf[2] = spec_path;
    if (!verbose) return buf[0..3];
    buf[3] = "--verbose";
    return buf[0..4];
}

// ── Tests ──

test "tileArgv launches a tile through __stem-run" {
    var buf: TileArgvBuf = undefined;
    const stem = tileArgv(&buf, "exe", "run/tile_0.spec", false);
    try std.testing.expectEqual(@as(usize, 3), stem.len);
    try std.testing.expectEqualStrings("exe", stem[0]);
    try std.testing.expectEqualStrings("__stem-run", stem[1]);
    try std.testing.expectEqualStrings("run/tile_0.spec", stem[2]);
}

test "tileArgv appends --verbose after the launch spec only when requested" {
    var buf: TileArgvBuf = undefined;
    const argv = tileArgv(&buf, "exe", "run/tile_0.spec", true);
    try std.testing.expectEqual(@as(usize, 4), argv.len);
    try std.testing.expectEqualStrings("__stem-run", argv[1]);
    try std.testing.expectEqualStrings("run/tile_0.spec", argv[2]);
    try std.testing.expectEqualStrings("--verbose", argv[3]);
}

test "Supervisor monitor returns correct tile count" {
    const topo = topologies.eventSpineProcess();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    try std.testing.expectEqual(topo.tiles.len, sup.monitor().len);
}

test "heartbeat stale threshold rounds up to milliseconds" {
    try std.testing.expectEqual(@as(u32, 1), try resolvedHeartbeatStaleAfterMs(.{
        .run_dir = "unused",
        .manifest = rt.manifest.testing,
        .heartbeat_stale_after_ns = 1,
    }));
    try std.testing.expectEqual(@as(u32, 2), try resolvedHeartbeatStaleAfterMs(.{
        .run_dir = "unused",
        .manifest = rt.manifest.testing,
        .heartbeat_stale_after_ns = std.time.ns_per_ms + 1,
    }));
}

test "heartbeat stale threshold rejects ambiguous modular ages" {
    const ambiguous_ms = @as(u64, std.math.maxInt(i32)) + 1;
    try std.testing.expectError(error.HeartbeatStaleThresholdTooLarge, resolvedHeartbeatStaleAfterMs(.{
        .run_dir = "unused",
        .manifest = rt.manifest.testing,
        .heartbeat_stale_after_ns = ambiguous_ms * std.time.ns_per_ms,
    }));
}

test "heartbeat age handles u32 millisecond wraparound" {
    try std.testing.expectEqual(@as(?u32, 26), heartbeatAgeMs(10, std.math.maxInt(u32) - 15));
    try std.testing.expectEqual(@as(?u32, null), heartbeatAgeMs(10, 11));
}

fn tileIndexTestTopo(infos: []rt.topo_build.BuiltTopoTileInfo) rt.topo_build.BuiltTopo {
    return .{
        .buf = &.{},
        .topo = @ptrFromInt(1),
        .wksp_idx = 0,
        .cnc_obj_id = &.{},
        .audit_watermark_obj_id = c_abi.topob.not_found,
        .link_obj_id = &.{},
        .tile_infos = infos,
    };
}

test "tile CNC indices follow tile identity when the metric tile is moved last" {
    // Topology order puts metric before tkdiag; topo_build registers metric
    // last, so the Firedancer order swaps them. A tile's CNC is cncs[Firedancer
    // index], never cncs[topology position].
    const tiles = [_]rt.tile.TileDescriptor{
        .{ .id = 0, .name = rt.tile_ids.tkings },
        .{ .id = 1, .name = rt.tile_ids.metric },
        .{ .id = 2, .name = rt.tile_ids.tkdiag },
    };
    var infos = [_]rt.topo_build.BuiltTopoTileInfo{
        .{ .tile_id = rt.tile_ids.tkings, .kind_id = 0, .cpu_placement = .floating },
        .{ .tile_id = rt.tile_ids.tkdiag, .kind_id = 0, .cpu_placement = .floating },
        .{ .tile_id = rt.tile_ids.metric, .kind_id = 0, .cpu_placement = .floating },
    };
    const built = tileIndexTestTopo(&infos);
    const got = try tileCncIndices(std.testing.allocator, &tiles, &built);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 1 }, got);
}

test "tile CNC indices refuse a topology tile the built topology lacks" {
    const tiles = [_]rt.tile.TileDescriptor{
        .{ .id = 0, .name = rt.tile_ids.tkings },
        .{ .id = 1, .name = rt.tile_ids.tkdiag },
    };
    var infos = [_]rt.topo_build.BuiltTopoTileInfo{
        .{ .tile_id = rt.tile_ids.tkings, .kind_id = 0, .cpu_placement = .floating },
    };
    const built = tileIndexTestTopo(&infos);
    try std.testing.expectError(error.TileKindIdMismatch, tileCncIndices(std.testing.allocator, &tiles, &built));
}

test "a dispatch template is required wherever tkdisp runs and refused elsewhere" {
    inline for (.{ topologies.investmentWorkflow(), topologies.agentProcess(1) }) |with_disp| {
        try std.testing.expectError(error.MissingDispatchTemplate, tile_handoff.validateDispatch(.{}, with_disp));
        try tile_handoff.validateDispatch(.{ .dispatch_template = .{} }, with_disp);
    }
    const spine = topologies.eventSpineProcess();
    try tile_handoff.validate(.{}, spine);
    try std.testing.expectError(error.UnexpectedDispatchTemplate, tile_handoff.validate(.{ .dispatch_template = .{} }, spine));
}

fn agentTierConfigs(tier: rt.model_tier.TkAgntModelTier) [1]model_instances.InstanceConfig {
    return .{.{ .kind_id = 0, .tier = tier, .config = std.mem.zeroes(model_instances.RuntimeConfig) }};
}

test "agent prompts are refused where no tkagnt reads them, and bounded where one does" {
    const agents = topologies.agentProcess(1);
    const configs = agentTierConfigs(.low);
    try tile_handoff.validateAgent(.{ .agent_prompts = &.{"a prompt"}, .agent_tier = .low, .model_configs = &configs }, agents);
    try tile_handoff.validateAgent(.{ .agent_tier = .low, .model_configs = &configs }, agents);
    try std.testing.expectError(error.UnexpectedAgentPrompts, tile_handoff.validate(.{ .agent_prompts = &.{"a prompt"} }, topologies.eventSpineProcess()));
    try std.testing.expectError(error.AgentPromptBound, tile_handoff.validateAgent(.{ .agent_prompts = &.{""} }, agents));
}

test "the agent's starting tier is required where tkagnt runs, refused elsewhere, and a served chat tier" {
    const agents = topologies.agentProcess(1);
    const configs = agentTierConfigs(.medium);
    try tile_handoff.validateAgent(.{ .agent_tier = .medium, .model_configs = &configs }, agents);
    try std.testing.expectError(error.MissingAgentTier, tile_handoff.validateAgent(.{ .model_configs = &configs }, agents));
    try std.testing.expectError(error.AgentTierUnserved, tile_handoff.validateAgent(.{ .agent_tier = .high, .model_configs = &configs }, agents));
    const embedding = agentTierConfigs(.embedding);
    try std.testing.expectError(error.AgentTierNotChat, tile_handoff.validateAgent(.{ .agent_tier = .embedding, .model_configs = &embedding }, agents));
    try std.testing.expectError(error.UnexpectedAgentTier, tile_handoff.validate(.{ .agent_tier = .medium }, topologies.eventSpineProcess()));
}

test "the registry accepts the full investment workflow and the agent topologies" {
    try tile_registry.validate(topologies.investmentWorkflow());
    try tile_registry.validate(topologies.minimalWithTermProcess());
    try tile_registry.validate(topologies.agentProcess(1));
    try tile_registry.validate(topologies.agentProcess(3));
}

test "a fault for a tile the topology does not have is refused" {
    const topo = topologies.eventSpineProcess();
    try validateFaults(topo, &.{.{ .tile = .{ .name = rt.tile_ids.tkrepl }, .crash_after_heartbeats = 1 }});
    try std.testing.expectError(error.FaultTileNotInTopology, validateFaults(topo, &.{.{ .tile = .{ .name = rt.tile_ids.tkagnt } }}));
    try std.testing.expectError(error.FaultTileNotInTopology, validateFaults(topo, &.{.{ .tile = .{ .name = rt.tile_ids.tkrepl, .kind_id = 1 } }}));
}

test "a fault reaches only the tile it names" {
    const config = ProcessConfig{
        .run_dir = "unused",
        .manifest = rt.manifest.testing,
        .faults = &.{.{ .tile = .{ .name = rt.tile_ids.tkrepl }, .crash_after_heartbeats = 3, .stuck_after_heartbeats = 0 }},
    };
    const hit = config.faultFor(.{ .name = rt.tile_ids.tkrepl });
    try std.testing.expectEqual(@as(u32, 3), hit.crash_after_heartbeats);
    try std.testing.expectEqual(@as(?u32, 0), hit.stuck_after_heartbeats);
    const miss = config.faultFor(.{ .name = rt.tile_ids.tkings });
    try std.testing.expectEqual(@as(u32, 0), miss.crash_after_heartbeats);
    try std.testing.expectEqual(@as(?u32, null), miss.stuck_after_heartbeats);
    try std.testing.expectEqual(rt.launch_spec.AllocGuardSelfTest.off, miss.alloc_guard_self_test);
}

test "the default workspace name fits the widest PID and fails closed past its buffer" {
    var buf: [workspace_name_cap + pid_suffix_cap]u8 = undefined;
    const name = try pidSuffixedName(&buf, "wkinvest", std.math.maxInt(u32));
    try std.testing.expectEqualStrings("wkinvest-4294967295", name);
    var small: [8]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, pidSuffixedName(&small, "wkinvest", std.math.maxInt(u32)));
}

test "the supervisor log path fails closed instead of disabling the log" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("run/logs/supervisor.log", try supervisorLogPath(&buf, "run"));
    try std.testing.expectError(error.NoSpaceLeft, supervisorLogPath(&buf, "a/run/dir/that/is/far/too/long"));
}

test "applying a tile's counters sets single-writer fields and sums allowed and denied" {
    var snap = Supervisor.ProcessMetricSnapshot{};
    const tkpoly = tile_registry.findById(rt.tile_ids.tkpoly).?;
    const tkmodl = tile_registry.findById(rt.tile_ids.tkmodl).?;
    for (tkpoly.counters) |c| snap.apply(c, 10 + c.idx);
    for (tkmodl.counters) |c| snap.apply(c, 100 + c.idx);
    for (tkmodl.counters) |c| snap.apply(c, 100 + c.idx);
    try std.testing.expectEqual(@as(u64, 10 + c_abi.tkpoly.cnc_slot_allowed + 2 * 100), snap.allowed);
    try std.testing.expectEqual(@as(u64, 10 + c_abi.tkpoly.cnc_slot_denied + 2 * 101), snap.denied);
    try std.testing.expectEqual(@as(u64, 10 + c_abi.tkpoly.cnc_slot_policy_version), snap.policy_version);
    for (c_abi.currency.all) |cur| {
        try std.testing.expectEqual(@as(u64, 10 + c_abi.tkpoly.cnc_slot_limit0 + cur.index()), snap.policyLimitCents(cur));
    }

    // Every field a registry entry names lands in the snapshot exactly once.
    for (tile_registry.entries) |entry| {
        if (entry.id.eql(rt.tile_ids.tkpoly) or entry.id.eql(rt.tile_ids.tkmodl)) continue;
        var one = Supervisor.ProcessMetricSnapshot{};
        for (entry.counters) |c| one.apply(c, 7);
        var total: u64 = 0;
        const info = @typeInfo(Supervisor.ProcessMetricSnapshot).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (T == u64) total += @field(one, name);
        }
        try std.testing.expectEqual(@as(u64, 7 * entry.counters.len), total);
    }
}

test "a run completes when every event-gated tile has stopped, and only then" {
    const topo = topologies.eventSpineProcess();
    var handles: [16]TileHandle = undefined;
    for (handles[0..topo.tiles.len], 0..) |*h, i| h.* = TileHandle.init(@intCast(i));
    const hs = handles[0..topo.tiles.len];
    for (hs) |*h| h.state = .running;
    try std.testing.expect(!runCompleteFor(topo, hs));

    // Only the observers (never event-gated) still running: complete.
    for (topo.tiles, hs) |t, *h| {
        if (tile_registry.findById(t.name).?.event_gated) h.state = .stopped;
    }
    try std.testing.expect(runCompleteFor(topo, hs));

    // One gated tile crashed instead of stopping: not complete.
    for (topo.tiles, hs) |t, *h| {
        if (t.name.eql(rt.tile_ids.tkaudt)) h.state = .crashed;
    }
    try std.testing.expect(!runCompleteFor(topo, hs));

    // A topology with no event-gated tile never completes on its own.
    const observers = [_]rt.tile.TileDescriptor{
        .{ .id = 0, .name = rt.tile_ids.metric },
        .{ .id = 1, .name = rt.tile_ids.tkdiag },
    };
    for (hs[0..2]) |*h| h.state = .stopped;
    try std.testing.expect(!runCompleteFor(.{ .tiles = &observers, .channels = &.{} }, hs[0..2]));
}
