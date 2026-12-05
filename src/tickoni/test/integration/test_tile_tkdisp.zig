/// tkdisp through the real supervisor and stem child, in the smallest topology
/// it starts in (topologies.agentProcess(1)):
///
///   harness -> tkgate -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
///                                                       tkpoly -> tkdisp -> tkagnt -> tkmodl
///                                                                 tkdisp <- tkagnt (terminal results)
///
/// What is proved here, from tkdisp's own scratch:
///   * only events tkpoly allowed reach tkdisp as work: an allowed order
///     intent and allowed agent requests each become exactly one agent
///     request, a policy update and a denied order none;
///   * an order intent is sent as the run's fixed dispatch template, an agent
///     request as its own request; either way the request's run id is the
///     event's source offset plus one, so each terminal result correlates back
///     to its event, in event order;
///   * an allowed agent tier update reaches tkagnt in event order as a tier
///     update request and is answered by one terminal result, with no model
///     call;
///   * a run with nothing to dispatch still ends: tkdisp forwards the run-end
///     and stops on its own.
///
/// tkdisp under load, HALT and the full workflow is covered by
/// test_tile_tkagnt.zig.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const topologies = @import("topologies");
const util = @import("util");
const tiles = @import("tiles");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;

const Supervisor = supervisor_mod.Supervisor;
const model_instances = supervisor_mod.model_instances;
const mrs = tiles.model_request_source;
const TkEvent = ingest.TkEvent;
const Outcome = c_abi.tkagnt.Outcome;

const max_polls: u32 = 2000;
const poll_ns: u64 = 5 * std.time.ns_per_ms;

/// The per-order notional limit of the policy the event lists below create.
const policy_limit_cents: i64 = 100_000;

fn tileScratch(sup: *Supervisor, name: []const u8) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, name), 0);
    if (idx == c_abi.topob.not_found) return error.TileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, idx));
}

fn tileIndex(sup: *const Supervisor, id: rt.tile.TileId) usize {
    for (sup.topo.tiles, 0..) |t, i| if (t.name.eql(id)) return i;
    unreachable; // agentProcess configures every tile this file names.
}

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);
}

