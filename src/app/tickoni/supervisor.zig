/// Tickoni supervisor: owns tile handles for one topology, starts Phase 0
/// tiles as supervisor-managed OS processes over Tango shared memory
/// (v2.14.S1), and provides start/stop/monitor for that single mode.
const std = @import("std");
const builtin = @import("builtin");
const rt = @import("runtime");
const tiles_mod = @import("tiles");
const c_abi = @import("c_abi");
const util = @import("util");
const topologies = @import("topologies");
/// Tile registry for link cardinality, counters, and child launch validation.
pub const tile_registry = @import("tile_registry.zig");
/// Per-instance tkmodl configuration set; tests build `ProcessPipelineConfig.model_configs` from it.
pub const model_instances = @import("model_instances.zig");
pub const agent_prompts = @import("agent_prompts.zig");
const logger = @import("logger");

/// ── Imports ──
const Topology = rt.topology.Topology;
const TileHandle = rt.tile.TileHandle;
const TileState = rt.tile.TileState;

/// v2.14.S1 process-mode configuration for startPaymentPipelineProcess.
pub const ProcessPipelineConfig = struct {
    /// Directory used for per-tile launch-spec files and as FD_SHMEM_PATH
    /// for the shared Tango workspace. Caller-owned and required — no
    /// silent default, per the fail-closed environment-configuration rule.
    run_dir: []const u8,
    heartbeat_interval_ns: u64 = 20_000_000, // 20ms
    /// Supervisor classifies a tile as stale when its cnc heartbeat has
    /// not advanced for longer than this. 0 means derive a conservative
    /// default from heartbeat_interval_ns. The resolved value must remain
    /// below 2^31 milliseconds so wrapping heartbeat age is unambiguous.
    heartbeat_stale_after_ns: u64 = 0,
    /// Test-only hook (v2.14.S1.T12 crash isolation): tile i self-exits(1)
    /// after this many heartbeats instead of waiting for a halt signal.
    /// 0 means run normally. Indexed by tile_idx.
    crash_after_heartbeats: []const u32 = &.{},
    /// Test-only hook (v2.14.S8.T6 stale-heartbeat proof): the selected
    /// stem tile blocks forever after stuck_after_heartbeats heartbeats,
    /// through the shared stem liveness path (LaunchSpec.stuck_after_heartbeats).
    stuck_tile_idx: ?u32 = null,
    stuck_after_heartbeats: u32 = 0,
    /// Test-only hook (SEC-20 allocation guard proof): the selected tile
    /// commits `alloc_guard_self_test` right after the post-initialization
    /// allocation guard arms (LaunchSpec.alloc_guard_self_test).
    alloc_guard_self_test_tile_idx: ?u32 = null,
    alloc_guard_self_test: rt.launch_spec.AllocGuardSelfTest = .off,
    /// Payment pipeline behavior for process-mode (event_count gates every
    /// spine tile's shutdown). The events themselves are not configuration: a
    /// producer publishes them on tkings's input link. Nor is the payment
    /// policy: tkpoly starts with none and changes it only through an allowed
    /// policy update event from the terminal.
    event_count: u64 = 10_000,
    /// Seed of tkcase's case-id generator. 0, the default, seeds it from the
    /// tile's tick counter, so every run opens its case under a fresh random
    /// id. A nonzero seed makes the case id, and so the audit chain, repeat
    /// across runs of the same inputs (the determinism tests fix it). Travels
    /// in TopologySpec.case_rng_seed.
    case_rng_seed: u64 = 0,
    /// Test-build tkmodl topologies: the per-instance tkmodl configuration set
    /// (tier, limits, allowlist, fixture table). The set must match the
    /// topology's tkmodl tiles one-to-one; a missing, duplicate or unmatched
    /// entry is refused before any workspace or child exists. Files are written
    /// beside payment_pipeline.config. The agent requests themselves are not
    /// configuration: a harness publishes them on tkings's input link.
    model_configs: []const model_instances.InstanceConfig = &.{},
    /// The fixed request template tkdisp sends for each PAYMENT event it receives
    /// (tier, scope and prompt reference come from here, never from the event;
    /// decision O2). Required when the topology has tkdisp, and refused when it
    /// does not: a template no tile will read is a misconfigured run.
    dispatch_template: ?tiles_mod.model_request_source.ModelRequestSource = null,
    /// tkagnt's prompt table: the prompts agent requests may reference, by
    /// hash and length. Written to `tkagnt.prompts` when the topology has
    /// tkagnt (empty allowed: every reference is then an audited denial), and
    /// refused when it does not.
    agent_prompts: []const []const u8 = &.{},
    /// Path to the tickoni-supervisor binary to self-exec per tile.
    /// Defaults to /proc/self/exe (correct when the running process IS
    /// tickoni-supervisor). Callers that are not that binary — such as
    /// `zig build integration-test`'s test runner — must set this
    /// explicitly, since /proc/self/exe would otherwise point at the
    /// test runner and every `__stem-run` re-exec would fail with
    /// "unrecognized command line argument".
    tile_exe_path: ?[]const u8 = null,
    /// When true, passes --verbose to child tile processes so their
    /// structured logger emits debug-level messages for troubleshooting.
    verbose: bool = false,
    /// Workspace name for the Tango shared memory workspace. Defaults to
    /// "tkpay0" for backward compatibility. Tests should override with a
    /// unique name (e.g. test index or PID) to avoid shared-memory collisions
    /// when multiple test binaries run in parallel. Passed through the
    /// topology spec so child tile processes join the same workspace.
    /// Explicit workspace name override for the Tango shared region.
    workspace_name: ?[]const u8 = null,
    /// Port for the metric tile's Prometheus HTTP server. Defaults to 7999.
    /// Each integration test file should use a distinct port to avoid
    /// EADDRINUSE from TIME_WAIT on the previous test's socket.
    metric_port: u16 = 7999,
};

pub const ChildOwnership = enum { vacant, owned, reaped, detached };

pub const ProcessOperations = struct {
    context: ?*anyopaque = null,
    poll_fn: *const fn (?*anyopaque, *std.process.Child) util.process_api.PollResult = nativePoll,
    terminate_fn: *const fn (?*anyopaque, std.process.Child.Id) util.process_api.TerminateResult = nativeTerminate,
    now_fn: *const fn (?*anyopaque) i64 = nativeNow,
    sleep_fn: *const fn (?*anyopaque, u64) void = nativeSleep,

    fn nativePoll(_: ?*anyopaque, child: *std.process.Child) util.process_api.PollResult {
        return util.process_api.tryReapNoHang(child);
    }

    fn nativeTerminate(_: ?*anyopaque, pid: std.process.Child.Id) util.process_api.TerminateResult {
        return util.process_api.forceTerminate(pid);
    }

    fn nativeNow(_: ?*anyopaque) i64 {
        return util.process.monotonicNanos();
    }

    fn nativeSleep(_: ?*anyopaque, ns: u64) void {
        util.process.sleepNanos(ns);
    }

    fn poll(self: ProcessOperations, child: *std.process.Child) util.process_api.PollResult {
        return self.poll_fn(self.context, child);
    }

    fn terminate(self: ProcessOperations, pid: std.process.Child.Id) util.process_api.TerminateResult {
        return self.terminate_fn(self.context, pid);
    }

    fn now(self: ProcessOperations) i64 {
        return self.now_fn(self.context);
    }

    fn sleep(self: ProcessOperations, ns: u64) void {
        self.sleep_fn(self.context, ns);
    }
};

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

/// ── Helper Functions ──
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

/// Supervisor-owned state for a running v2.14 process-mode pipeline.
const ProcessState = struct {
    wksp: *c_abi.wksp.Wksp,
    metric_wksp: ?*c_abi.wksp.Wksp,
    metric_in_wksp: ?*c_abi.wksp.Wksp,
    /// v2.14.S8.T12: the fd_topob-built topology backing this run's
    /// object layout (mcache/dcache/fseq/metrics/tile/cnc offsets).
    built_topo: rt.topo_build.BuiltTopo,
    workspace_name: []u8,
    run_dir: []u8,
    cnc_gaddrs: []usize,
    /// Parent-side cnc joins, used to send the halt signal during stop.
    /// Indexed by Firedancer tile index, like `cnc_gaddrs`, `suppress_cnc` and
    /// `built_topo.tile_infos`; see `tile_cnc_idx`.
    cncs: []?*c_abi.cnc.Cnc,
    /// Firedancer tile index of the tile at each topology position. `children`
    /// and the supervisor's `handles` are indexed by topology position, but
    /// topo_build moves the metric tile last, so the two orders differ (metric
    /// and tkdiag swap) and reading `cncs[position]` would pair a tile's handle
    /// with another tile's CNC. Every lookup that pairs a handle or child with
    /// its CNC goes through this map.
    tile_cnc_idx: []usize,
    children: []ChildRecord,
    heartbeat_stale_after_ms: u32,
    /// Grace period between requesting HALT and force-terminating tiles already
    /// classified stale. Lets slow but healthy children observe HALT and exit
    /// cleanly before stopProcess escalates to the platform kill path.
    stop_grace_ns: u64,
    /// v2.14.S1.T14 visibility: whether this run's layout is shared-core
    /// and how many tiles are exclusive/shared/floating.
    placement_report: rt.cpu_placement.PlacementReport,
    /// Set true when stopProcess detects that any child has crashed
    /// (FileNotFound, unexpected non-zero exit, or signal). Prevents
    /// deinit() from crashing on stale shared memory.
    has_child_crashed: bool = false,
    /// Reusable suppress_cnc buffer for refreshProcessHealth/snapshotProcessMetrics.
    /// Sized to tile count at start; reallocated only if tile count changes.
    suppress_cnc: []bool = undefined,

    /// Tears down resources only. Process ownership must have been resolved
    /// by stopProcess before shared memory can be released.
    fn deinit(self: *ProcessState, _: std.Io, allocator: std.mem.Allocator) void {
        // Guard: when children have already crashed or the error path
        // left them unresolved, skip the CNC dereferences that could
        // segfault on torn-down shared memory.
        if (!self.has_child_crashed) {
            for (self.cncs) |maybe_cnc| {
                if (maybe_cnc) |cnc| _ = c_abi.cnc.cncLeave(cnc);
            }
        }
        // When children have already crashed, skip the fragile C-level
        // ops that dereference per-child cnc pointers — those children
        // may have torn down their shared-memory mappings and a deref
        // could segfault.  The supervisor's own wksp reference and
        // boot.halt() are safe: wkspDetach is called by the process
        // that attached (the supervisor itself), and boot.halt() is the
        // Firedancer routine that actually frees the shared-memory
        // segments.  Skipping boot.halt() leaves stale regions on disk
        // that poison the next test invocation.
        //
        // The supervisor must survive teardown so tests can observe
        // monitor() state after stopProcess completes.
        if (!self.has_child_crashed) {
            for (self.cncs) |maybe_cnc| {
                if (maybe_cnc) |cnc| _ = c_abi.cnc.cncLeave(cnc);
            }
        }
        if (self.metric_in_wksp) |metric_in_wksp| _ = c_abi.wksp.wkspDetach(metric_in_wksp);
        if (self.metric_wksp) |metric_wksp| _ = c_abi.wksp.wkspDetach(metric_wksp);
        // Guard: skip wkspDetach for dummy pointers (test setup uses
        // @ptrFromInt(1) to avoid real shared memory).
        if (@intFromPtr(self.wksp) > 4096) _ = c_abi.wksp.wkspDetach(self.wksp);
        c_abi.boot.halt();
        self.built_topo.deinit(allocator);
        allocator.free(self.cnc_gaddrs);
        allocator.free(self.cncs);
        allocator.free(self.tile_cnc_idx);
        allocator.free(self.children);
        allocator.free(self.suppress_cnc);
        if (self.workspace_name.len > 0) allocator.free(self.workspace_name);
        if (self.run_dir.len > 0) allocator.free(self.run_dir);
    }
};

