/// tkadpt through the real supervisor and stem child, in the smallest topology
/// it starts in (topologies.minimalWithToolProcess): agentProcess(1) plus
///
///   tkagnt -> tktool -> tkadpt, tktool -> tkaudt, tkadpt -> tkaudt
///
/// tkadpt is a placeholder (tk_pass_stem.c, shared with tktool): an idle
/// bounded consumer with no adapter semantics, since tktool forwards no tool
/// request yet. What is proved here:
///   * it boots to CNC RUN and its heartbeat advances while idle;
///   * through a run of agent requests it consumes nothing and publishes
///     nothing (no audit record is its own), and its CNC counter says so;
///   * it has no event gate: it outlives the run and stops only on HALT.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const topologies = @import("topologies");
const util = @import("util");
const tiles = @import("tiles");
const stem_liveness = @import("stem_liveness");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;

const Supervisor = supervisor_mod.Supervisor;
const model_instances = supervisor_mod.model_instances;
const mrs = tiles.model_request_source;

/// The tile under test.
const tile_id = rt.tile_ids.tkadpt;

const max_polls: u32 = 2000;
const poll_ns: u64 = 5 * std.time.ns_per_ms;

fn tileScratch(sup: *Supervisor, name: []const u8) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, name), 0);
    if (idx == c_abi.topob.not_found) return error.TileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, idx));
}

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);
}

/// One minimalWithToolProcess run of `event_count` agent requests (0: idle
/// until HALT): one fixture-mode tkmodl serving the `low` tier from captured
/// responses, the default source as the dispatch template, and its prompts.
const AdptRun = struct {
    sup: Supervisor,
    tmp: @TypeOf(util.tmpDir()),
    arena: std.heap.ArenaAllocator,
    feed: Harness = .{},

    fn start(self: *AdptRun, event_count: u64) !void {
        const source = mrs.ModelRequestSource{};
        self.tmp = util.tmpDir();
        errdefer self.tmp.cleanup();
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const scratch = try a.alloc(u8, mrs.scratchBytes(source.shape) + 64);
        const contents = try a.alloc(model_instances.FixtureContent, source.shape.fixtures);
        for (contents, 0..) |*c, i| {
            const buf = try a.alloc(u8, mrs.scratchBytes(source.shape));
            const n = mrs.fillResponse(buf, .llm, i, source.shape);
            c.* = .{ .key = mrs.fixtureKey(i), .bytes = buf[0..n] };
        }
        const configs = try a.alloc(model_instances.InstanceConfig, 1);
        configs[0] = .{ .kind_id = 0, .tier = .low, .config = mrs.fixtureConfig(.llm, source.shape, scratch), .contents = contents };

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const run_dir = path_buf[0..try self.tmp.dir.realPath(std.testing.io, &path_buf)];
        self.sup = try Supervisor.initForTest(std.testing.allocator, topologies.minimalWithToolProcess());
        errdefer self.sup.deinit();
        self.feed = .{};
        var ws_buf: [16]u8 = undefined;
        try self.sup.startProcess(std.testing.io, .{
            .run_dir = run_dir,
            .manifest = rt.manifest.testing,
            .event_count = event_count,
            .heartbeat_stale_after_ns = stem_liveness.stale_after_ns,
            .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
            .workspace_name = util.nextWorkspaceName(&ws_buf),
            .metric_port = util.nextMetricPort(),
            .model_configs = configs,
            .dispatch_template = source,
            .agent_prompts = try mrs.prompts(source.shape, a),
            .agent_tier = .low,
        });
        if (event_count > 0) try self.feed.start(std.testing.allocator, &self.sup, .{ .agent_requests = source }, event_count);
    }

    fn deinit(self: *AdptRun) void {
        // The harness writes into the shared workspace: stop it first.
        self.feed.finish();
        self.sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
        self.sup.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }
};

test "tkadpt_integration: an idle tkadpt reaches CNC RUN, advances its heartbeat, and stops on HALT" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    var run: AdptRun = undefined;
    try run.start(0);
    defer run.deinit();

    // Every stem tile of the fixture, tkadpt among them.
    try stem_liveness.expectStemTilesAlive(&run.sup);
    try stem_liveness.expectNoStemTileStale(&run.sup);
    try expectNoCrash(&run.sup);
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkpass.consumed(try tileScratch(&run.sup, tile_id.slice())));

    const idx = stem_liveness.indexOf(&run.sup, tile_id);
    try run.sup.stopProcess();
    try std.testing.expectEqual(rt.tile.TileState.stopped, run.sup.monitor()[idx].state);
}

test "tkadpt_integration: through a run of agent requests tkadpt consumes and publishes nothing, and outlives the run until HALT" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const event_count: u64 = 8;
    var run: AdptRun = undefined;
    try run.start(event_count);
    defer run.deinit();

    // Per request: its policy decision, one model record and one agent
    // record; plus the case's creation and completion records.
    const records = 3 * event_count + 2;
    const audit = try tileScratch(&run.sup, "tkaudt");
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (c_abi.tkaudit.caseClosed(audit) and c_abi.tkaudit.recordCount(audit) >= records) break;
        util.process.sleepNanos(poll_ns);
    }
    try expectNoCrash(&run.sup);
    try std.testing.expectEqual(@as(usize, records), c_abi.tkaudit.recordCount(audit));
    try std.testing.expectEqual(event_count, run.sup.snapshotProcessMetrics().agent_dispatched);

    // The run went through, and tkadpt took no part in it.
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkpass.consumed(try tileScratch(&run.sup, tile_id.slice())));
    try std.testing.expectEqual(@as(u64, 0), run.sup.snapshotProcessMetrics().adapter_consumed);
    var i: usize = 0;
    while (i < records) : (i += 1) {
        var producer: [6]u8 = undefined;
        c_abi.tkaudit.recordDecidedBy(audit, i, &producer);
        try std.testing.expect(!std.mem.eql(u8, &producer, tile_id.slice()));
    }

    // The agent path stops on the run-end; tkadpt has no event gate, so it is
    // still running until the HALT.
    const agent_idx = stem_liveness.indexOf(&run.sup, rt.tile_ids.tkagnt);
    poll = 0;
    while (poll < max_polls) : (poll += 1) {
        run.sup.refreshProcessHealth();
        if (run.sup.monitor()[agent_idx].state == .stopped) break;
        util.process.sleepNanos(poll_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, run.sup.monitor()[agent_idx].state);
    const idx = stem_liveness.indexOf(&run.sup, tile_id);
    try std.testing.expectEqual(rt.tile.TileState.running, run.sup.monitor()[idx].state);

    run.feed.finish();
    try run.sup.stopProcess();
    try std.testing.expectEqual(rt.tile.TileState.stopped, run.sup.monitor()[idx].state);
}