/// One agentProcess(1) run fed an explicit event list: one fixture-mode tkmodl
/// serving the `low` tier from captured responses, the default source as the
/// dispatch template, and its prompt table.
const DispRun = struct {
    sup: Supervisor,
    tmp: @TypeOf(util.tmpDir()),
    arena: std.heap.ArenaAllocator,
    feed: Harness = .{},

    fn start(self: *DispRun, events: []const TkEvent) !void {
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
        self.sup = try Supervisor.initForTest(std.testing.allocator, topologies.agentProcess(1));
        errdefer self.sup.deinit();
        self.feed = .{};
        var ws_buf: [16]u8 = undefined;
        try self.sup.startProcess(std.testing.io, .{
            .run_dir = run_dir,
            .manifest = rt.manifest.testing,
            .event_count = events.len,
            .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
            .workspace_name = util.nextWorkspaceName(&ws_buf),
            .metric_port = util.nextMetricPort(),
            .model_configs = configs,
            .dispatch_template = source,
            .agent_prompts = try mrs.prompts(source.shape, a),
            .agent_tier = .low,
        });
        try self.feed.start(std.testing.allocator, &self.sup, .{ .events = events }, 0);
    }

    fn deinit(self: *DispRun) void {
        // The harness writes into the shared workspace: stop it first.
        self.feed.finish();
        self.sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
        self.sup.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Polls until tkdisp holds `results` terminal results and tkaudt has
    /// committed `records` records, the case's completion among them.
    fn wait(self: *DispRun, results: u64, records: usize) !void {
        const disp = try tileScratch(&self.sup, "tkdisp");
        const audit = try tileScratch(&self.sup, "tkaudt");
        var poll: u32 = 0;
        while (poll < max_polls) : (poll += 1) {
            if (c_abi.tkdisp.resultCount(disp) >= results and
                c_abi.tkaudit.caseClosed(audit) and
                c_abi.tkaudit.recordCount(audit) >= records) return;
            util.process.sleepNanos(poll_ns);
        }
    }

    /// Polls until tkdisp has stopped on its own.
    fn waitDispStopped(self: *DispRun) !void {
        const idx = tileIndex(&self.sup, rt.tile_ids.tkdisp);
        var poll: u32 = 0;
        while (poll < max_polls) : (poll += 1) {
            self.sup.refreshProcessHealth();
            if (self.sup.monitor()[idx].state == .stopped) break;
            util.process.sleepNanos(poll_ns);
        }
        try std.testing.expectEqual(rt.tile.TileState.stopped, self.sup.monitor()[idx].state);
    }
};

fn policyCreate(offset: u64) TkEvent {
    return ingest.policyUpdateEvent(.{
        .op = c_abi.tkpoly.op_create,
        .max_order_notional_cents = policy_limit_cents,
        .max_ticker_bps = ingest.default_max_ticker_bps,
        .max_sector_bps = ingest.default_max_sector_bps,
    }, offset);
}

/// Synthetic order `offset`: a buy of 1000 + offset cents for the synthetic
/// account, well inside the policy and its concentration caps.
fn order(offset: u64) TkEvent {
    return ingest.orderEvent(.{ .event_count = 1_000 }, offset);
}

/// Hash of the captured `llm` response for fixture `i`: the proposal hash of
/// a run that resolved to it.
fn responseHash(i: u64) u64 {
    const shape = (mrs.ModelRequestSource{}).shape;
    var buf: [1024]u8 = undefined;
    std.debug.assert(mrs.scratchBytes(shape) <= buf.len);
    const n = mrs.fillResponse(buf[0..mrs.scratchBytes(shape)], .llm, i, shape);
    return c_abi.multipart.messageHash(buf[0..n]);
}

test "tkdisp_integration: each event tkpoly allowed becomes one agent request, correlated back by run id" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const source = mrs.ModelRequestSource{};
    var prompt_scratch: [256]u8 = undefined;
    var over_limit = order(2);
    over_limit.body.order_intent.notional_cents = policy_limit_cents + 1;
    // Source offset = position: tkings numbers the events in arrival order.
    const events = [_]TkEvent{
        policyCreate(0), // 0: allowed, a policy update: not dispatched
        order(1), // 1: allowed order: the dispatch template
        over_limit, // 2: denied order: not dispatched
        ingest.agentRequestEvent(source, 3, prompt_scratch[0..source.shape.prompt_bytes]), // 3: its own request
        ingest.agentRequestEvent(source, 4, prompt_scratch[0..source.shape.prompt_bytes]), // 4: its own request
    };
    // The dispatched events, and the fixture each one's request resolves to:
    // the template is built from the source's offset 0.
    const Want = struct { offset: u64, fixture: u64 };
    const want = [_]Want{
        .{ .offset = 1, .fixture = mrs.fixtureIndexAt(0, source.shape) },
        .{ .offset = 3, .fixture = mrs.fixtureIndexAt(3, source.shape) },
        .{ .offset = 4, .fixture = mrs.fixtureIndexAt(4, source.shape) },
    };

    var run: DispRun = undefined;
    try run.start(&events);
    defer run.deinit();
    // Creation, one decision per event, a model and an agent record per
    // dispatched event, completion.
    const records = 1 + events.len + 2 * want.len + 1;
    try run.wait(want.len, records);
    try expectNoCrash(&run.sup);

    const disp = try tileScratch(&run.sup, "tkdisp");
    try std.testing.expectEqual(@as(u64, want.len), c_abi.tkdisp.eventsSeen(disp));
    try std.testing.expectEqual(@as(u64, want.len), c_abi.tkdisp.scheduled(disp));
    try std.testing.expectEqual(@as(u64, want.len), c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(@as(u64, want.len), run.sup.snapshotProcessMetrics().dispatch_scheduled);
    try std.testing.expectEqual(@as(u64, want.len), c_abi.tkagnt.admitted(try tileScratch(&run.sup, "tkagnt")));

    // One result per dispatched event, in event order, each carrying the
    // event's run id and trace and the answer to its own request.
    for (want, 0..) |w, k| {
        const r = c_abi.tkdisp.result(disp, k);
        try std.testing.expectEqual(w.offset + 1, r.run_id);
        try std.testing.expectEqual(c_abi.trace_id.toInt(events[w.offset].trace_id), c_abi.trace_id.toInt(r.trace_id));
        try std.testing.expectEqual(@backingInt(Outcome.ok), r.outcome);
        try std.testing.expectEqual(responseHash(w.fixture), r.proposal_hash);
    }
    try std.testing.expectEqual(@as(usize, records), c_abi.tkaudit.recordCount(try tileScratch(&run.sup, "tkaudt")));

    // Every request answered and the run-end forwarded: tkdisp stops on its own.
    try run.waitDispStopped();
}

test "tkdisp_integration: an allowed agent tier update is forwarded in event order and answered once" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const source = mrs.ModelRequestSource{};
    var prompt_scratch: [256]u8 = undefined;
    const low: u8 = @backingInt(rt.model_tier.TkAgntModelTier.low);
    const events = [_]TkEvent{
        ingest.agentRequestEvent(source, 0, prompt_scratch[0..source.shape.prompt_bytes]), // 0: a model run
        ingest.agentTierUpdateEvent(.{ .tier = low }, 1), // 1: a tier update, no model call
        ingest.agentRequestEvent(source, 2, prompt_scratch[0..source.shape.prompt_bytes]), // 2: a model run
    };
    var run: DispRun = undefined;
    try run.start(&events);
    defer run.deinit();
    // Creation, one decision per event, a model and an agent record per
    // request, one tier change record, completion.
    const records = 1 + events.len + 2 * 2 + 1 + 1;
    try run.wait(events.len, records);
    try expectNoCrash(&run.sup);

    const disp = try tileScratch(&run.sup, "tkdisp");
    try std.testing.expectEqual(@as(u64, events.len), c_abi.tkdisp.scheduled(disp));
    try std.testing.expectEqual(@as(u64, events.len), c_abi.tkdisp.resultCount(disp));
    for (0..events.len) |k| {
        const r = c_abi.tkdisp.result(disp, k);
        try std.testing.expectEqual(@as(u64, k) + 1, r.run_id);
        try std.testing.expectEqual(c_abi.trace_id.toInt(events[k].trace_id), c_abi.trace_id.toInt(r.trace_id));
        try std.testing.expectEqual(@backingInt(Outcome.ok), r.outcome);
        try std.testing.expectEqual(low, r.source_tier);
    }
    const update = c_abi.tkdisp.result(disp, 1);
    try std.testing.expectEqual(c_abi.tkagnt.request_tier_update, update.request_type);
    try std.testing.expectEqual(@as(u64, 0), update.proposal_hash);
    try std.testing.expectEqual(@as(u32, 0), update.response_len);

    // tkagnt made two model calls, not three, and kept serving `low`.
    const agent = try tileScratch(&run.sup, "tkagnt");
    try std.testing.expectEqual(@as(u64, 2), c_abi.tkagnt.dispatched(agent));
    try std.testing.expectEqual(low, c_abi.tkagnt.currentTier(agent));
    try std.testing.expectEqual(@as(usize, records), c_abi.tkaudit.recordCount(try tileScratch(&run.sup, "tkaudt")));
    try run.waitDispStopped();
}