fn resolvedHeartbeatStaleAfterNs(config: ProcessPipelineConfig) u64 {
    if (config.heartbeat_stale_after_ns != 0) return config.heartbeat_stale_after_ns;
    return resolvedHeartbeatIntervalNs(config, 5);
}

/// A topology with tkcase runs the full workflow, whose tkdisp needs a dispatch
/// template; any other topology has no tile that would read one.
/// Resolves one channel's mcache/dcache/fseq (created by topoWkspNew's
/// .new callbacks) into the gaddr-based LinkHandles shape children and
/// external producers join.
fn channelHandles(state: *const ProcessState, ch: rt.link.Channel, i: usize) rt.link.LinkHandles {
    const built_topo = state.built_topo;
    const ids = built_topo.link_obj_id[i];
    return .{
        .mcache_gaddr = c_abi.wksp.wkspGaddr(state.wksp, c_abi.topob.topoObjLaddr(built_topo.topo, ids.mcache_obj_id)),
        .dcache_gaddr = c_abi.wksp.wkspGaddr(state.wksp, c_abi.topob.topoObjLaddr(built_topo.topo, ids.dcache_obj_id)),
        .fseq_gaddr = c_abi.wksp.wkspGaddr(state.wksp, c_abi.topob.topoObjLaddr(built_topo.topo, ids.fseq_obj_id)),
        .depth = ch.depth,
        .mtu = ch.mtu,
    };
}

fn hasTile(topo: Topology, name: rt.tile.TileId) bool {
    for (topo.tiles) |t| {
        if (t.name.eql(name)) return true;
    }
    return false;
}

fn validateDispatchTemplate(topo: Topology, template: ?tiles_mod.model_request_source.ModelRequestSource) !void {
    const has_disp = hasTile(topo, rt.tile_ids.tkdisp);
    if (has_disp and template == null) return error.MissingDispatchTemplate;
    if (!has_disp and template != null) return error.UnexpectedDispatchTemplate;
}

fn validateAgentPrompts(topo: Topology, prompts: []const []const u8) !void {
    if (!hasTile(topo, rt.tile_ids.tkagnt) and prompts.len > 0) return error.UnexpectedAgentPrompts;
    try agent_prompts.validate(prompts);
}

fn resolvedHeartbeatStaleAfterMs(config: ProcessPipelineConfig) !u32 {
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

fn resolvedStopGraceNs(config: ProcessPipelineConfig) u64 {
    const from_heartbeat = resolvedHeartbeatIntervalNs(config, 5);
    return @min(@max(from_heartbeat, 500 * std.time.ns_per_ms), 2 * std.time.ns_per_s);
}

fn resolvedHeartbeatIntervalNs(config: ProcessPipelineConfig, multiplier: u64) u64 {
    return std.math.mul(u64, config.heartbeat_interval_ns, multiplier) catch std.math.maxInt(u64);
}

/// ── Supervisor Struct ──
pub const Supervisor = struct {
    allocator: std.mem.Allocator,
    /// Tile count, set from topo_desc.tiles.len during init. Used to size
    /// handles and verify consistency. The actual TileId for each index
    /// comes from built_topo.tile_infos post-build.
    tile_count: usize,
    handles: []TileHandle,
    /// Non-null while a v2.14 process-mode pipeline is running.
    process_state: ?*ProcessState = null,
    process_operations: ProcessOperations = .{},
    /// Topology description, stored from init so startPaymentPipelineProcess
    /// can reference tile/channel metadata without accepting topo as a
    /// parameter (current API contract).
    topo: Topology,

    /// ── Lifecycle Management ──
    /// Runs topo.validate()'s structural checks (duplicate tile ids, channel
    /// depth/MTU shape, exclusive/shared CPU placement conflicts) before
    /// startPaymentPipelineProcess. Host-aware checks (is a declared CPU id
    /// actually available on this host) belong to startPaymentPipelineProcess:
    /// it pins CPUs, so it has a live affinity mask to check against here.
    pub fn init(allocator: std.mem.Allocator, topo: Topology) !Supervisor {
        const log = logger.get();
        log.enter("supervisor", "init");
        defer log.exit("supervisor", "init");
        try topo.validate();
        try tile_registry.validate(topo);
        const handles = try allocator.alloc(TileHandle, topo.tiles.len);
        for (handles, 0..) |*h, i| h.* = TileHandle.init(@intCast(i));
        return .{
            .allocator = allocator,
            .tile_count = topo.tiles.len,
            .handles = handles,
            .topo = topo,
        };
    }

    /// Test-only init for partial topologies (subset of registered tiles).
    /// Skips tile_registry.validate() but still runs topo.validate()'s
    /// structural checks. Used by isolation tests that run fewer tiles
    /// than the full 8-tile registry.
    pub fn initForTest(allocator: std.mem.Allocator, topo: Topology) !Supervisor {
        const log = logger.get();
        log.enter("supervisor", "initForTest");
        defer log.exit("supervisor", "initForTest");
        try topo.validate();
        const handles = try allocator.alloc(TileHandle, topo.tiles.len);
        for (handles, 0..) |*h, i| h.* = TileHandle.init(@intCast(i));
        return .{
            .allocator = allocator,
            .tile_count = topo.tiles.len,
            .handles = handles,
            .topo = topo,
        };
    }

    /// Callers that used startPaymentPipelineProcess must call stopProcess
    /// before deinit; this assert makes a forgotten teardown loud instead of
    /// leaking child processes and shared memory. When process_state is still
    /// set (e.g. stopProcess failed or was skipped due to a child crash),
    /// clean up gracefully to prevent a crash during teardown.
    pub fn deinit(self: *Supervisor) void {
        const log = logger.get();
        log.enter("supervisor", "deinit");
        defer log.exit("supervisor", "deinit");
        if (self.process_state) |_| {
            // If process_state is non-null, stopProcess was either never called
            // or failed (e.g. UnresolvedChild). Clean up gracefully to prevent
            // the assert from crashing the test.  stopProcess doesn't actually
            // use the io parameter in this path, so undefined is safe.
            _ = self.stopProcess(undefined) catch |err| std.log.err("deinit cleanup stop: {any}", .{err});
        }
        std.debug.assert(self.process_state == null);
        self.allocator.free(self.handles);
    }

    /// ── Process Spawning ──
    /// Start every tile in the topology as a separate OS process connected
    /// by Firedancer Tango shared memory (v2.14.S1). Requires
    /// topo.channels to be a tango_shm topology sharing exactly one
    /// workspace (paymentPipelineProcess() builds this shape).
    pub fn startPaymentPipelineProcess(self: *Supervisor, io: std.Io, config: ProcessPipelineConfig) !void {
        const log = logger.get();
        log.enter("supervisor", "startPaymentPipelineProcess");
        defer log.exit("supervisor", "startPaymentPipelineProcess");
        std.debug.assert(self.process_state == null);
        // Refuse a topology whose tkmodl instances and configuration set do
        // not match one-to-one before any workspace or child exists.
        try model_instances.validate(config.model_configs, self.topo);
        try validateDispatchTemplate(self.topo, config.dispatch_template);
        try validateAgentPrompts(self.topo, config.agent_prompts);
        const heartbeat_stale_after_ms = try resolvedHeartbeatStaleAfterMs(config);

        // Fail closed on any tile pinned to a CPU id this process cannot
        // actually use, before spawning anything — pinning more
        // exclusive/shared tiles than real cores exist (or above this
        // process's own affinity mask) has driven this host unresponsive
        // before. Also runs topo.validate()'s structural checks (duplicate
        // exclusive ids, channel/depth/MTU shape) and reports the
        // resulting layout for diagnostics visibility (v2.14.S1.T14).
        var available_cpus: util.cpu.CpuSet = undefined;
        try util.cpu.getAffinity(0, &available_cpus);
        const placement_report = try rt.cpu_placement.validate(self.topo, &available_cpus);

        // Generate a PID-suffixed workspace name so parallel test runs
        // (each forked as a separate OS process) do not collide on the
        // same Tango shared-memory region.  Linux PIDs fit in 6 digits;
        // macOS uses 32-bit PIDs but in practice stay under 6 digits.
        const base_workspace_name = if (config.workspace_name) |wn| wn else blk: {
            if (self.topo.channels.len == 0) return error.MissingWorkspaceName;
            const raw = self.topo.channels[0].workspace_name.slice();
            if (raw.len == 0) return error.MissingWorkspaceName;
            break :blk raw;
        };

        const my_pid = c_abi.sandbox.getpid();
        var pid_buf: [8]u8 = undefined;
        const pid_str = std.fmt.bufPrint(&pid_buf, "{d}", .{my_pid}) catch "0";
        var full_wname_buf: [64]u8 = undefined;
        const full_workspace_name = if (config.workspace_name) |_| base_workspace_name else try std.fmt.bufPrint(&full_wname_buf, "{s}-{s}", .{ base_workspace_name, pid_str });
        const launch_workspace_name = try rt.link.WorkspaceName.parse(full_workspace_name);

        // Copy channels and update workspace_name for every tango_shm link.
        const channels_copy = try self.allocator.alloc(rt.link.Channel, self.topo.channels.len);
        defer self.allocator.free(channels_copy);
        for (self.topo.channels, 0..) |ch, i| {
            var copy = ch;
            if (ch.backing == .tango_shm) {
                copy.workspace_name = try rt.link.WorkspaceName.parse(full_workspace_name);
            }
            channels_copy[i] = copy;
        }

        const modified_topo = Topology{
            .tiles = self.topo.tiles,
            .channels = channels_copy,
        };
        for (self.topo.channels) |ch| {
            if (ch.backing != .tango_shm) return error.ProcessModeRequiresTangoShm;
        }

        // Ensure run_dir and its .normal FD_SHMEM_PATH subdirectory exist;
        // fd_wksp_new_named does not create either for us.
        var run_dir_handle = try std.Io.Dir.cwd().createDirPathOpen(io, config.run_dir, .{});
        run_dir_handle.close(io);
        const normal_dir = try std.fmt.allocPrint(self.allocator, "{s}/.normal", .{config.run_dir});
        defer self.allocator.free(normal_dir);
        var normal_dir_handle = try std.Io.Dir.cwd().createDirPathOpen(io, normal_dir, .{});
        normal_dir_handle.close(io);

        // Per-tile log directory — tile processes write {run_dir}/logs/tile_{idx}.log
        // Supervisor also logs here; must exist before boot() so fd_log can open() it.
        const logs_dir = try std.fmt.allocPrint(self.allocator, "{s}/logs", .{config.run_dir});
        defer self.allocator.free(logs_dir);
        var logs_dir_handle = try std.Io.Dir.cwd().createDirPathOpen(io, logs_dir, .{});
        logs_dir_handle.close(io);

        // Supervisor log file: {run_dir}/logs/supervisor.log
        var supervisor_log_path: [256]u8 = undefined;
        const supervisor_log = std.fmt.bufPrint(&supervisor_log_path, "{s}/logs/supervisor.log", .{config.run_dir}) catch "";

        // Supervisor boot: lightweight boot that initializes version,
        // logging, and shared-memory subsystems without initializing this
        // process as a tile. The supervisor spawns one process per tile;
        // each child initializes itself as tile 0.
        try rt.boot.bootLite(config.run_dir, supervisor_log);
        var boot_needs_halt = true;
        errdefer if (boot_needs_halt) c_abi.boot.halt();

        // v2.14.S8.T12: build the real Firedancer topology (object graph
        // and deterministic offsets) via fd_topob. Every self-exec'd
        // child rebuilds this same topology with identical inputs to get
        // byte-identical offsets — see topo_build.zig's module doc
        // ("topology handoff" finding). fd_topo_create_workspace/
        // fd_topo_join_workspace are deliberately not used here — they
        // hard-require huge/gigantic pages, which v2.14.S1 rejected for
        // Tickoni; see topob.zig's topoWkspSetPtr doc comment ("finding
        // 3") for the reused-layout-math/own-memory hybrid this drives.
        log.debug("supervisor", "startPaymentPipelineProcess", "building topology via topo_build.build");
        var built_topo = try rt.topo_build.build(self.allocator, modified_topo, full_workspace_name, config.metric_port, config.event_count);
        var built_topo_owned_by_state = false;
        errdefer if (!built_topo_owned_by_state) built_topo.deinit(self.allocator);
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "topology built successfully, footprint={d} pages", .{c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.wksp_idx) / c_abi.wksp.shmem_normal_page_sz});

        // v2.14.S8.T4: the actual shmem region name must match exactly
        // what fd_topo_join_workspace (called inside fd_topo_run_tile,
        // automatically, before any Tickoni callback runs) constructs and
        // looks up — Firedancer's own "%s_%s.wksp" app_name/wksp-name
        // convention (fd_topo.c's fd_topo_join_workspace) — even though
        // Tickoni creates it via its own normal-page wkspNewNamed rather
        // than fd_topo_create_workspace (finding 3). fd_wksp_new_named
        // passes this name straight to fd_shmem_create_multi/fd_shmem_join
        // with no prefix/suffix of its own, so both sides resolve to the
        // same named region as long as the string matches.
        var workspace_name_z_buf: [rt.topo_build.concrete_workspace_name_cap]u8 = undefined;
        const workspace_name_z = try rt.topo_build.concreteWorkspaceName(&workspace_name_z_buf, full_workspace_name);
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "concrete workspace name: {s}", .{workspace_name_z});
        // Best-effort cleanup of a stale workspace left behind by a prior
        // crashed or killed supervisor; fd_wksp_new_named uses O_EXCL and
        // would otherwise fail closed forever on the same run_dir/name.
        if (c_abi.wksp.wkspExistsNamed(workspace_name_z)) {
            log.debug("supervisor", "startPaymentPipelineProcess", "stale workspace exists, cleaning up");
            _ = c_abi.wksp.wkspDeleteNamed(workspace_name_z);
        }
        // Also clean up any stale metric/metric_in workspaces from a prior
        // run so wkspNewNamed's O_EXCL doesn't fail closed on the second
        // test invocation.
        var metric_name_buf: [rt.topo_build.concrete_workspace_name_cap]u8 = undefined;
        const metric_name_z = try rt.topo_build.concreteWorkspaceName(&metric_name_buf, std.mem.span(c_abi.wksp.wksp_name_metric));
        var metric_in_name_buf: [rt.topo_build.concrete_workspace_name_cap]u8 = undefined;
        const metric_in_name_z = try rt.topo_build.concreteWorkspaceName(&metric_in_name_buf, std.mem.span(c_abi.wksp.wksp_name_metric_in));
        for ([_][*:0]const u8{ metric_name_z, metric_in_name_z }) |stale_name| {
            if (c_abi.wksp.wkspExistsNamed(stale_name)) {
                _ = c_abi.wksp.wkspDeleteNamed(stale_name);
            }
        }

        // Size the real allocation off fd_topob_finish's computed
        // footprint/part_max instead of a hand-picked constant, plus a
        // little headroom.
        const footprint = c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.wksp_idx);
        const page_cnt = footprint / c_abi.wksp.shmem_normal_page_sz + 16;
        var sub_page_cnt = [_]usize{page_cnt};
        var sub_cpu_idx = [_]usize{0};
        const part_max = c_abi.topob.topoWkspPartMax(built_topo.topo, built_topo.wksp_idx);
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "workspace params: footprint={d} pages={d} part_max={d}", .{ footprint, page_cnt, part_max });

        // Create the main workspace.
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "creating main workspace: {s}", .{workspace_name_z});
        const rc = c_abi.wksp.wkspNewNamed(workspace_name_z, c_abi.wksp.shmem_normal_page_sz, 1, &sub_page_cnt, &sub_cpu_idx, 0o600, 1, part_max);
        if (rc != 0) return error.WkspCreateFailed;
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "main workspace created (rc={d})", .{rc});
        const wksp = c_abi.wksp.wkspAttach(workspace_name_z) orelse return error.WkspAttachFailed;
        log.debug("supervisor", "startPaymentPipelineProcess", "main workspace attached successfully");

        errdefer _ = c_abi.wksp.wkspDetach(wksp);

        // v2.22.S4 Task 0: Create ALL workspaces and initialize content
        // so topoWkspNew populates every workspace's objects (mcache/dcache/
        // fseq/metrics/tile/cnc).  Child-side fd_topo_run_tile calls
        // topoJoinWorkspaces which joins every workspace in the topology;
        // the parent must create and populate all of them, not just the
        // main one.
        const metric_wksp_idx = built_topo.metric_wksp_idx;
        const metric_in_wksp_idx = built_topo.metric_in_wksp_idx;

        // Helper: create and attach a named workspace, storing ptr in a
        // caller-provided slot.
        var metric_footprint: usize = 0;
        var metric_part_max: usize = 0;
        var metric_page_cnt: usize = 0;
        var metric_in_footprint: usize = 0;
        var metric_in_part_max: usize = 0;
        var metric_in_page_cnt: usize = 0;
        var metric_wksp_ptr: ?*c_abi.wksp.Wksp = null;
        var metric_in_wksp_ptr: ?*c_abi.wksp.Wksp = null;
        var auxiliary_workspaces_owned_by_state = false;
        errdefer if (!auxiliary_workspaces_owned_by_state) {
            if (metric_in_wksp_ptr) |metric_in_wksp| _ = c_abi.wksp.wkspDetach(metric_in_wksp);
            if (metric_wksp_ptr) |metric_wksp| _ = c_abi.wksp.wkspDetach(metric_wksp);
        };

        if (metric_wksp_idx != c_abi.topob.not_found) {
            metric_footprint = c_abi.topob.topoWkspFootprint(built_topo.topo, metric_wksp_idx);
            metric_part_max = c_abi.topob.topoWkspPartMax(built_topo.topo, metric_wksp_idx);
            metric_page_cnt = metric_footprint / c_abi.wksp.shmem_normal_page_sz + 16;
            var metric_sub_page_cnt: [1]usize = .{metric_page_cnt};
            var metric_sub_cpu_idx: [1]usize = .{0};
            // Fail closed: every tile joins every topology workspace, so a run
            // without this one cannot start.
            if (c_abi.wksp.wkspNewNamed(metric_name_z, c_abi.wksp.shmem_normal_page_sz, 1, &metric_sub_page_cnt, &metric_sub_cpu_idx, 0o600, 1, metric_part_max) != 0) {
                log.kvFmt("supervisor", "startPaymentPipelineProcess", "metric workspace create failed: {s}", .{metric_name_z});
                return error.MetricWkspCreateFailed;
            }
            metric_wksp_ptr = c_abi.wksp.wkspAttach(metric_name_z) orelse return error.MetricWkspAttachFailed;
        }
        if (metric_in_wksp_idx != c_abi.topob.not_found) {
            metric_in_footprint = c_abi.topob.topoWkspFootprint(built_topo.topo, metric_in_wksp_idx);
            metric_in_part_max = c_abi.topob.topoWkspPartMax(built_topo.topo, metric_in_wksp_idx);
            metric_in_page_cnt = metric_in_footprint / c_abi.wksp.shmem_normal_page_sz + 16;
            var metric_in_sub_page_cnt: [1]usize = .{metric_in_page_cnt};
            var metric_in_sub_cpu_idx: [1]usize = .{0};
            if (c_abi.wksp.wkspNewNamed(metric_in_name_z, c_abi.wksp.shmem_normal_page_sz, 1, &metric_in_sub_page_cnt, &metric_in_sub_cpu_idx, 0o600, 1, metric_in_part_max) != 0) {
                log.kvFmt("supervisor", "startPaymentPipelineProcess", "metric_in workspace create failed: {s}", .{metric_in_name_z});
                return error.MetricInWkspCreateFailed;
            }
            metric_in_wksp_ptr = c_abi.wksp.wkspAttach(metric_in_name_z) orelse return error.MetricInWkspAttachFailed;
        }

        // v2.22.S4 Task 0: Set wksp ptr + create objects for metric/metric_in
        // so parent-side topoObjLaddr/gaddr resolves valid content.
        // Also initialize all fd_topo_wksp_t fields (page_cnt, known_footprint,
        // numa_idx) that Firedancer's fd_topo_create_workspace sets, so child
        // tile processes reading these fields during fd_topo_workspace_fill
        // get valid values instead of zero.
        if (metric_wksp_ptr) |metric_wksp| {
            if (metric_wksp_idx == c_abi.topob.not_found) return error.MissingMetricWorkspaceIdx;
            c_abi.topob.topoWkspSetPtr(built_topo.topo, metric_wksp_idx, metric_wksp);
            c_abi.topob.topoWkspSetPageCnt(built_topo.topo, metric_wksp_idx, metric_page_cnt);
            c_abi.topob.topoWkspSetKnownFootprint(built_topo.topo, metric_wksp_idx, metric_footprint);
            c_abi.topob.topoWkspSetNumaIdx(built_topo.topo, metric_wksp_idx, 0);
            c_abi.topob.topoWkspNew(built_topo.topo, metric_wksp_idx);
        }
        if (metric_in_wksp_ptr) |metric_in_wksp| {
            if (metric_in_wksp_idx == c_abi.topob.not_found) return error.MissingMetricInWorkspaceIdx;
            c_abi.topob.topoWkspSetPtr(built_topo.topo, metric_in_wksp_idx, metric_in_wksp);
            c_abi.topob.topoWkspSetPageCnt(built_topo.topo, metric_in_wksp_idx, metric_in_page_cnt);
            c_abi.topob.topoWkspSetKnownFootprint(built_topo.topo, metric_in_wksp_idx, metric_in_footprint);
            c_abi.topob.topoWkspSetNumaIdx(built_topo.topo, metric_in_wksp_idx, 0);
            c_abi.topob.topoWkspNew(built_topo.topo, metric_in_wksp_idx);
        }

        // Inject the attached workspace into the topology and instantiate
        // every object's content (mcache/dcache/fseq/metrics/cnc — "tile"
        // has no .new) via the same fd_topob callback array used to
        // compute the layout above.
        c_abi.topob.topoWkspSetPtr(built_topo.topo, built_topo.wksp_idx, wksp);
        c_abi.topob.topoWkspSetPageCnt(built_topo.topo, built_topo.wksp_idx, page_cnt);
        c_abi.topob.topoWkspSetKnownFootprint(built_topo.topo, built_topo.wksp_idx, footprint);
        c_abi.topob.topoWkspSetNumaIdx(built_topo.topo, built_topo.wksp_idx, 0);
        c_abi.topob.topoWkspNew(built_topo.topo, built_topo.wksp_idx);

        // Verify all known topology workspaces were joined and have non-zero footprint.
        // Catches wksp join failures (ptr=NULL) and allocation failures early,
        // as errors: a std.debug.assert would be compiled out of a release build.
        // Metric workspaces are only created when the metric tile is present,
        // so skip their validation when has_metric_tile is false.
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "About to validate workspaces", .{});
        {
            log.kvFmt("supervisor", "startPaymentPipelineProcess", "Validating main wksp joined={any} footprint={d}", .{
                c_abi.topob.topoValidateWorkspaceJoined(built_topo.topo, built_topo.wksp_idx),
                c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.wksp_idx),
            });
            if (!c_abi.topob.topoValidateWorkspaceJoined(built_topo.topo, built_topo.wksp_idx)) return error.WkspNotJoined;
            if (c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.wksp_idx) == 0) return error.WkspEmptyFootprint;
            if (built_topo.metric_wksp_idx != c_abi.topob.not_found) {
                log.kvFmt("supervisor", "startPaymentPipelineProcess", "Validating metric wksp joined={any} footprint={d}", .{
                    c_abi.topob.topoValidateWorkspaceJoined(built_topo.topo, built_topo.metric_wksp_idx),
                    c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.metric_wksp_idx),
                });
                if (!c_abi.topob.topoValidateWorkspaceJoined(built_topo.topo, built_topo.metric_wksp_idx)) return error.MetricWkspNotJoined;
                if (c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.metric_wksp_idx) == 0) return error.MetricWkspEmptyFootprint;
            }
            if (built_topo.metric_in_wksp_idx != c_abi.topob.not_found) {
                log.kvFmt("supervisor", "startPaymentPipelineProcess", "Validating metric_in wksp joined={any} footprint={d}", .{
                    c_abi.topob.topoValidateWorkspaceJoined(built_topo.topo, built_topo.metric_in_wksp_idx),
                    c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.metric_in_wksp_idx),
                });
                if (!c_abi.topob.topoValidateWorkspaceJoined(built_topo.topo, built_topo.metric_in_wksp_idx)) return error.MetricInWkspNotJoined;
                if (c_abi.topob.topoWkspFootprint(built_topo.topo, built_topo.metric_in_wksp_idx) == 0) return error.MetricInWkspEmptyFootprint;
            }
        }
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "Workspace validation passed", .{});

        log.kvFmt("supervisor", "startPaymentPipelineProcess", "Workspace validation passed, allocating ProcessState", .{});
        const bytes = try self.allocator.alignedAlloc(u8, .fromByteUnits(@alignOf(ProcessState)), @sizeOf(ProcessState));
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "ProcessState allocated", .{});
        const state: *ProcessState = @ptrCast(@alignCast(bytes));
        const tile_cnt = self.topo.tiles.len;
        state.* = .{
            .wksp = wksp,
            .metric_wksp = metric_wksp_ptr,
            .metric_in_wksp = metric_in_wksp_ptr,
            .built_topo = built_topo,
            .workspace_name = try self.allocator.dupe(u8, full_workspace_name),
            .run_dir = try self.allocator.dupe(u8, config.run_dir),
            .cnc_gaddrs = try self.allocator.alloc(usize, tile_cnt),
            .cncs = try self.allocator.alloc(?*c_abi.cnc.Cnc, tile_cnt),
            .tile_cnc_idx = try tileCncIndices(self.allocator, self.topo.tiles, &built_topo),
            .children = try self.allocator.alloc(ChildRecord, tile_cnt),
            .heartbeat_stale_after_ms = heartbeat_stale_after_ms,
            .stop_grace_ns = resolvedStopGraceNs(config),
            .placement_report = placement_report,
        };
        for (state.cnc_gaddrs) |*v| v.* = 0;
        for (state.cncs) |*v| v.* = null;
        for (state.children) |*v| v.* = .{ .child = null, .ownership = .vacant };
        state.suppress_cnc = try self.allocator.alloc(bool, tile_cnt);
        for (state.suppress_cnc) |*v| v.* = false;
        auxiliary_workspaces_owned_by_state = true;
        built_topo_owned_by_state = true;
        self.process_state = state;
        boot_needs_halt = false;
        // stopProcess is best-effort cleanup; outer error already discarded.
        errdefer self.stopProcess(io) catch |err| std.log.err("errdefer cleanup stop: {any}", .{err});

        // Resolve every tile's cnc content (created above by
        // topoWkspNew's cnc .new callback) into the gaddr-based form
        // LaunchSpec consumes, and join it parent-side so stopProcess can
        // signal halt. Only how these
        // objects get created changed (fd_topob instead of a hand-rolled
        // wkspAlloc); how children join them (LaunchSpec's gaddr fields)
        // is unchanged. tile_infos is indexed by Firedancer tile index,
        // so built_topo.cnc_obj_id[i] is correct for every Firedancer i.
        for (state.cnc_gaddrs, 0..) |*gaddr, i| {
            const laddr = c_abi.topob.topoObjLaddr(built_topo.topo, built_topo.cnc_obj_id[i]);
            const gaddr_val = c_abi.wksp.wkspGaddr(wksp, laddr);
            log.kvFmt("supervisor", "startPaymentPipelineProcess", "cnc_obj_id[{d}]={d}", .{ i, built_topo.cnc_obj_id[i] });
            gaddr.* = gaddr_val;
        }
        for (state.cncs, 0..) |*maybe_cnc, i| {
            const laddr = c_abi.topob.topoObjLaddr(built_topo.topo, built_topo.cnc_obj_id[i]);
            maybe_cnc.* = c_abi.cnc.cncJoin(laddr) orelse return error.CncJoinFailed;
        }

        // Resolve every channel's mcache/dcache/fseq (created above by
        // topoWkspNew's mcache/dcache/fseq .new callbacks) into the same
        // gaddr-based LinkHandles shape rt.link.create used to build by
        // hand.
        const chan_cnt = self.topo.channels.len;
        const link_handles = try self.allocator.alloc(rt.link.LinkHandles, chan_cnt);
        defer self.allocator.free(link_handles);
        for (link_handles, 0..) |*lh, i| lh.* = channelHandles(state, self.topo.channels[i], i);

        var self_exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_exe_path = config.tile_exe_path orelse try util.process.selfExePath(&self_exe_path_buf);

        // Payment-pipeline test config is identical for every tile in the
        // run, so it's written once here rather than duplicated into each
        // tile's own LaunchSpec (v2.14.S8.T2: keeps that generic bootstrap
        // record free of payment-pipeline-specific fields). Stem children
        // read it back via tile_main_config.zig's loaders, which derive this
        // same path from their LaunchSpec's shmemPath().
        const payment_config_path = try std.fmt.allocPrint(self.allocator, "{s}/payment_pipeline.config", .{config.run_dir});
        defer self.allocator.free(payment_config_path);
        try tiles_mod.process.writeProcessConfig(.{
            .pipeline = .{
                .event_count = config.event_count,
                .dispatch_template = config.dispatch_template,
            },
        }, io, std.Io.Dir.cwd(), payment_config_path);

        // Each tkmodl instance's governance limits, allowlist and fixture table
        // travel in its own identity-bound file, read only by that child
        // (tile_main_config.zig's loadModelConfig) before the C harness runs.
        try model_instances.writeAll(io, std.Io.Dir.cwd(), config.run_dir, config.model_configs, self.topo);

        // tkagnt's prompt table: read only by that child (tile_main_config.zig's
        // loadAgentSetup), which installs and re-verifies every prompt.
        if (hasTile(self.topo, rt.tile_ids.tkagnt)) try agent_prompts.write(io, std.Io.Dir.cwd(), config.run_dir, config.agent_prompts);

        // v2.14.S8.T4: every self-exec'd child rebuilds this same topology
        // (topo_build.build) to get a real fd_topo_t to hand to
        // fd_topo_run_tile — it needs the exact Topology value this run
        // used (e.g. a test's custom CPU placement), not a hardcoded
        // default, so it's written once here alongside the payment
        // config (see topology_spec.zig's module doc, "finding 5").
        const topology_spec_path = try std.fmt.allocPrint(self.allocator, "{s}/topology.spec", .{config.run_dir});
        defer self.allocator.free(topology_spec_path);
        var topology_spec = try rt.topology_spec.TopologySpec.fromTopology(self.topo, config.metric_port, config.event_count);
        topology_spec.case_rng_seed = config.case_rng_seed;
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "TOPO_SPEC: sizeof={d} magic={x} version={d} tile_cnt={d} chan_cnt={d}", .{
            @sizeOf(rt.topology_spec.TopologySpec),
            topology_spec.magic_field,
            topology_spec.version_field,
            topology_spec.tile_cnt,
            topology_spec.channel_cnt,
        });
        // Override workspace_name with the runtime config value so
        // child tiles look for the readiness marker at the right path
        // (tests set a unique workspace_name like "test0"; the topology
        // source has it hardcoded to "tkpay0").
        topology_spec.workspace_name = try rt.link.WorkspaceName.parse(full_workspace_name);
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "AFTER override: magic={x}", .{topology_spec.magic_field});
        try topology_spec.writeToFile(io, std.Io.Dir.cwd(), topology_spec_path);

        const spawn_log = logger.get();
        {
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "starting payment pipeline process: tile_cnt={d}", .{built_topo.tile_infos.len}) catch "starting payment pipeline process";
            spawn_log.info("supervisor", "spawn", msg);
        }
        for (self.handles, 0..) |*h, i| {
            const tile = self.topo.tiles[i];
            spawn_log.kvFmt("supervisor", "spawn", "tile_idx={d} tile_id={s}", .{ i, tile.name.slice() });

            const spec = try rt.launch_spec.LaunchSpec.init(.{
                .tile_idx = @intCast(i),
                .tile_id = tile.name,
                .tile_kind_id = tile.kind_id,
                .cpu_placement = tile.cpu_placement,
                .workspace_name = launch_workspace_name,
                .cnc_gaddr = state.cnc_gaddrs[state.tile_cnc_idx[i]],
                .shmem_path = config.run_dir,
                .heartbeat_interval_ns = config.heartbeat_interval_ns,
                .crash_after_heartbeats = if (i < config.crash_after_heartbeats.len) config.crash_after_heartbeats[i] else 0,
                .stuck_after_heartbeats = if (config.stuck_tile_idx) |idx| (if (idx == i) config.stuck_after_heartbeats else null) else null,
                .alloc_guard_self_test = if (config.alloc_guard_self_test_tile_idx) |idx| (if (idx == i) config.alloc_guard_self_test else .off) else .off,
                .channels = channels_copy,
                .link_handles = link_handles,
            });
            const spec_path = try std.fmt.allocPrint(self.allocator, "{s}/tile_{d}.spec", .{ config.run_dir, i });
            defer self.allocator.free(spec_path);
            try spec.writeToFile(io, std.Io.Dir.cwd(), spec_path);

            // Minimal explicit child environment: the tile reads its
            // shmem path from the launch spec via --shmem-path (see
            // runtime/boot.zig), not from an inherited environment,
            // matching the least-privilege posture used elsewhere in the
            // runtime (no inherited PATH, secrets, or parent env state).
            // Exception: propagate ZIG_* vars (e.g. ZIG_ALLOCATOR_DEBUG)
            var env = std.process.Environ.Map.init(self.allocator);
            defer env.deinit();
            // In test builds only: propagate ZIG_* vars from the parent so
            // Zig's debug allocator, sanitizer config, and leak detection
            // apply to tile children — a fast step toward SEC-20 (post-init
            // allocation verification).  Do not pollute production env.
            if (rt.test_build.enabled) {
                var j: usize = 0;
                while (std.c.environ[j]) |entry| : (j += 1) {
                    const s = std.mem.span(entry);
                    const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
                    if (std.mem.startsWith(u8, s[0..eq], "ZIG_")) {
                        try env.put(s[0..eq], s[eq + 1 ..]);
                    }
                }
            }

            // Winsock provider DLL initialization on Windows requires the
            // Windows runtime root variables even though the tile otherwise
            // runs with an explicit, non-inherited environment.
            if (@import("builtin").os.tag == .windows) {
                if (std.c.getenv("SystemRoot")) |value| try env.put("SystemRoot", std.mem.span(value));
                if (std.c.getenv("WINDIR")) |value| try env.put("WINDIR", std.mem.span(value));
                if (std.c.getenv("SystemDrive")) |value| try env.put("SystemDrive", std.mem.span(value));
                if (std.c.getenv("PATH")) |value| try env.put("PATH", std.mem.span(value));
            }

            var argv_buf: TileArgvBuf = undefined;
            _ = tile_registry.findById(tile.name) orelse return error.UnregisteredTile;
            const child = try std.process.spawn(io, .{
                .argv = tileArgv(&argv_buf, self_exe_path, spec_path, config.verbose),
                .environ_map = &env,
            });

            spawn_log.kvFmt("supervisor", "spawn", "tile={s} tile_idx={d} pid={any} spec={s}", .{
                tile.name.slice(), i, child.id, spec_path,
            });
            h.pid = child.id;
            h.cpu_placement = tile.cpu_placement;
            h.state = .running;
            state.children[i] = .{
                .child = child,
                .ownership = .owned,
                .numeric_pid = if (child.id) |pid| util.os_api.processDiagnosticPid(pid) else 0,
            };

            switch (tile.cpu_placement) {
                .exclusive, .shared, .floating => {},
            }
        }
        log.kvFmt("supervisor", "startPaymentPipelineProcess", "spawn loop complete: tile_cnt={d}", .{self.topo.tiles.len});
        for (self.handles, 0..) |h, i| {
            log.kvFmt("supervisor", "startPaymentPipelineProcess", "tile {d}: pid={any} state={s}", .{ i, h.pid, @tagName(h.state) });
        }
    }

    /// ── Child Lifecycle ──
    fn updateHandleForOutcome(self: *Supervisor, i: usize, outcome: util.process_api.ProcessOutcome) void {
        // Preserve a real crash: once the supervisor has classified a tile as
        // crashed, subsequent reaps (e.g. during stopProcess teardown) must not
        // overwrite it.  The stale-recovery paths below are only valid for tiles
        // that were *currently* stale at the moment stopProcess started; a tile
        // that already crossed into .crashed is a genuine failure regardless of
        // what the shutdown sequence does to its process.
        if (self.handles[i].state == .crashed) return;
        switch (outcome) {
            .clean_stop, .intentional_termination => {
                // A clean exit after stopProcess() should be treated as a
                // normal stop even if refreshProcessHealth() transiently
                // marked the tile stale before the halt/reap completed.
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
    }

    fn pollChild(self: *Supervisor, i: usize) void {
        const state = self.process_state orelse return;
        const record = &state.children[i];
        if (record.ownership != .owned) return;
        const child = &(record.child orelse return);
        self.recordPollResult(i, self.process_operations.poll(child));
    }

    fn pollAllOwned(self: *Supervisor) bool {
        const state = self.process_state orelse return false;
        for (state.children, 0..) |_, i| self.pollChild(i);
        return for (state.children) |record| {
            if (record.ownership == .owned) break true;
        } else false;
    }

    pub fn reapExitedChildrenNoHang(self: *Supervisor) void {
        _ = self.pollAllOwned();
    }

    /// ── Health Monitoring ──
    pub fn refreshProcessHealth(self: *Supervisor) void {
        const log = logger.get();
        log.enter("supervisor", "refreshProcessHealth");
        defer log.exit("supervisor", "refreshProcessHealth");
        const state = self.process_state orelse return;
        const now_ns = self.process_operations.now();
        const now_ms = heartbeatNowMs(now_ns) orelse return;
        log.kvFmt("supervisor", "refreshProcessHealth", "now_ms={d} stale_ms={d} tile_count={d}", .{ now_ms, state.heartbeat_stale_after_ms, state.cncs.len });
        const tile_cnt = state.cncs.len;
        for (state.suppress_cnc[0..tile_cnt]) |*v| v.* = false;
        for (state.children[0..], 0..) |*record, i| {
            const fd_idx = state.tile_cnc_idx[i];
            if (record.ownership != .owned) {
                state.suppress_cnc[fd_idx] = true;
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: ownership not owned, suppressing cnc", .{i});
                continue;
            }
            const child = &(record.child orelse {
                state.suppress_cnc[fd_idx] = true;
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: no child ptr, suppressing cnc", .{i});
                continue;
            });
            const result = self.process_operations.poll(child);
            self.recordPollResult(i, result);
            switch (result) {
                .running => {},
                .observation => |observation| switch (observation) {
                    .stopped => state.suppress_cnc[fd_idx] = true,
                    .exited, .signaled => state.suppress_cnc[fd_idx] = true,
                },
                .no_child, .failed => state.suppress_cnc[fd_idx] = true,
            }
            if (self.handles[i].state == .crashed) {
                state.has_child_crashed = true;
                state.suppress_cnc[fd_idx] = true;
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: already crashed, suppressing cnc", .{i});
            }
        }
        // Read heartbeats from surviving tiles only — skip any tile whose
        // child has been reaped (crashed or stopped) so we never dereference
        for (self.handles, 0..) |*h, i| {
            const fd_idx = state.tile_cnc_idx[i];
            const maybe_cnc = state.cncs[fd_idx];
            log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: state={s} suppress={any}", .{ i, @tagName(h.state), state.suppress_cnc[fd_idx] });
            if (h.state != .starting and h.state != .running) {
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: not starting/running, skipping", .{i});
                continue;
            }
            if (state.suppress_cnc[fd_idx]) {
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: suppressed, skipping cnc read", .{i});
                continue;
            }
            const cnc = maybe_cnc orelse {
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: cnc ptr null, skipping", .{i});
                continue;
            };
            // A process can spend substantial time rebuilding and joining the
            // topology before its tile callback reaches RUN (notably on the
            // Windows ARM integration lane).  Its initial heartbeat is not a
            // liveness promise for that boot interval; classify heartbeat
            // staleness only after the tile has entered RUN.
            const sig = c_abi.cnc.signalQuery(cnc);
            log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: sig={d} (expect {d}=RUN)", .{ i, sig, c_abi.cnc.signal_run });
            if (sig != c_abi.cnc.signal_run) continue;
            const heartbeat_ms = c_abi.cnc.heartbeatQuery(cnc);
            // Tickoni stores wrapping u32 milliseconds in the CNC heartbeat.
            // A signed modular delta makes wraparound unambiguous while the
            // configured stale threshold remains below half the u32 range.
            const heartbeat_age_ms = heartbeatAgeMs(now_ms, heartbeat_ms) orelse continue;
            log.kvFmt("supervisor", "refreshProcessHealth", "tile {d}: hb_ms={d} age_ms={d} stale_ms={d}", .{ i, heartbeat_ms, heartbeat_age_ms, state.heartbeat_stale_after_ms });
            if (heartbeat_age_ms > state.heartbeat_stale_after_ms) {
                log.kvFmt("supervisor", "refreshProcessHealth", "tile {d} marked stale: age_ms={d} > stale_ms={d}", .{ i, heartbeat_age_ms, state.heartbeat_stale_after_ms });
                h.state = .stale;
                h.crashed_because = .stale;
            }
        }
    }

    /// ── Metrics Snapshotting ──
    /// v2.14.S1.T14: a snapshot of all tile cnc counters read in process
    /// mode (see snapshotProcessMetrics below). Pipeline tiles (tkings →
    /// tkrnorm → tkdedu → tkpoly → tkaudt) write event-flow counters;
    /// observer tiles (tkrepl, metric, tkdiag) write diagnostic counters.
    /// The supervisor publishes its own local counters into its cnc
    /// app-region (see runtime/cnc_counters.zig's appCounter{Read,Write} and
    /// src/tickoni/tiles/payment_pipeline/process.zig's per-tile counter
    /// layout); this reads them back across the process boundary. Must be called
    /// before stopProcess, which leaves every cnc join and detaches the
    /// workspace.
    pub const ProcessMetricSnapshot = struct {
        /// Events tkgate forwarded to tkings.
        api_published: u64 = 0,
        /// Fragments tkgate dropped for their wire shape (never reached tkings).
        api_wire_invalid: u64 = 0,
        // Pipeline counters (tkings → tkrnorm → tkdedu → tkpoly → tkaudt)
        produced: u64 = 0,
        /// Fragments tkings dropped for their framing (never entered the spine).
        ingest_invalid: u64 = 0,
        normalized: u64 = 0,
        invalid: u64 = 0,
        duplicates: u64 = 0,
        allowed: u64 = 0,
        denied: u64 = 0,
        /// tkpoly: policy update events applied and denied, and the payment policy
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

    /// v2.14.S1.T14 visibility: the CPU placement layout validated at
    /// start time (exclusive/shared/floating counts and whether the
    /// layout is shared-core). Null when no process-mode pipeline has
    /// been started.
    pub fn processPlacementReport(self: *const Supervisor) ?rt.cpu_placement.PlacementReport {
        const state = self.process_state orelse return null;
        return state.placement_report;
    }

    /// The shared-memory handles of topology channel `channel_idx`, resolved in
    /// the supervisor's own workspace join. This is how a producer outside the
    /// tile graph (a test harness, later tkrepl replay) joins a link whose
    /// `src_idx` is `rt.link.external_src`. Null when no process-mode pipeline
    /// has been started or the index is out of range.
    pub fn linkHandles(self: *const Supervisor, channel_idx: usize) ?rt.link.LinkHandles {
        const state = self.process_state orelse return null;
        if (channel_idx >= self.topo.channels.len) return null;
        return channelHandles(state, self.topo.channels[channel_idx], channel_idx);
    }

    /// Returns the underlying fd_topo_t built at start time, for
    /// post-run verification (workspace join, object placement). Null
    /// when no process-mode pipeline has been started.
    pub fn getTopo(self: *const Supervisor) ?*c_abi.topob.Topo {
        const state = self.process_state orelse return null;
        return state.built_topo.topo;
    }

    pub fn snapshotProcessMetrics(self: *Supervisor) ProcessMetricSnapshot {
        const log = logger.get();
        const state = self.process_state orelse return .{};
        log.kvFmt("supervisor", "snapshotProcessMetrics", "process_state exists, tile_infos.len={d}", .{state.built_topo.tile_infos.len});
        var snap = ProcessMetricSnapshot{};
        // Build a suppression mask from live children / non-crashed handles.
        // A crashed child's CNC is corrupted and reading it SIGABRTs the
        // supervisor — the same guard used in refreshProcessHealth.
        //
        // For tiles that are exiting/stopped (not crashed), read their final
        // counter values BEFORE suppressing, so the supervisor captures the
        // last known metrics for stem tiles that exit promptly (e.g. tkaudt
        // with Phase 3.4 event-count gating).
        const tile_cnt = state.cncs.len;
        for (state.suppress_cnc[0..tile_cnt]) |*v| v.* = false;
        for (state.children[0..], 0..) |*record, i| {
            const fd_idx = state.tile_cnc_idx[i];
            if (record.ownership != .owned) {
                state.suppress_cnc[fd_idx] = true;
                // Tile was reaped before we polled it (fast-exit stem tiles).
                // Read its final counter snapshot before suppressing the CNC.
                if (record.terminal_observation) |obs| switch (obs) {
                    .exited, .signaled => {
                        const tile_info = state.built_topo.tile_infos[fd_idx];
                        if (state.cncs[fd_idx]) |cnc| {
                            const id = tile_info.tile_id;
                            if (tile_registry.findById(id)) |tile_entry| {
                                for (tile_entry.counters) |c| {
                                    const v = rt.cnc_counters.appCounterRead(cnc, c.idx);
                                    switch (c.field) {
                                        .produced => snap.produced = v,
                                        .ingest_invalid => snap.ingest_invalid = v,
                                        .api_published => snap.api_published = v,
                                        .api_wire_invalid => snap.api_wire_invalid = v,
                                        .normalized => snap.normalized = v,
                                        .invalid => snap.invalid = v,
                                        .duplicates => snap.duplicates = v,
                                        .allowed => snap.allowed += v,
                                        .denied => snap.denied += v,
                                        .policy_updates_applied => snap.policy_updates_applied = v,
                                        .policy_updates_denied => snap.policy_updates_denied = v,
                                        .policy_limit_cents => snap.policy_limit_cents[c.lane] = v,
                                        .policy_version => snap.policy_version = v,
                                        .audited => snap.audited = v,
                                        .replay_checked => snap.replay_checked = v,
                                        .replay_match => snap.replay_match = v,
                                        .metric_snapshots => snap.metric_snapshots = v,
                                        .diag_crashed_tile => snap.diag_crash_count = v,
                                        .diag_sandbox_failures => snap.diag_sandbox_count = v,
                                        .diag_tiles_reporting => snap.diag_tiles_reporting = v,
                                        .diag_fragments_accepted => snap.diag_fragments_accepted = v,
                                        .diag_fragments_rejected => snap.diag_fragments_rejected = v,
                                        .metric_boot_timestamp => snap.metric_boot_timestamp = v,
                                        .agent_dispatched => snap.agent_dispatched = v,
                                        .agent_results => snap.agent_results = v,
                                        .agent_denied => snap.agent_denied = v,
                                        .agent_tokens => snap.agent_tokens = v,
                                        .agent_embeddings => snap.agent_embeddings = v,
                                        .forwarded => snap.forwarded = v,
                                        .dispatch_scheduled => snap.dispatch_scheduled = v,
                                        .tool_consumed => snap.tool_consumed = v,
                                        .adapter_consumed => snap.adapter_consumed = v,
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                };
                continue;
            }
            const child = &(record.child orelse {
                state.suppress_cnc[fd_idx] = true;
                log.kvFmt("supervisor", "snapshotProcessMetrics", "tile {d}: no child ptr, suppress", .{i});
                continue;
            });
            const result = self.process_operations.poll(child);
            self.recordPollResult(i, result);
            switch (result) {
                .running => {},
                .observation => |obs| {
                    // Read counters for tiles that are exiting or stopped.
                    // This captures final metrics before the tile is
                    // reaped (ownership = .reaped) and CNC suppressed.
                    switch (obs) {
                        .stopped => state.suppress_cnc[fd_idx] = true,
                        .exited, .signaled => {
                            state.suppress_cnc[fd_idx] = true;
                            // Read the final counter snapshot before the
                            // tile's CNC is suppressed. The tile process
                            // has exited, but CNC shared memory is still
                            // mapped parent-side (not yet detached).
                            const tile_info = state.built_topo.tile_infos[fd_idx];
                            if (state.cncs[fd_idx]) |cnc| {
                                const id = tile_info.tile_id;
                                if (tile_registry.findById(id)) |tile_entry| {
                                    for (tile_entry.counters) |c| {
                                        const v = rt.cnc_counters.appCounterRead(cnc, c.idx);
                                        switch (c.field) {
                                            .produced => snap.produced = v,
                                            .ingest_invalid => snap.ingest_invalid = v,
                                            .api_published => snap.api_published = v,
                                            .api_wire_invalid => snap.api_wire_invalid = v,
                                            .normalized => snap.normalized = v,
                                            .invalid => snap.invalid = v,
                                            .duplicates => snap.duplicates = v,
                                            .allowed => snap.allowed += v,
                                            .denied => snap.denied += v,
                                            .policy_updates_applied => snap.policy_updates_applied = v,
                                            .policy_updates_denied => snap.policy_updates_denied = v,
                                            .policy_limit_cents => snap.policy_limit_cents[c.lane] = v,
                                            .policy_version => snap.policy_version = v,
                                            .audited => snap.audited = v,
                                            .replay_checked => snap.replay_checked = v,
                                            .replay_match => snap.replay_match = v,
                                            .metric_snapshots => snap.metric_snapshots = v,
                                            .diag_crashed_tile => snap.diag_crash_count = v,
                                            .diag_sandbox_failures => snap.diag_sandbox_count = v,
                                            .diag_tiles_reporting => snap.diag_tiles_reporting = v,
                                            .diag_fragments_accepted => snap.diag_fragments_accepted = v,
                                            .diag_fragments_rejected => snap.diag_fragments_rejected = v,
                                            .metric_boot_timestamp => snap.metric_boot_timestamp = v,
                                            .agent_dispatched => snap.agent_dispatched = v,
                                            .agent_results => snap.agent_results = v,
                                            .agent_denied => snap.agent_denied = v,
                                            .agent_tokens => snap.agent_tokens = v,
                                            .agent_embeddings => snap.agent_embeddings = v,
                                            .forwarded => snap.forwarded = v,
                                            .dispatch_scheduled => snap.dispatch_scheduled = v,
                                            .tool_consumed => snap.tool_consumed = v,
                                            .adapter_consumed => snap.adapter_consumed = v,
                                        }
                                    }
                                }
                            }
                        },
                    }
                },
                .no_child, .failed => state.suppress_cnc[fd_idx] = true,
            }
            if (self.handles[i].state == .crashed) state.suppress_cnc[fd_idx] = true;
        }
        for (state.built_topo.tile_infos, 0..) |info, i| {
            if (state.suppress_cnc[i]) {
                log.kvFmt("supervisor", "snapshotProcessMetrics", "tile {s}({d}): suppressed", .{ info.tile_id.slice(), i });
                continue;
            }
            log.kvFmt("supervisor", "snapshotProcessMetrics", "tile {s}({d}): reading cnc", .{ info.tile_id.slice(), i });
            const cnc = state.cncs[i] orelse {
                log.kvFmt("supervisor", "snapshotProcessMetrics", "tile {s}({d}): cnc null", .{ info.tile_id.slice(), i });
                continue;
            };
            const entry = tile_registry.findById(info.tile_id) orelse continue;
            for (entry.counters) |c| {
                const v = rt.cnc_counters.appCounterRead(cnc, c.idx);
                log.kvFmt("supervisor", "snapshotProcessMetrics", "tile={s} firedancer_idx={d} counter_idx={d} field={s} val={d}", .{ info.tile_id.slice(), i, c.idx, @tagName(c.field), v });
                switch (c.field) {
                    .produced => snap.produced = v,
                    .ingest_invalid => snap.ingest_invalid = v,
                    .api_published => snap.api_published = v,
                    .api_wire_invalid => snap.api_wire_invalid = v,
                    .normalized => snap.normalized = v,
                    .invalid => snap.invalid = v,
                    .duplicates => snap.duplicates = v,
                    .allowed => snap.allowed += v,
                    .denied => snap.denied += v,
                    .policy_updates_applied => snap.policy_updates_applied = v,
                    .policy_updates_denied => snap.policy_updates_denied = v,
                    .policy_limit_cents => snap.policy_limit_cents[c.lane] = v,
                    .policy_version => snap.policy_version = v,
                    .audited => snap.audited = v,
                    .replay_checked => snap.replay_checked = v,
                    .replay_match => snap.replay_match = v,
                    .metric_snapshots => snap.metric_snapshots = v,
                    .diag_crashed_tile => snap.diag_crash_count = v,
                    .diag_sandbox_failures => snap.diag_sandbox_count = v,
                    .diag_tiles_reporting => snap.diag_tiles_reporting = v,
                    .diag_fragments_accepted => snap.diag_fragments_accepted = v,
                    .diag_fragments_rejected => snap.diag_fragments_rejected = v,
                    .metric_boot_timestamp => snap.metric_boot_timestamp = v,
                    .agent_dispatched => snap.agent_dispatched = v,
                    .agent_results => snap.agent_results = v,
                    .agent_denied => snap.agent_denied = v,
                    .agent_tokens => snap.agent_tokens = v,
                    .agent_embeddings => snap.agent_embeddings = v,
                    .forwarded => snap.forwarded = v,
                    .dispatch_scheduled => snap.dispatch_scheduled = v,
                    .tool_consumed => snap.tool_consumed = v,
                    .adapter_consumed => snap.adapter_consumed = v,
                }
            }
        }
        return snap;
    }

    /// Timestamped process-mode metric snapshot for per-tile visibility during execution.
    /// Fixes V2.22.S4 "No black boxes" audit FAIL #1.
    pub const ProcessMetricSnapshotWithTime = struct {
        epoch_ns: u64,
        produced: u64 = 0,
        normalized: u64 = 0,
        invalid: u64 = 0,
        duplicates: u64 = 0,
        allowed: u64 = 0,
        denied: u64 = 0,
        /// tkpoly: policy update events applied and denied, and the payment policy
        /// it holds: a limit per currency (0 while that currency has none).
        policy_updates_applied: u64 = 0,
        policy_updates_denied: u64 = 0,
        /// One limit per currency, indexed by Currency.index().
        policy_limit_cents: [c_abi.currency.count]u64 = @splat(0),
        policy_version: u64 = 0,
        audited: u64 = 0,
        replay_checked: u64 = 0,
        replay_match: u64 = 0,
        metric_snapshots: u64 = 0,
        diag_crash_count: u64 = 0,
        diag_sandbox_count: u64 = 0,
        metric_boot_timestamp: u64 = 0,
        agent_dispatched: u64 = 0,
        agent_results: u64 = 0,
        agent_denied: u64 = 0,
        agent_tokens: u64 = 0,
        agent_embeddings: u64 = 0,
    };

    /// Convert a plain ProcessMetricSnapshot into a timestamped version.
    fn processSnapToWithTime(snap: ProcessMetricSnapshot, epoch: u64) ProcessMetricSnapshotWithTime {
        return .{
            .epoch_ns = epoch,
            .produced = snap.produced,
            .normalized = snap.normalized,
            .invalid = snap.invalid,
            .duplicates = snap.duplicates,
            .allowed = snap.allowed,
            .denied = snap.denied,
            .audited = snap.audited,
            .replay_checked = snap.replay_checked,
            .replay_match = snap.replay_match,
            .metric_snapshots = snap.metric_snapshots,
            .diag_crash_count = snap.diag_crash_count,
            .diag_sandbox_count = snap.diag_sandbox_count,
            .metric_boot_timestamp = snap.metric_boot_timestamp,
        };
    }

    /// Read process metrics, annotate with current time.
    pub fn snapshotProcessMetricsWithTime(self: *const Supervisor) ProcessMetricSnapshotWithTime {
        const snap = self.snapshotProcessMetrics();
        return processSnapToWithTime(snap, @intCast(util.process.monotonicNanos()));
    }

    /// Read metrics for a single tile in process-mode.
    pub fn snapshotProcessMetricsForTile(self: *Supervisor, tile_idx: usize) !ProcessMetricSnapshot {
        const state = self.process_state orelse return error.NoProcessState;
        const fd_idx = state.tile_cnc_idx[tile_idx];
        const cnc = state.cncs[fd_idx] orelse return error.CncNotFound;
        const info = state.built_topo.tile_infos[fd_idx];
        const entry = tile_registry.findById(info.tile_id) orelse return error.TileNotFound;
        var snap = ProcessMetricSnapshot{};
        // Guard: skip CNC reads for crashed/terminated children — same
        // suppress_cnc logic as snapshotProcessMetrics().
        const record = &state.children[tile_idx];
        if (record.ownership != .owned) return error.CncUnreadable;
        if (self.handles[tile_idx].state == .crashed) return error.CncUnreadable;
        const child = &(record.child orelse return error.CncUnreadable);
        const result = self.process_operations.poll(child);
        self.recordPollResult(tile_idx, result);
        switch (result) {
            .running => {},
            .observation => |obs| switch (obs) {
                .stopped, .exited, .signaled => return error.CncUnreadable,
            },
            .no_child, .failed => return error.CncUnreadable,
        }
        for (entry.counters) |c| {
            const v = rt.cnc_counters.appCounterRead(cnc, c.idx);
            switch (c.field) {
                .produced => snap.produced = v,
                .ingest_invalid => snap.ingest_invalid = v,
                .api_published => snap.api_published = v,
                .api_wire_invalid => snap.api_wire_invalid = v,
                .normalized => snap.normalized = v,
                .invalid => snap.invalid = v,
                .duplicates => snap.duplicates = v,
                .allowed => snap.allowed += v,
                .denied => snap.denied += v,
                .policy_updates_applied => snap.policy_updates_applied = v,
                .policy_updates_denied => snap.policy_updates_denied = v,
                .policy_limit_cents => snap.policy_limit_cents[c.lane] = v,
                .policy_version => snap.policy_version = v,
                .audited => snap.audited = v,
                .replay_checked => snap.replay_checked = v,
                .replay_match => snap.replay_match = v,
                .metric_snapshots => snap.metric_snapshots = v,
                .diag_crashed_tile => snap.diag_crash_count = v,
                .diag_sandbox_failures => snap.diag_sandbox_count = v,
                .diag_tiles_reporting => snap.diag_tiles_reporting = v,
                .diag_fragments_accepted => snap.diag_fragments_accepted = v,
                .diag_fragments_rejected => snap.diag_fragments_rejected = v,
                .metric_boot_timestamp => snap.metric_boot_timestamp = v,
                .agent_dispatched => snap.agent_dispatched = v,
                .agent_results => snap.agent_results = v,
                .agent_denied => snap.agent_denied = v,
                .agent_tokens => snap.agent_tokens = v,
                .agent_embeddings => snap.agent_embeddings = v,
                .forwarded => snap.forwarded = v,
                .dispatch_scheduled => snap.dispatch_scheduled = v,
                .tool_consumed => snap.tool_consumed = v,
                .adapter_consumed => snap.adapter_consumed = v,
            }
        }
        return snap;
    }

    /// ── Shutdown Coordination ──
    /// Signals every tile to halt via its cnc (crash-only shutdown, not a
    /// POSIX signal — matches fd_cnc's own command/control model), waits
    /// for exit, and fully tears down the shared workspace. Sibling tiles
    /// are not touched by one tile's crash; this only requests a clean
    /// stop of tiles that are still running.
    /// StopProcess: send HALT, reap, deinit shared memory — used for
    /// process-mode tests that use startPaymentPipelineProcess.
    pub fn stopProcess(self: *Supervisor, io: std.Io) !void {
        const log = logger.get();
        log.enter("supervisor", "stopProcess");
        defer log.exit("supervisor", "stopProcess");
        const state = self.process_state orelse return;

        // Observe every child before touching CNC memory.  HALT is sent only
        // to records for which ownership remains with this supervisor.
        _ = self.pollAllOwned();
        const halt_time = self.process_operations.now();
        for (state.children[0..], 0..) |*record, i| {
            if (record.ownership != .owned) continue;
            record.halt_timestamp = halt_time;
            if (state.cncs[state.tile_cnc_idx[i]]) |cnc| c_abi.cnc.signal(cnc, c_abi.cnc.signal_halt);
        }

        const grace_deadline = self.process_operations.now() + @as(i64, @intCast(state.stop_grace_ns));
        while (self.process_operations.now() < grace_deadline) {
            if (!self.pollAllOwned()) break;
            self.process_operations.sleep(5 * std.time.ns_per_ms);
        }

        // Close the poll/force race with one observation immediately before
        // the sole force request for each survivor.
        for (state.children[0..], 0..) |*record, i| {
            if (record.ownership != .owned) continue;
            self.pollChild(i);
            if (record.ownership != .owned) continue;
            const child = record.child orelse continue;
            const pid = child.id orelse continue;
            switch (self.process_operations.terminate(pid)) {
                .accepted => |action| {
                    record.force_action = action;
                    record.force_timestamp = self.process_operations.now();
                    retainAction(&self.handles[i], action);
                },
                .failed => {},
            }
        }

        // One collective deadline bounds all survivors, rather than granting
        // five seconds independently to each child.
        const reap_deadline = self.process_operations.now() + 5 * std.time.ns_per_s;
        while (self.process_operations.now() < reap_deadline) {
            if (!self.pollAllOwned()) break;
            self.process_operations.sleep(5 * std.time.ns_per_ms);
        }
        _ = self.pollAllOwned();

        var unresolved = false;
        for (state.children[0..], 0..) |*record, i| {
            if (record.ownership != .owned) continue;
            unresolved = true;
            self.handles[i].state = .unresolved;
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "unresolved child: pid={d} retries={d}", .{
                record.numeric_pid,
                record.reap_error_count,
            }) catch "unresolved child";
            log.err("supervisor", "stopProcess", msg);
        }
        if (unresolved) {
            // Clean up shared memory before returning. Children have already
            // been reaped (pollAllOwned ran above). CNC joins and workspace
            // must be torn down so the supervisor process stays healthy for
            // deinit() to observe clean tile state.
            state.deinit(undefined, self.allocator);
            self.process_state = null;
            self.allocator.free(std.mem.asBytes(state));
            return error.UnresolvedChild;
        }

        for (self.handles) |h| {
            if (h.state == .crashed) {
                state.has_child_crashed = true;
                break;
            }
        }
        state.deinit(io, self.allocator);
        // Null after deinit so a second call (e.g. from a defer that follows
        // an explicit stopProcess()) hits this early return instead of
        // double-freeing BuiltTopo allocations.
        self.process_state = null;
        // Free the heap-allocated ProcessState bytes.
        self.allocator.free(std.mem.asBytes(state));
    }

    /// ── Test Harness Integration ──
    /// Installs process operations for deterministic lifecycle tests.  Callers
    /// must restore the native operations before starting unrelated work.
    pub fn setProcessOperations(self: *Supervisor, operations: ProcessOperations) void {
        self.process_operations = operations;
    }

    pub fn childOwnership(self: *const Supervisor, tile_idx: usize) ChildOwnership {
        const state = self.process_state orelse return .vacant;
        return state.children[tile_idx].ownership;
    }

    /// Returns the current handle slice — a read-only snapshot of tile states.
    pub fn monitor(self: *const Supervisor) []const TileHandle {
        return self.handles;
    }

    /// ── Operator Reporting ──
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
        // Reap any children that died during the poll window.
        self.reapExitedChildrenNoHang();
        self.refreshProcessHealth();
        for (self.handles) |h| {
            if (h.state == .crashed) return true;
        }
        return false;
    }
};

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

// Replaces the integration tests' /proc/<pid>/cmdline probes: what verb a
// tkings, tkpoly or tkgate child gets is decided here.
test "tkings, tkpoly and tkgate children are spawned through __stem-run" {
    var buf: TileArgvBuf = undefined;
    inline for (.{ rt.tile_ids.tkings, rt.tile_ids.tkpoly, rt.tile_ids.tkgate }) |tile_id| {
        _ = tile_registry.findById(tile_id) orelse return error.UnregisteredTile;
        try std.testing.expectEqualStrings("__stem-run", tileArgv(&buf, "exe", "spec", false)[1]);
    }
}

test "Supervisor monitor returns correct tile count" {
    const topo = topologies.paymentPipeline();
    var sup = try Supervisor.init(std.testing.allocator, topo);
    defer sup.deinit();

    try std.testing.expectEqual(topo.tiles.len, sup.monitor().len);
}

test "heartbeat stale threshold rounds up to milliseconds" {
    try std.testing.expectEqual(@as(u32, 1), try resolvedHeartbeatStaleAfterMs(.{
        .run_dir = "unused",
        .heartbeat_stale_after_ns = 1,
    }));
    try std.testing.expectEqual(@as(u32, 2), try resolvedHeartbeatStaleAfterMs(.{
        .run_dir = "unused",
        .heartbeat_stale_after_ns = std.time.ns_per_ms + 1,
    }));
}

test "heartbeat stale threshold rejects ambiguous modular ages" {
    const ambiguous_ms = @as(u64, std.math.maxInt(i32)) + 1;
    try std.testing.expectError(error.HeartbeatStaleThresholdTooLarge, resolvedHeartbeatStaleAfterMs(.{
        .run_dir = "unused",
        .heartbeat_stale_after_ns = ambiguous_ms * std.time.ns_per_ms,
    }));
}

test "heartbeat age handles u32 millisecond wraparound" {
    try std.testing.expectEqual(@as(?u32, 26), heartbeatAgeMs(10, std.math.maxInt(u32) - 15));
    try std.testing.expectEqual(@as(?u32, null), heartbeatAgeMs(10, 11));
}

fn installLifecycleTestState(sup: *Supervisor) !*ProcessState {
    const bytes = try sup.allocator.alignedAlloc(u8, .fromByteUnits(@alignOf(ProcessState)), @sizeOf(ProcessState));
    const state: *ProcessState = @ptrCast(@alignCast(bytes));
    const tile_cnt = sup.topo.tiles.len;
    state.* = undefined;
    state.children = try sup.allocator.alloc(ChildRecord, tile_cnt);
    state.cncs = try sup.allocator.alloc(?*c_abi.cnc.Cnc, tile_cnt);
    state.tile_cnc_idx = try sup.allocator.alloc(usize, tile_cnt);
    for (state.tile_cnc_idx, 0..) |*v, i| v.* = i;
    state.cnc_gaddrs = try sup.allocator.alloc(usize, tile_cnt);
    state.suppress_cnc = try sup.allocator.alloc(bool, tile_cnt);
    state.stop_grace_ns = 0;
    // Initialize ALL fields to safe zero/empty values so stopProcess's
    // deinit() doesn't free undefined pointers and GPE under kcov.
    for (state.children) |*v| v.* = .{ .child = null, .ownership = .vacant };
    for (state.cncs) |*v| v.* = null;
    for (state.cnc_gaddrs) |*v| v.* = 0;
    for (state.suppress_cnc) |*v| v.* = false;
    state.built_topo = .{
        .buf = &.{},
        .topo = @ptrFromInt(1),
        .wksp_idx = 0,
        .metric_wksp_idx = c_abi.topob.not_found,
        .metric_in_wksp_idx = c_abi.topob.not_found,
        .metric_tile_idx = c_abi.topob.not_found,
        .metric_tile_obj_id = 0,
        .cnc_obj_id = &.{},
        .link_obj_id = &.{},
        .tile_infos = &.{},
    };
    // workspace_name and run_dir are []u8 — set to empty so deinit's
    // allocator.free() doesn't GPE on undefined pointers.
    state.workspace_name = ""[0..0];
    state.run_dir = ""[0..0];
    // wksp is a non-nullable pointer — set to dummy so deinit's wkspDetach
    // doesn't crash. The dummy won't be used in these tests.
    state.wksp = @ptrFromInt(1);
    state.metric_wksp = null;
    state.metric_in_wksp = null;
    state.heartbeat_stale_after_ms = 0;
    state.placement_report = .{
        .exclusive_count = 0,
        .shared_count = 0,
        .floating_count = 0,
        .shared_core = false,
    };
    state.has_child_crashed = false;
    sup.process_state = state;
    return state;
}

fn removeLifecycleTestState(sup: *Supervisor) void {
    const state = sup.process_state orelse return;
    // These lifecycle tests don't start a real pipeline, so deinit() is
    // skipped — the tests may leave children in .owned state which
    // deinit() asserts against. Just null the pointer and free raw bytes.
    sup.process_state = null;
    sup.allocator.free(std.mem.asBytes(state));
}

fn tileIndexTestTopo(infos: []rt.topo_build.BuiltTopoTileInfo) rt.topo_build.BuiltTopo {
    return .{
        .buf = &.{},
        .topo = @ptrFromInt(1),
        .wksp_idx = 0,
        .metric_wksp_idx = c_abi.topob.not_found,
        .metric_in_wksp_idx = c_abi.topob.not_found,
        .metric_tile_idx = c_abi.topob.not_found,
        .metric_tile_obj_id = 0,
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
        try std.testing.expectError(error.MissingDispatchTemplate, validateDispatchTemplate(with_disp, null));
        try validateDispatchTemplate(with_disp, .{});
    }
    const payments = topologies.paymentPipelineProcess();
    try validateDispatchTemplate(payments, null);
    try std.testing.expectError(error.UnexpectedDispatchTemplate, validateDispatchTemplate(payments, .{}));
}

test "agent prompts are refused where no tkagnt reads them, and bounded where one does" {
    try validateAgentPrompts(topologies.agentProcess(1), &.{"a prompt"});
    try validateAgentPrompts(topologies.agentProcess(1), &.{});
    try std.testing.expectError(error.UnexpectedAgentPrompts, validateAgentPrompts(topologies.paymentPipelineProcess(), &.{"a prompt"}));
    try std.testing.expectError(error.AgentPromptBound, validateAgentPrompts(topologies.agentProcess(1), &.{""}));
}

test "the registry accepts the full investment workflow and the agent topologies" {
    try tile_registry.validate(topologies.investmentWorkflow());
    try tile_registry.validate(topologies.agentProcess(1));
    try tile_registry.validate(topologies.agentProcess(3));
}