test "tkdisp_integration: a run with nothing allowed dispatches nothing and still ends" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    // No policy: tkpoly denies every order, so none reaches tkdisp as work.
    const events = [_]TkEvent{ order(0), order(1), order(2) };
    var run: DispRun = undefined;
    try run.start(&events);
    defer run.deinit();
    // Creation, one denial per order, completion.
    try run.wait(0, 1 + events.len + 1);
    try expectNoCrash(&run.sup);

    const disp = try tileScratch(&run.sup, "tkdisp");
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkdisp.eventsSeen(disp));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkdisp.scheduled(disp));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.admitted(try tileScratch(&run.sup, "tkagnt")));
    const audit = try tileScratch(&run.sup, "tkaudt");
    var i: usize = 1;
    while (i <= events.len) : (i += 1) try std.testing.expectEqual(@as(u8, c_abi.tkaudit.POLICY_DENY), c_abi.tkaudit.recordOutcome(audit, i));

    // The run-end alone reaches tkdisp, which forwards it with a count of zero
    // and stops; tkagnt stops behind it.
    try run.waitDispStopped();
    const agent_idx = tileIndex(&run.sup, rt.tile_ids.tkagnt);
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        run.sup.refreshProcessHealth();
        if (run.sup.monitor()[agent_idx].state == .stopped) break;
        util.process.sleepNanos(poll_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, run.sup.monitor()[agent_idx].state);
}
