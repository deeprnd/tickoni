/// Process integration contracts for the agent path, with real child processes
/// and real shared-memory links:
///
///   harness -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt (policy)
///                                              tkpoly -> tkdisp -> tkagnt
///   tkagnt -> tkmodl[tier k] -> tkagnt -> tkaudt (audit) + tkdisp (result)
///
/// Every agent request is an event: it takes the spine, then tkdisp routes it to
/// tkagnt as one fixed record naming its prompt by reference, and tkagnt
/// resolves the prompt from the run's prompt table.
///
/// What is proved here, from the committed state of each tile's own scratch:
///   * every accepted agent request ends in exactly one terminal result, in
///     admission order, with the model's answer attributed to the instance that
///     served it;
///   * the committed audit sequence is the case's creation record, then the
///     event order -- for each event, its policy decision, then the model record
///     (if any) and the agent record of its run -- then the case's completion
///     record; every record carrying its event's trace id and the run's one
///     case id, with a contiguous hash chain that the
///     independent Zig codec re-derives byte for byte;
///   * prompts and responses larger than one fragment (and than the 16-bit fd
///     size) cross every link intact, and audit records carry hashes only;
///   * the agent, not the request, picks the tier: every chat request is served
///     at tkagnt's current tier, whatever tier it names; an allowed agent tier
///     update switches the requests after it and commits an agent_tier_change
///     record; a denied update changes nothing, and an update to a tier no
///     instance serves is an audited denial with no model call;
///   * a model denial is an audited denial with its reason;
///   * more requests than slots, link depth, or credits are back-pressured, never
///     dropped; an administrative HALT drains every accepted request.
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const topologies = @import("topologies");
const util = @import("util");
const audit_zig = @import("audit");
const stem_liveness = @import("stem_liveness");
const ingest = @import("ingest_harness");
const Harness = ingest.Harness;
const metrics_scrape = @import("metrics_scrape");
const capenv = @import("capability").envelope;

const Supervisor = supervisor_mod.Supervisor;
const model_instances = supervisor_mod.model_instances;
const Tier = rt.model_tier.TkAgntModelTier;
const Outcome = c_abi.tkagnt.Outcome;

const tiles = @import("tiles");
const mrs = tiles.model_request_source;

// Tile indexes in topologies.agentProcess(n): tkings, tknorm, tkdedu, tkcase,
// tkpoly, tkaudt, tkdisp, tkagnt, then the tkmodl instances.
const idx_audit = 5;
const idx_agent = 7;
const first_model_idx = 8;

const record_policy_decision: u32 = 2;
const record_model_call: u32 = 3;
const record_proposal: u32 = 5;
const record_denial: u32 = 9;
const record_case_creation: u32 = 13;
const record_case_completion: u32 = 14;
const record_replay_result: u32 = 11;
const record_agent_tier_change: u32 = 15;

const max_polls: u32 = 2000;
const poll_ns: u64 = 5 * std.time.ns_per_ms;

/// ModelDecision tags the denial kinds produce.
const decision_allow_replay: u8 = 1;

const InstanceSpec = struct { kind_id: u8, tier: Tier };

/// The tier tkagnt starts at in these runs: the first chat tier among the
/// run's instances (every run configures one).
fn agentTierOf(specs: []const InstanceSpec) Tier {
    for (specs) |s| if (s.tier != .embedding) return s.tier;
    unreachable;
}

/// The tier that serves the request at `offset` of a run that never changes
/// tkagnt's tier: tkagnt's own for a chat request, whatever tier the request
/// names, and the embedding tier for an embedding request.
fn servingTier(source: mrs.ModelRequestSource, specs: []const InstanceSpec, offset: u64) u8 {
    const named = source.tierAt(offset);
    if (mrs.classOf(named) == .embedding) return named;
    return @backingInt(agentTierOf(specs));
}

fn tileScratch(sup: *Supervisor, name: []const u8, kind_id: usize) !?*anyopaque {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    var name_buf: [8]u8 = undefined;
    const idx = c_abi.topob.topoFindTile(topo, util.toZ(&name_buf, name), kind_id);
    if (idx == c_abi.topob.not_found) return error.TileNotFound;
    return c_abi.topob.topoObjLaddr(topo, c_abi.topob.topoTileObjId(topo, idx));
}

/// Owns the per-instance configurations (fixtures and captured responses) and
/// the agent prompt table of a run: the supervisor copies them into files at
/// start, but the slices must outlive that call.
const Built = struct {
    arena: std.heap.ArenaAllocator,
    configs: []model_instances.InstanceConfig,
    prompts: []const []const u8,

    fn init(backing: std.mem.Allocator, specs: []const InstanceSpec, shape: mrs.Shape) !Built {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const configs = try a.alloc(model_instances.InstanceConfig, specs.len);
        for (specs, configs) |spec, *out| {
            const class = mrs.classOf(@backingInt(spec.tier));
            const scratch = try a.alloc(u8, mrs.scratchBytes(shape) + 64);
            const cfg = mrs.fixtureConfig(class, shape, scratch);
            const contents = try a.alloc(model_instances.FixtureContent, shape.fixtures);
            for (contents, 0..) |*c, i| {
                const buf = try a.alloc(u8, mrs.scratchBytes(shape));
                const n = mrs.fillResponse(buf, class, i, shape);
                c.* = .{ .key = mrs.fixtureKey(i), .bytes = buf[0..n] };
            }
            out.* = .{ .kind_id = spec.kind_id, .tier = spec.tier, .config = cfg, .contents = contents };
        }
        // Allocate before `arena` is copied into the result, or the copy misses these.
        const prompts = try mrs.prompts(shape, a);
        return .{ .arena = arena, .configs = configs, .prompts = prompts };
    }

    fn deinit(self: *Built) void {
        self.arena.deinit();
    }
};

const AgentRun = struct {
    sup: Supervisor,
    tmp: @TypeOf(util.tmpDir()),
    built: Built,
    n_models: usize,
    /// The external producer on tkings's input, its only source.
    harness: Harness = .{},
    /// The metric tile's /metrics port (startWorkflowRun only).
    metric_port: u16 = 0,

    fn deinit(self: *AgentRun) void {
        // The harness writes into the shared workspace: stop it first.
        self.harness.finish();
        self.sup.stopProcess() catch |err| std.log.err("teardown stop: {any}", .{err});
        self.sup.deinit();
        self.built.deinit();
        self.tmp.cleanup();
    }
};

fn startAgentRun(
    run: *AgentRun,
    comptime n: usize,
    specs: []const InstanceSpec,
    event_count: u64,
    source: mrs.ModelRequestSource,
) !void {
    // 0: tkcase seeds its case-id generator from its tick counter.
    try startAgentRunSeeded(run, n, specs, event_count, source, 0);
}

/// `startAgentRun` with a fixed tkcase case-id seed, so the run's case id (and
/// with it the audit chain) repeats across runs of the same inputs.
fn startAgentRunSeeded(
    run: *AgentRun,
    comptime n: usize,
    specs: []const InstanceSpec,
    event_count: u64,
    source: mrs.ModelRequestSource,
    case_rng_seed: u64,
) !void {
    try startAgentRunFeed(run, n, specs, event_count, source, case_rng_seed, .{ .agent_requests = source });
}

/// `startAgentRunSeeded` fed an explicit event list (`TieredStream`): every
/// event counts toward the run, dispatched or not.
fn startAgentRunEvents(
    run: *AgentRun,
    comptime n: usize,
    specs: []const InstanceSpec,
    events: []const ingest.TkEvent,
    source: mrs.ModelRequestSource,
    case_rng_seed: u64,
) !void {
    try startAgentRunFeed(run, n, specs, events.len, source, case_rng_seed, .{ .events = events });
}

fn startAgentRunFeed(
    run: *AgentRun,
    comptime n: usize,
    specs: []const InstanceSpec,
    event_count: u64,
    source: mrs.ModelRequestSource,
    case_rng_seed: u64,
    feed: ingest.Feed,
) !void {
    try startAgentProcess(run, n, specs, event_count, source, case_rng_seed);
    errdefer run.built.deinit();
    try run.harness.start(std.testing.allocator, &run.sup, feed, event_count);
}

/// Starts the agent topology for a run of `event_count` events without feeding
/// any, so a test can act on a tile before the first event arrives.
fn startAgentProcess(
    run: *AgentRun,
    comptime n: usize,
    specs: []const InstanceSpec,
    event_count: u64,
    source: mrs.ModelRequestSource,
    case_rng_seed: u64,
) !void {
    std.debug.assert(specs.len == n);
    run.harness = .{};
    run.tmp = util.tmpDir();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try run.tmp.dir.realPath(std.testing.io, &path_buf)];

    run.built = try Built.init(std.testing.allocator, specs, source.shape);
    errdefer run.built.deinit();
    run.n_models = n;
    run.sup = try Supervisor.initForTest(std.testing.allocator, topologies.agentProcess(n));
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    try run.sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = util.nextMetricPort(),
        .model_configs = run.built.configs,
        // tkdisp needs its dispatch template even when only agent requests arrive.
        .dispatch_template = source,
        .agent_prompts = run.built.prompts,
        .agent_tier = agentTierOf(specs),
        .case_rng_seed = case_rng_seed,
    });
}

/// Polls until every accepted request has its terminal result committed at
/// tkdisp and its agent record committed at tkaudt, and the case's completion
/// record (the chain's last) is committed.
fn waitForRun(sup: *Supervisor, event_count: u64) void {
    const agent = tileScratch(sup, "tkagnt", 0) catch return;
    const audit = tileScratch(sup, "tkaudt", 0) catch return;
    const disp = tileScratch(sup, "tkdisp", 0) catch return;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (c_abi.tkdisp.resultCount(disp) >= event_count and
            c_abi.tkaudit.agentCommitted(audit) >= event_count and
            c_abi.tkaudit.caseClosed(audit) and
            c_abi.tkagnt.terminalDone(agent) >= event_count) return;
        util.process.sleepNanos(poll_ns);
    }
}

/// The full investment workflow: the harness publishes agent requests on
/// tkings's input, and tkdisp schedules each allowed request after tkpoly.
fn startWorkflowRun(
    run: *AgentRun,
    specs: []const InstanceSpec,
    event_count: u64,
    template: mrs.ModelRequestSource,
) !void {
    // 0 derives the supervisor's default stale threshold; an unseeded case id.
    try startWorkflowRunStale(run, specs, event_count, template, 0, 0);
}

/// `startWorkflowRun` with an explicit heartbeat stale threshold and tkcase
/// case-id seed (0: from the tile's tick counter).
fn startWorkflowRunStale(
    run: *AgentRun,
    specs: []const InstanceSpec,
    event_count: u64,
    template: mrs.ModelRequestSource,
    stale_after_ns: u64,
    case_rng_seed: u64,
) !void {
    run.harness = .{};
    run.tmp = util.tmpDir();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const run_dir = path_buf[0..try run.tmp.dir.realPath(std.testing.io, &path_buf)];

    run.built = try Built.init(std.testing.allocator, specs, template.shape);
    errdefer run.built.deinit();
    run.n_models = specs.len;
    // `init`, not `initForTest`: the registry must accept the whole topology.
    run.sup = try Supervisor.init(std.testing.allocator, topologies.investmentWorkflow());
    run.metric_port = util.nextMetricPort();
    var ws_buf: [16]u8 = undefined;
    const workspace_name = util.nextWorkspaceName(&ws_buf);
    try run.sup.startProcess(std.testing.io, .{
        .run_dir = run_dir,
        .manifest = rt.manifest.testing,
        .event_count = event_count,
        .heartbeat_stale_after_ns = stale_after_ns,
        .tile_exe_path = "build/zig-out/bin/tickoni-supervisor",
        .workspace_name = workspace_name,
        .metric_port = run.metric_port,
        .dispatch_template = template,
        .agent_prompts = run.built.prompts,
        .agent_tier = agentTierOf(specs),
        .terminal_session = .{ .actor_id = 42, .role = .trading_ops_reviewer, .workflow = .trading_control },
        .model_configs = run.built.configs,
        .case_rng_seed = case_rng_seed,
    });
    if (event_count > 0) try run.harness.start(std.testing.allocator, &run.sup, .{ .agent_requests = template }, event_count);
}

/// Polls until every event has its terminal result at tkdisp and every record
/// (the case's creation record, one policy decision, one model call and one
/// proposal per event, the case's completion record, and tkrepl's replay
/// result) is committed.
fn waitForWorkflow(sup: *Supervisor, event_count: u64) void {
    const audit = tileScratch(sup, "tkaudt", 0) catch return;
    const disp = tileScratch(sup, "tkdisp", 0) catch return;
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        if (c_abi.tkdisp.resultCount(disp) >= event_count and
            c_abi.tkaudit.caseClosed(audit) and
            c_abi.tkaudit.replayCommitted(audit) and
            c_abi.tkaudit.recordCount(audit) >= 3 * event_count + 3) return;
        util.process.sleepNanos(poll_ns);
    }
}

fn expectNoCrash(sup: *Supervisor) !void {
    for (sup.monitor()) |h| try std.testing.expect(h.state != .crashed);
}

// ---------------------------------------------------------------------------
// What each request should produce.
// ---------------------------------------------------------------------------

const ModelRecord = enum { none, call, denial };

const Expect = struct {
    outcome: Outcome,
    model_record: ModelRecord,
    /// ModelDecision of the result when a model answered, else 0.
    decision: u8,
    /// Tier ordinal that answered, or `tier_none`.
    source_tier: u8,
    kind: mrs.RequestKind,
    offset: u64,
};

fn configured(specs: []const InstanceSpec, tier: u8) bool {
    for (specs) |s| if (@backingInt(s.tier) == tier) return true;
    return false;
}

fn expectedFor(source: mrs.ModelRequestSource, specs: []const InstanceSpec, offset: u64) Expect {
    const kind = source.kindAt(offset);
    const tier = servingTier(source, specs, offset);
    if (!configured(specs, tier)) {
        return .{ .outcome = .deny_absent_tier, .model_record = .none, .decision = 0, .source_tier = c_abi.tkagnt.tier_none, .kind = kind, .offset = offset };
    }
    // ModelDecision tags: 1 allow_replay, 2 missing scope, 3 model not allowed,
    // 6 output limit, 8 live provider disabled, 9 replay substitution missing.
    const decision: u8 = switch (kind) {
        .valid_replay => decision_allow_replay,
        // Only an embedding tier serves widths; on any other tier the kind is a no-op.
        .bad_embedding_dimension => if (mrs.classOf(tier) == .embedding) 10 else decision_allow_replay,
        .missing_budget => 2,
        .model_not_allowed => 3,
        .unknown_substitution => 9,
        .live_request => 8,
        .over_output_limit => 6,
    };
    const ok = decision == decision_allow_replay;
    return .{
        .outcome = if (ok) .ok else .model_denied,
        .model_record = if (ok) .call else .denial,
        .decision = decision,
        .source_tier = tier,
        .kind = kind,
        .offset = offset,
    };
}

/// Hash of the captured response for fixture `i` of `class`.
fn responseHashOf(alloc: std.mem.Allocator, class: mrs.TierClass, shape: mrs.Shape, i: u64) !struct { hash: u64, len: usize } {
    const buf = try alloc.alloc(u8, mrs.scratchBytes(shape));
    defer alloc.free(buf);
    const n = mrs.fillResponse(buf, class, i, shape);
    return .{ .hash = c_abi.multipart.messageHash(buf[0..n]), .len = n };
}

fn promptHashOf(alloc: std.mem.Allocator, shape: mrs.Shape, i: u64) !u64 {
    const buf = try alloc.alloc(u8, shape.prompt_bytes);
    defer alloc.free(buf);
    mrs.fillPrompt(buf, i);
    return c_abi.multipart.messageHash(buf);
}

/// Asserts, for every offset, the terminal result and the committed audit
/// sequence, and that the chain is intact. Returns the number of runs that
/// completed OK.
fn expectRun(
    sup: *Supervisor,
    source: mrs.ModelRequestSource,
    specs: []const InstanceSpec,
    event_count: u64,
) !u64 {
    const alloc = std.testing.allocator;
    const agent = try tileScratch(sup, "tkagnt", 0);
    const audit = try tileScratch(sup, "tkaudt", 0);
    const disp = try tileScratch(sup, "tkdisp", 0);
    const shape = source.shape;

    // One terminal result per accepted request, and nothing else.
    try std.testing.expectEqual(event_count, c_abi.tkagnt.admitted(agent));
    try std.testing.expectEqual(event_count, c_abi.tkagnt.terminalDone(agent));
    try std.testing.expectEqual(event_count, c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(event_count, c_abi.tkaudit.agentCommitted(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.rejectedCount(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.heldModelCount(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.heldAgentCount(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.mismatched(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.transportDropped(agent));

    var ok_runs: u64 = 0;
    // The case: one per run, opened by the first event and closed by the last.
    const case_id = try expectCase(sup, event_count);
    try expectCaseRecord(audit, 0, record_case_creation, case_id, 0);
    var rec: usize = 1; // next committed audit record
    var offset: u64 = 0;
    while (offset < event_count) : (offset += 1) {
        const want = expectedFor(source, specs, offset);
        const seq = offset + 1;
        const envelope_id = try ingest.agentEnvelopeId(source, offset, case_id);
        try std.testing.expect(envelope_id != 0);
        const fixture = mrs.fixtureIndexAt(offset, shape);
        const class = mrs.classOf(servingTier(source, specs, offset));

        // Terminal result: admission order, exact identity and outcome.
        const r = c_abi.tkdisp.result(disp, @intCast(offset));
        try std.testing.expectEqual(c_abi.tkagnt.wire_version, r.version);
        try std.testing.expectEqual(seq, r.agent_seq);
        try std.testing.expectEqual(mrs.runIdAt(offset), r.run_id);
        try std.testing.expectEqual(@backingInt(want.outcome), r.outcome);
        try std.testing.expectEqual(want.source_tier, r.source_tier);
        if (want.outcome == .ok) {
            ok_runs += 1;
            const expect_resp = try responseHashOf(alloc, class, shape, fixture);
            try std.testing.expectEqual(expect_resp.hash, r.response_hash);
            try std.testing.expectEqual(expect_resp.hash, r.proposal_hash);
            try std.testing.expectEqual(@as(u32, @intCast(expect_resp.len)), r.response_len);
            try std.testing.expectEqual(try promptHashOf(alloc, shape, fixture), r.prompt_hash);
            try std.testing.expectEqual(decision_allow_replay, r.model_decision);
            try std.testing.expectEqualStrings(mrs.model_id, std.mem.sliceTo(&r.model_id, 0));
        } else {
            try std.testing.expectEqual(@as(u64, 0), r.proposal_hash);
            try std.testing.expectEqual(@as(u32, 0), r.response_len);
        }

        // Committed audit sequence, in event order: this event's policy decision
        // (tkpoly allows every well-framed agent request, decision O1), then the
        // model record (if any) and the agent record of its run -- whatever order
        // the models answered in. Every record carries the event's trace id.
        try std.testing.expectEqual(record_policy_decision, c_abi.tkaudit.recordType(audit, rec));
        try std.testing.expectEqual(offset, c_abi.tkaudit.recordSourceOffset(audit, rec));
        try std.testing.expectEqual(@as(u8, 0), c_abi.tkaudit.recordOutcome(audit, rec));
        try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(offset))), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, rec)));
        try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, rec));
        var by: [6]u8 = undefined;
        c_abi.tkaudit.recordDecidedBy(audit, rec, &by);
        try std.testing.expectEqualStrings("tkpoly", &by);
        try std.testing.expectEqual(envelope_id, c_abi.tkaudit.recordCapabilityEnvelope(audit, rec));
        rec += 1;
        if (want.model_record != .none) {
            try expectRecordHeader(audit, rec, "tkmodl", seq);
            try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(offset))), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, rec)));
            try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, rec));
            try std.testing.expectEqual(envelope_id, c_abi.tkaudit.recordCapabilityEnvelope(audit, rec));
            switch (want.model_record) {
                .call => {
                    try std.testing.expectEqual(record_model_call, c_abi.tkaudit.recordType(audit, rec));
                    try std.testing.expectEqual(try promptHashOf(alloc, shape, fixture), c_abi.tkaudit.recordModelPromptHash(audit, rec));
                    const expect_resp = try responseHashOf(alloc, class, shape, fixture);
                    try std.testing.expectEqual(expect_resp.hash, c_abi.tkaudit.recordModelResponseHash(audit, rec));
                    try std.testing.expectEqual(mrs.fixtureKey(fixture), c_abi.tkaudit.recordModelReplaySubstitutionId(audit, rec));
                    var model_id: [32]u8 = undefined;
                    c_abi.tkaudit.recordModelId(audit, rec, &model_id);
                    try std.testing.expectEqualStrings(mrs.model_id, std.mem.sliceTo(&model_id, 0));
                },
                .denial => {
                    try std.testing.expectEqual(record_denial, c_abi.tkaudit.recordType(audit, rec));
                    try std.testing.expectEqual(@as(u32, want.decision), c_abi.tkaudit.recordDenialReasonCode(audit, rec));
                },
                .none => unreachable,
            }
            rec += 1;
        }
        try expectRecordHeader(audit, rec, "tkagnt", seq);
        try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(offset))), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, rec)));
        try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, rec));
        try std.testing.expectEqual(envelope_id, c_abi.tkaudit.recordCapabilityEnvelope(audit, rec));
        try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(offset))), c_abi.trace_id.toInt(r.trace_id));
        if (want.outcome == .ok) {
            try std.testing.expectEqual(record_proposal, c_abi.tkaudit.recordType(audit, rec));
            try std.testing.expectEqual(r.proposal_hash, c_abi.tkaudit.recordProposalHash(audit, rec));
            var kind: [32]u8 = undefined;
            c_abi.tkaudit.recordProposalType(audit, rec, &kind);
            try std.testing.expectEqualStrings("agent_result", std.mem.sliceTo(&kind, 0));
        } else {
            try std.testing.expectEqual(record_denial, c_abi.tkaudit.recordType(audit, rec));
            try std.testing.expectEqual(@as(u32, @backingInt(want.outcome)), c_abi.tkaudit.recordDenialReasonCode(audit, rec));
        }
        rec += 1;
    }
    try expectCaseRecord(audit, rec, record_case_completion, case_id, event_count - 1);
    rec += 1;
    try std.testing.expectEqual(@as(usize, rec), c_abi.tkaudit.recordCount(audit));

    // The hash chain is contiguous from the zero seed.
    var i: usize = 0;
    while (i < rec) : (i += 1) {
        try std.testing.expectEqual(@as(u64, i), c_abi.tkaudit.recordSeq(audit, i));
        try std.testing.expectEqual(
            if (i == 0) @as(u64, 0) else c_abi.tkaudit.recordHash(audit, i - 1),
            c_abi.tkaudit.recordPrevHash(audit, i),
        );
        try std.testing.expect(c_abi.tkaudit.recordHash(audit, i) != 0);
    }
    return ok_runs;
}

/// tkcase's own view of the run's one case: open on the first event, closed on
/// the last, every event attached (stamped and in the capsule, in arrival order)
/// and forwarded to tkpoly. Returns the case id.
fn expectCase(sup: *Supervisor, event_count: u64) !u64 {
    const case = try tileScratch(sup, "tkcase", 0);
    const scope = c_abi.tkcase.scope(case);
    try std.testing.expect(scope.case_id != 0);
    try std.testing.expectEqual(@backingInt(c_abi.tkcase.State.completed), scope.state);
    try std.testing.expectEqual(event_count, scope.event_count);
    try std.testing.expectEqual(@as(u64, 0), scope.first_source_offset);
    try std.testing.expectEqual(event_count - 1, scope.last_source_offset);
    try std.testing.expectEqual(event_count, c_abi.tkcase.consumed(case));
    try std.testing.expectEqual(event_count, c_abi.tkcase.forwarded(case));
    try std.testing.expectEqual(@as(u64, 2), c_abi.tkcase.caseAuditEmitted(case));
    try std.testing.expectEqual(event_count, c_abi.tkcase.capsuleCount(case));
    var i: usize = 0;
    while (i < event_count) : (i += 1) {
        const ev = c_abi.tkcase.capsuleEvent(case, i);
        try std.testing.expectEqual(@as(u64, i), ev.source_offset);
        try std.testing.expectEqual(scope.case_id, ev.case_id);
        try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(i))), c_abi.trace_id.toInt(ev.trace_id));
    }
    // CNC slot 0 carries the forwarded count (tile_registry.zig).
    try std.testing.expectEqual(event_count, sup.snapshotProcessMetrics().forwarded);
    return scope.case_id;
}

/// tkrepl's replay of the run's case capsule: it folded every event tkcase
/// streamed it to the capsule hash tkcase recorded, found no divergence, and
/// reported it on its CNC slots. The record tkaudt committed for it is checked
/// by `expectReplayRecord`.
fn expectReplay(sup: *Supervisor, event_count: u64) !void {
    const repl = try tileScratch(sup, "tkrepl", 0);
    const case = try tileScratch(sup, "tkcase", 0);
    try std.testing.expect(c_abi.tkrepl.replayChecked(repl));
    try std.testing.expect(c_abi.tkrepl.replayMatch(repl));
    try std.testing.expectEqual(event_count, c_abi.tkrepl.observedCount(repl));
    try std.testing.expectEqual(c_abi.tkcase.capsuleHash(case), c_abi.tkrepl.observedHash(repl));
    try std.testing.expect(c_abi.tkrepl.observedHash(repl) != 0);
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkrepl.rejected(repl));
    const v = c_abi.tkrepl.verdict(repl);
    try std.testing.expectEqual(@as(u64, 0), v.divergences);
    try std.testing.expectEqual(@as(u64, 0), v.first_divergent_seq);
    // CNC slots 0/1 (tile_registry.zig), which tkdiag reads too.
    const m = sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 1), m.replay_checked);
    try std.testing.expectEqual(@as(u64, 1), m.replay_match);
}

/// The replay result record: produced by tkrepl for the run's case, at the
/// capsule's last event (whose trace it carries), capsule_id = tkcase's capsule
/// hash, no divergence.
fn expectReplayRecord(sup: *Supervisor, audit: ?*anyopaque, idx: usize, case_id: u64, offset: u64) !void {
    try std.testing.expectEqual(record_replay_result, c_abi.tkaudit.recordType(audit, idx));
    try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, idx));
    try std.testing.expectEqual(offset, c_abi.tkaudit.recordSourceOffset(audit, idx));
    // A replay result records no capability decision.
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordCapabilityEnvelope(audit, idx));
    try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(offset))), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, idx)));
    var producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(audit, idx, &producer);
    try std.testing.expectEqualStrings("tkrepl", &producer);
    var ev: c_abi.tkaudit.CAuditEvent = undefined;
    c_abi.tkaudit.recordCopy(audit, idx, &ev);
    try std.testing.expectEqual(c_abi.tkcase.capsuleHash(try tileScratch(sup, "tkcase", 0)), ev.unnamed_0.replay_result.capsule_id);
    try std.testing.expectEqual(@as(u64, 0), ev.unnamed_0.replay_result.divergences);
    try std.testing.expectEqual(@as(u64, 0), ev.unnamed_0.replay_result.first_divergent_seq);
}

/// A case lifecycle record: produced by tkcase, for the run's case, triggered by
/// the event at `offset` (whose trace it carries), payload basket_id = case id.
fn expectCaseRecord(audit: ?*anyopaque, idx: usize, record_type: u32, case_id: u64, offset: u64) !void {
    try std.testing.expectEqual(record_type, c_abi.tkaudit.recordType(audit, idx));
    try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, idx));
    // A case record records no capability decision.
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.recordCapabilityEnvelope(audit, idx));
    try std.testing.expectEqual(offset, c_abi.tkaudit.recordSourceOffset(audit, idx));
    try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(offset))), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, idx)));
    var producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(audit, idx, &producer);
    try std.testing.expectEqualStrings("tkcase", &producer);
    var ev: c_abi.tkaudit.CAuditEvent = undefined;
    c_abi.tkaudit.recordCopy(audit, idx, &ev);
    try std.testing.expectEqual(case_id, ev.unnamed_0.case_creation.basket_id);
    try std.testing.expectEqual(@as(u8, 0), ev.unnamed_0.case_creation.instrument_count);
    try std.testing.expectEqual(@as(u8, 0), ev.unnamed_0.case_creation.rejected_count);
    try std.testing.expectEqual(@as(i64, 0), ev.unnamed_0.case_creation.total_allocated_cents);
}

fn expectRecordHeader(audit: ?*anyopaque, idx: usize, producer_name: []const u8, seq: u64) !void {
    try std.testing.expectEqual(seq, c_abi.tkaudit.recordSourceOffset(audit, idx));
    var producer: [6]u8 = undefined;
    c_abi.tkaudit.recordDecidedBy(audit, idx, &producer);
    try std.testing.expectEqualStrings(producer_name, &producer);
    try std.testing.expect(c_abi.tkaudit.recordCapabilityEnvelope(audit, idx) != 0);
}

/// Every committed record is copied out whole and re-hashed by the independent
/// Zig codec: the chain only means something if the two agree byte for byte.
fn zigHashOfCommittedRecord(ev: c_abi.tkaudit.CAuditEvent) !u64 {
    const payload: audit_zig.AuditEvent.Payload = switch (ev.record_type) {
        record_policy_decision => .{ .policy_decision = ev.unnamed_0.policy_decision },
        record_model_call => .{ .model_call = .{
            .model_id = ev.unnamed_0.model_call.model_id,
            .prompt_hash = ev.unnamed_0.model_call.prompt_hash,
            .response_hash = ev.unnamed_0.model_call.response_hash,
            .token_estimate = ev.unnamed_0.model_call.token_estimate,
            .retry_count = ev.unnamed_0.model_call.retry_count,
            .actor_role = ev.unnamed_0.model_call.actor_role,
            .workflow = ev.unnamed_0.model_call.workflow,
            .policy_decision_id = ev.unnamed_0.model_call.policy_decision_id,
            .replay_substitution_id = ev.unnamed_0.model_call.replay_substitution_id,
        } },
        record_proposal => .{ .proposal = .{
            .proposal_type = ev.unnamed_0.proposal.proposal_type,
            .proposal_hash = ev.unnamed_0.proposal.proposal_hash,
            .approval_state = ev.unnamed_0.proposal.approval_state,
        } },
        record_denial => .{ .denial = .{
            .action_class = ev.unnamed_0.denial.action_class,
            .reason_code = ev.unnamed_0.denial.reason_code,
            .failed_scope_dim = ev.unnamed_0.denial.failed_scope_dim,
            .catalog_schema_version = ev.unnamed_0.denial.catalog_schema_version,
            .taxonomy_id = ev.unnamed_0.denial.taxonomy_id,
            .taxonomy_version = ev.unnamed_0.denial.taxonomy_version,
            .classification_code = ev.unnamed_0.denial.classification_code,
        } },
        record_case_creation => .{ .case_creation = caseZigPayload(ev) },
        record_case_completion => .{ .case_completion = caseZigPayload(ev) },
        record_replay_result => .{ .replay_result = .{
            .capsule_id = ev.unnamed_0.replay_result.capsule_id,
            .divergences = ev.unnamed_0.replay_result.divergences,
            .first_divergent_seq = ev.unnamed_0.replay_result.first_divergent_seq,
        } },
        record_agent_tier_change => .{ .agent_tier_change = .{
            .previous_tier = ev.unnamed_0.agent_tier_change.previous_tier,
            .tier = ev.unnamed_0.agent_tier_change.tier,
        } },
        else => return error.UnexpectedRecordType,
    };
    return audit_zig.computeRecordHash(.{ .header = ev.header, .payload = payload });
}

fn caseZigPayload(ev: c_abi.tkaudit.CAuditEvent) audit_zig.CaseCreationPayload {
    return .{
        .basket_id = ev.unnamed_0.case_creation.basket_id,
        .instrument_count = ev.unnamed_0.case_creation.instrument_count,
        .rejected_count = ev.unnamed_0.case_creation.rejected_count,
        .total_allocated_cents = ev.unnamed_0.case_creation.total_allocated_cents,
    };
}

/// Re-hashes every committed record with the Zig codec and compares. Returns
/// which record types the comparison covered, so a caller can assert that it
/// exercised the types its run is meant to produce.
const HashCoverage = struct { policy_decision: bool = false, model_call: bool = false, proposal: bool = false, denial: bool = false, case_creation: bool = false, case_completion: bool = false, replay_result: bool = false, agent_tier_change: bool = false };

fn expectZigHashParity(sup: *Supervisor) !HashCoverage {
    const audit = try tileScratch(sup, "tkaudt", 0);
    const count = c_abi.tkaudit.recordCount(audit);
    var saw = HashCoverage{};
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var ev: c_abi.tkaudit.CAuditEvent = undefined;
        c_abi.tkaudit.recordCopy(audit, i, &ev);
        try std.testing.expectEqual(c_abi.tkaudit.recordHash(audit, i), try zigHashOfCommittedRecord(ev));
        switch (ev.record_type) {
            record_policy_decision => saw.policy_decision = true,
            record_model_call => saw.model_call = true,
            record_proposal => saw.proposal = true,
            record_denial => saw.denial = true,
            record_case_creation => saw.case_creation = true,
            record_case_completion => saw.case_completion = true,
            record_replay_result => saw.replay_result = true,
            record_agent_tier_change => saw.agent_tier_change = true,
            else => {},
        }
    }
    return saw;
}

/// The committed-audit watermark: tkaudt's last committed admission ordinal.
fn watermark(sup: *Supervisor) !u64 {
    const topo = sup.getTopo() orelse return error.NoProcessState;
    const obj = c_abi.topob.topoAuditWatermarkObj(topo);
    if (obj == c_abi.topob.not_found) return error.NoWatermark;
    const fseq = c_abi.fseq.fseqJoin(c_abi.topob.topoObjLaddr(topo, obj)) orelse return error.NoWatermark;
    return c_abi.fseq.fseqQuery(fseq);
}

fn singleSource(kind: mrs.RequestKind, tier: Tier, shape: mrs.Shape) mrs.ModelRequestSource {
    var s = mrs.ModelRequestSource{ .shape = shape };
    s.pattern[0] = kind;
    s.tiers[0] = @backingInt(tier);
    return s;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "tkagnt_tile: requests to one model complete with attributed, audited terminal results" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const event_count: u64 = 8;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const source = singleSource(.valid_replay, .low, .{});
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    const ok = try expectRun(&run.sup, source, &specs, event_count);
    try std.testing.expectEqual(event_count, ok);
    const covered = try expectZigHashParity(&run.sup);
    try std.testing.expect(covered.model_call and covered.proposal and !covered.denial);

    // The watermark reached the last admission ordinal, and the counters agree.
    try std.testing.expectEqual(event_count, try watermark(&run.sup));
    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(event_count, c_abi.tkagnt.dispatched(agent));
    try std.testing.expectEqual(event_count, c_abi.tkagnt.results(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.denied(agent));
    const m = run.sup.snapshotProcessMetrics();
    try std.testing.expectEqual(event_count, m.produced);
    try std.testing.expectEqual(event_count, m.agent_dispatched);
    // `allowed` sums tkpoly's (every request passes the spine) and tkmodl's.
    try std.testing.expectEqual(2 * event_count, m.allowed);
}

test "tkagnt_tile: every model denial is audited, answered once, and carries its reason" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const pattern = [_]mrs.RequestKind{
        .valid_replay,
        .missing_budget,
        .model_not_allowed,
        .unknown_substitution,
        .live_request,
        .over_output_limit,
    };
    const event_count: u64 = 12; // two full cycles
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    var source = mrs.ModelRequestSource{ .pattern_len = pattern.len };
    for (pattern, 0..) |kind, i| source.pattern[i] = kind;
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    const ok = try expectRun(&run.sup, source, &specs, event_count);
    try std.testing.expectEqual(@as(u64, 2), ok);
    // The parity check covered every record type the run commits.
    const covered = try expectZigHashParity(&run.sup);
    try std.testing.expect(covered.policy_decision and covered.model_call and covered.proposal and covered.denial);
    try std.testing.expect(covered.case_creation and covered.case_completion);

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(@as(u64, 10), c_abi.tkagnt.denied(agent));
    const m = run.sup.snapshotProcessMetrics();
    // `allowed` sums tkpoly's (all 12 requests pass the spine) and tkmodl's (2).
    try std.testing.expectEqual(@as(u64, 12 + 2), m.allowed);
    try std.testing.expectEqual(@as(u64, 10), m.denied);

    // A missing-scope denial names the missing field in tkmodl's own record.
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    // Run 2 (index 1) is missing_budget: committed records are
    // [case creation, policy, model call, proposal, policy, model denial,
    // agent denial, ...].
    var dim: [32]u8 = undefined;
    c_abi.tkaudit.recordDenialFailedScopeDim(audit, 5, &dim);
    try std.testing.expectEqualStrings("budget_id", std.mem.sliceTo(&dim, 0));
}

test "tkagnt_tile: a classifier result is interpreted and its confidence reported as it is" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const event_count: u64 = 6; // fixtures cycle low/medium/high confidence
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .classifier_fast }};
    const source = singleSource(.valid_replay, .classifier_fast, .{});
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);
    _ = try expectRun(&run.sup, source, &specs, event_count);

    // No cascade: low confidence is a normal result, never a second dispatch.
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(event_count, c_abi.tkagnt.dispatched(agent));
    const levels = [_]c_abi.tkagnt.Confidence{ .low, .medium, .high };
    var i: usize = 0;
    while (i < event_count) : (i += 1) {
        const r = c_abi.tkdisp.result(disp, i);
        try std.testing.expectEqual(@backingInt(Outcome.ok), r.outcome);
        try std.testing.expectEqual(@backingInt(levels[i % 3]), r.confidence);
        try std.testing.expectEqual(@as(u8, @backingInt(Tier.medium)), r.recommended_tier);
        try std.testing.expectEqual(@as(u8, @backingInt(Tier.classifier_fast)), r.source_tier);
    }
}

test "tkagnt_tile: an embedding request returns its vector and is counted" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const event_count: u64 = 4;
    // tkagnt needs a chat tier to start at; the `low` instance stays idle.
    const specs = [_]InstanceSpec{ .{ .kind_id = 0, .tier = .embedding }, .{ .kind_id = 1, .tier = .low } };
    const source = singleSource(.valid_replay, .embedding, .{ .response_bytes = 4096 });
    var run: AgentRun = undefined;
    try startAgentRun(&run, 2, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);
    _ = try expectRun(&run.sup, source, &specs, event_count);

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(event_count, c_abi.tkagnt.embeddings(agent));
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    try std.testing.expectEqual(@as(u32, 4096), c_abi.tkdisp.result(disp, 0).response_len);
}

test "tkagnt_tile: every chat request is served at the agent's tier, whatever tier it names" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // Three configured instances: kind 0 classifier_fast, 1 embedding, 2 max.
    // The stream names those and `high`, which is not configured. tkagnt starts
    // at classifier_fast and nothing changes it: the chat requests naming
    // classifier_fast, max or high all go to classifier_fast, and the embedding
    // requests to the embedding tier.
    const specs = [_]InstanceSpec{
        .{ .kind_id = 0, .tier = .classifier_fast },
        .{ .kind_id = 1, .tier = .embedding },
        .{ .kind_id = 2, .tier = .max },
    };
    var source = mrs.ModelRequestSource{ .pattern_len = 4 };
    source.tiers[0] = @backingInt(Tier.classifier_fast);
    source.tiers[1] = @backingInt(Tier.embedding);
    source.tiers[2] = @backingInt(Tier.max);
    source.tiers[3] = @backingInt(Tier.high); // absent
    const event_count: u64 = 16;
    var run: AgentRun = undefined;
    try startAgentRun(&run, 3, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    const ok = try expectRun(&run.sup, source, &specs, event_count);
    try std.testing.expectEqual(event_count, ok);
    _ = try expectZigHashParity(&run.sup);

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(event_count, c_abi.tkagnt.dispatched(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.denied(agent));
    try std.testing.expectEqual(@as(u8, @backingInt(Tier.classifier_fast)), c_abi.tkagnt.currentTier(agent));
    // classifier_fast served every chat request, embedding the embedding ones,
    // and max (named by a quarter of the requests) none.
    const processed = [_]u64{ 12, 4, 0 };
    for (processed, 0..) |want, k| {
        const model = try tileScratch(&run.sup, "tkmodl", k);
        try std.testing.expectEqual(want, c_abi.tkmodl.ctxProcessed(model));
    }
}

/// An explicit event stream that walks tkagnt through the tiers its requests
/// name: before each chat request whose named tier is not tkagnt's current one,
/// an allowed (policy_admin) agent tier update to it. tkings numbers the events
/// in this order, so an event's run id is its position plus one; each event's
/// trace id is its position's.
const TieredStream = struct {
    arena: std.heap.ArenaAllocator,
    events: []ingest.TkEvent,
    /// The tier that serves each event's run, by position.
    serving: []u8,
    is_update: []bool,
    updates: u64,

    fn init(backing: std.mem.Allocator, source: mrs.ModelRequestSource, specs: []const InstanceSpec, requests: u64) !TieredStream {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const cap: usize = @intCast(2 * requests);
        const events = try a.alloc(ingest.TkEvent, cap);
        const serving = try a.alloc(u8, cap);
        const is_update = try a.alloc(bool, cap);
        const scratch = try a.alloc(u8, source.shape.prompt_bytes);
        var n: usize = 0;
        var current: u8 = @backingInt(agentTierOf(specs));
        var updates: u64 = 0;
        var offset: u64 = 0;
        while (offset < requests) : (offset += 1) {
            const named = source.tierAt(offset);
            const embedding = mrs.classOf(named) == .embedding;
            if (!embedding and named != current) {
                events[n] = ingest.agentTierUpdateEvent(.{ .tier = named, .idempotency_key = ingest.tier_update_key_base + updates }, n);
                serving[n] = named;
                is_update[n] = true;
                current = named;
                updates += 1;
                n += 1;
            }
            events[n] = ingest.agentRequestEvent(source, offset, scratch);
            events[n].trace_id = c_abi.trace_id.fromInt(ingest.traceIdAt(n));
            serving[n] = if (embedding) named else current;
            is_update[n] = false;
            n += 1;
        }
        return .{ .arena = arena, .events = events[0..n], .serving = serving[0..n], .is_update = is_update[0..n], .updates = updates };
    }

    fn deinit(self: *TieredStream) void {
        self.arena.deinit();
    }
};

/// Asserts a `TieredStream` run: every event dispatched and answered once, in
/// event order, each request by the tier the stream walked tkagnt to and each
/// update applied; one agent_tier_change record per update; the chain intact
/// and re-derived by the Zig codec. Returns the chain head.
fn expectTieredRun(sup: *Supervisor, stream: *const TieredStream) !u64 {
    const total: u64 = stream.events.len;
    const agent = try tileScratch(sup, "tkagnt", 0);
    const audit = try tileScratch(sup, "tkaudt", 0);
    const disp = try tileScratch(sup, "tkdisp", 0);
    try std.testing.expectEqual(total, c_abi.tkagnt.admitted(agent));
    try std.testing.expectEqual(total, c_abi.tkagnt.terminalDone(agent));
    try std.testing.expectEqual(total, c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(total, c_abi.tkaudit.agentCommitted(audit));
    try std.testing.expectEqual(total - stream.updates, c_abi.tkagnt.dispatched(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.denied(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.mismatched(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.rejectedCount(audit));
    try std.testing.expectEqual(stream.serving[stream.serving.len - 1], c_abi.tkagnt.currentTier(agent));
    for (stream.serving, stream.is_update, 0..) |tier, update, p| {
        const r = c_abi.tkdisp.result(disp, p);
        try std.testing.expectEqual(@as(u64, p) + 1, r.run_id);
        try std.testing.expectEqual(@backingInt(Outcome.ok), r.outcome);
        try std.testing.expectEqual(tier, r.source_tier);
        if (update) try std.testing.expectEqual(c_abi.tkagnt.request_tier_update, r.request_type);
    }
    var changes: u64 = 0;
    const count = c_abi.tkaudit.recordCount(audit);
    for (0..count) |i| {
        if (c_abi.tkaudit.recordType(audit, i) == record_agent_tier_change) changes += 1;
    }
    try std.testing.expectEqual(stream.updates, changes);
    const covered = try expectZigHashParity(sup);
    try std.testing.expect(covered.agent_tier_change == (stream.updates > 0));
    return c_abi.tkaudit.recordHash(audit, count - 1);
}

test "tkagnt_tile: all eleven tiers run, each reached by an agent tier update, with per-instance attribution" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    var specs: [11]InstanceSpec = undefined;
    for (&specs, 0..) |*s, k| s.* = .{ .kind_id = @intCast(k), .tier = @fromBackingInt(@intCast(k)) };
    var source = mrs.ModelRequestSource{ .pattern_len = 11 };
    for (0..11) |k| source.tiers[k] = @intCast(k);
    const requests: u64 = 33; // three per tier
    var stream = try TieredStream.init(std.testing.allocator, source, &specs, requests);
    defer stream.deinit();
    // Starting at classifier_fast, every chat tier after it needs an update:
    // 9 in the first cycle (the embedding requests need none), 10 in each next.
    try std.testing.expectEqual(@as(u64, 29), stream.updates);
    var run: AgentRun = undefined;
    try startAgentRunEvents(&run, 11, &specs, stream.events, source, 0);
    defer run.deinit();
    waitForRun(&run.sup, stream.events.len);
    try expectNoCrash(&run.sup);

    _ = try expectTieredRun(&run.sup, &stream);
    for (0..11) |k| {
        const model = try tileScratch(&run.sup, "tkmodl", k);
        try std.testing.expectEqual(@as(u64, 3), c_abi.tkmodl.ctxProcessed(model));
        try std.testing.expectEqual(@as(u64, 0), c_abi.tkmodl.ctxDropped(model));
    }
    try std.testing.expectEqual(@as(u64, stream.events.len), try watermark(&run.sup));
}

test "tkagnt_tile: the agent picks the tier: an allowed update switches what follows, a denied or unserved one changes nothing" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // Two instances, low and medium; tkagnt starts at low. Every request names
    // `high`, which no instance serves: the name is ignored.
    const specs = [_]InstanceSpec{ .{ .kind_id = 0, .tier = .low }, .{ .kind_id = 1, .tier = .medium } };
    const source = singleSource(.valid_replay, .high, .{});
    var scratch: [256]u8 = undefined;
    const prompt = scratch[0..source.shape.prompt_bytes];
    const key = ingest.tier_update_key_base;
    const low: u8 = @backingInt(Tier.low);
    const medium: u8 = @backingInt(Tier.medium);
    const high: u8 = @backingInt(Tier.high);
    var events = [_]ingest.TkEvent{
        ingest.agentRequestEvent(source, 0, prompt), // 0: served at low
        ingest.agentTierUpdateEvent(.{ .tier = medium, .idempotency_key = key }, 1), // 1: applied
        ingest.agentRequestEvent(source, 1, prompt), // 2: served at medium
        ingest.agentTierUpdateEvent(.{ .tier = high, .idempotency_key = key + 1 }, 3), // 3: refused by tkagnt: unserved
        ingest.agentRequestEvent(source, 2, prompt), // 4: still medium
        ingest.agentTierUpdateEvent(.{ .tier = low, .actor_role = ingest.ActorRole.trading_ops_reviewer.code(), .idempotency_key = key + 2 }, 5), // 5: denied by tkpoly
        ingest.agentRequestEvent(source, 3, prompt), // 6: still medium
    };
    for (&events, 0..) |*ev, p| ev.trace_id = c_abi.trace_id.fromInt(ingest.traceIdAt(p));
    // What reaches tkdisp, in order: every event but the one tkpoly denied.
    const Want = struct { position: u64, outcome: Outcome, source_tier: u8, update: bool };
    const want = [_]Want{
        .{ .position = 0, .outcome = .ok, .source_tier = low, .update = false },
        .{ .position = 1, .outcome = .ok, .source_tier = medium, .update = true },
        .{ .position = 2, .outcome = .ok, .source_tier = medium, .update = false },
        .{ .position = 3, .outcome = .deny_absent_tier, .source_tier = c_abi.tkagnt.tier_none, .update = true },
        .{ .position = 4, .outcome = .ok, .source_tier = medium, .update = false },
        .{ .position = 6, .outcome = .ok, .source_tier = medium, .update = false },
    };

    var run: AgentRun = undefined;
    try startAgentRunEvents(&run, 2, &specs, &events, source, 0);
    defer run.deinit();
    waitForRun(&run.sup, want.len);
    try expectNoCrash(&run.sup);

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    try std.testing.expectEqual(@as(u64, want.len), c_abi.tkagnt.admitted(agent));
    try std.testing.expectEqual(@as(u64, want.len), c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(medium, c_abi.tkagnt.currentTier(agent));
    for (want, 0..) |w, k| {
        const r = c_abi.tkdisp.result(disp, k);
        try std.testing.expectEqual(w.position + 1, r.run_id);
        try std.testing.expectEqual(@backingInt(w.outcome), r.outcome);
        try std.testing.expectEqual(w.source_tier, r.source_tier);
        try std.testing.expectEqual(w.update, r.request_type == c_abi.tkagnt.request_tier_update);
    }
    // Four model calls: one at low, three at medium; none for the updates.
    try std.testing.expectEqual(@as(u64, 4), c_abi.tkagnt.dispatched(agent));
    try std.testing.expectEqual(@as(u64, 1), c_abi.tkmodl.ctxProcessed(try tileScratch(&run.sup, "tkmodl", 0)));
    try std.testing.expectEqual(@as(u64, 3), c_abi.tkmodl.ctxProcessed(try tileScratch(&run.sup, "tkmodl", 1)));

    // The chain: creation, a decision per event, a model and an agent record per
    // request, one agent record per dispatched update, completion.
    const count = c_abi.tkaudit.recordCount(audit);
    try std.testing.expectEqual(@as(usize, 1 + events.len + 2 * 4 + 2 + 1), count);
    var changes: usize = 0;
    var refusals: usize = 0;
    var role_denials: usize = 0;
    for (0..count) |i| {
        var ev: c_abi.tkaudit.CAuditEvent = undefined;
        c_abi.tkaudit.recordCopy(audit, i, &ev);
        switch (ev.record_type) {
            record_agent_tier_change => {
                changes += 1;
                try std.testing.expectEqual(low, ev.unnamed_0.agent_tier_change.previous_tier);
                try std.testing.expectEqual(medium, ev.unnamed_0.agent_tier_change.tier);
                // It applies tkpoly's decision and records none of its own.
                try std.testing.expectEqual(@as(u64, 0), ev.header.capability_envelope_id);
            },
            record_denial => {
                refusals += 1;
                try std.testing.expectEqualStrings("agent_tier.update", std.mem.sliceTo(&ev.unnamed_0.denial.action_class, 0));
                try std.testing.expectEqualStrings("tier", std.mem.sliceTo(&ev.unnamed_0.denial.failed_scope_dim, 0));
                try std.testing.expectEqual(@as(u32, @backingInt(Outcome.deny_absent_tier)), ev.unnamed_0.denial.reason_code);
            },
            record_policy_decision => {
                const d = ev.unnamed_0.policy_decision;
                if (d.outcome != c_abi.tkaudit.POLICY_DENY) continue;
                role_denials += 1;
                try std.testing.expectEqualStrings("agent_tier.update", std.mem.sliceTo(&d.classification_code, 0));
                try std.testing.expectEqualStrings("actor_role", std.mem.sliceTo(&d.failed_scope_dim, 0));
                try std.testing.expect(ev.header.capability_envelope_id != 0);
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), changes);
    try std.testing.expectEqual(@as(usize, 1), refusals);
    try std.testing.expectEqual(@as(usize, 1), role_denials);
    const covered = try expectZigHashParity(&run.sup);
    try std.testing.expect(covered.agent_tier_change and covered.denial);
}

test "tkagnt_tile: a prompt and a response each above 65535 bytes cross every link intact" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // 100,000 bytes is 13 fragments each way and above the 16-bit fd size.
    const shape = mrs.Shape{ .prompt_bytes = 100_000, .response_bytes = 100_000, .fixtures = 2 };
    try std.testing.expect(shape.prompt_bytes > c_abi.multipart.fd_sz_ceiling);
    const event_count: u64 = 4;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .high }};
    const source = singleSource(.valid_replay, .high, shape);
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    // expectRun checks the response hash and length against the bytes the
    // capture holds, and the prompt hash tkmodl computed from what it received.
    _ = try expectRun(&run.sup, source, &specs, event_count);
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    try std.testing.expectEqual(@as(u32, 100_000), c_abi.tkdisp.result(disp, 0).response_len);
}

test "tkagnt_tile: messages near the 256 KiB ceiling are exact and the audit records carry hashes only" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // The prompt and the response each fill most of the multipart ceiling
    // (33 fragments, more than the link depth of 32).
    const shape = mrs.Shape{ .prompt_bytes = 260_000, .response_bytes = 260_000, .fixtures = 2 };
    const event_count: u64 = 3;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .max }};
    const source = singleSource(.valid_replay, .max, shape);
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);
    _ = try expectRun(&run.sup, source, &specs, event_count);

    // Audit records are fixed-size and body-free: every committed record fits
    // the audit link and none grew with the message.
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    var i: usize = 0;
    while (i < c_abi.tkaudit.recordCount(audit)) : (i += 1) {
        var ev: c_abi.tkaudit.CAuditEvent = undefined;
        c_abi.tkaudit.recordCopy(audit, i, &ev);
        try std.testing.expect(@sizeOf(c_abi.tkaudit.CAuditEvent) < 1024);
    }
    _ = try expectZigHashParity(&run.sup);
}

test "tkagnt_tile: more requests than slots, credits and link depth are back-pressured, never dropped" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // 24 requests of 100,000-byte prompts against 4 request slots and links
    // 32 fragments deep: the source must be held back, not the requests lost.
    const shape = mrs.Shape{ .prompt_bytes = 100_000, .response_bytes = 2_000, .fixtures = 2 };
    const event_count: u64 = 24;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .medium }};
    const source = singleSource(.valid_replay, .medium, shape);
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);
    const ok = try expectRun(&run.sup, source, &specs, event_count);
    try std.testing.expectEqual(event_count, ok);
}

test "tkagnt_tile: link credits and dcache chunks turn over without loss or duplication" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // 96 requests over links 32 fragments deep: three turnovers per link.
    const event_count: u64 = 96;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const source = singleSource(.valid_replay, .low, .{});
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);
    const ok = try expectRun(&run.sup, source, &specs, event_count);
    try std.testing.expectEqual(event_count, ok);
}

test "tkagnt_tile: the same accepted requests and captures commit the same audit chain on every run" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // Replay determinism at the audit layer: two independent runs of the same
    // requests against the same captures commit identical chain heads, even
    // though model processes and arrival times differ between the runs. The
    // case id is generated, so the runs share a fixed tkcase seed: the same
    // seed opens the same case.
    const specs = [_]InstanceSpec{
        .{ .kind_id = 0, .tier = .low },
        .{ .kind_id = 1, .tier = .medium },
        .{ .kind_id = 2, .tier = .high },
    };
    // Agent tier updates walk tkagnt across the three instances, so requests to
    // different models are in flight at once and answer in any order.
    var source = mrs.ModelRequestSource{ .pattern_len = 3 };
    source.tiers[0] = @backingInt(Tier.low);
    source.tiers[1] = @backingInt(Tier.medium);
    source.tiers[2] = @backingInt(Tier.high);
    const requests: u64 = 24;
    var stream = try TieredStream.init(std.testing.allocator, source, &specs, requests);
    defer stream.deinit();

    var heads: [2]u64 = undefined;
    var case_ids: [2]u64 = undefined;
    for (&heads, &case_ids) |*head, *case_id| {
        var run: AgentRun = undefined;
        try startAgentRunEvents(&run, 3, &specs, stream.events, source, fixed_case_rng_seed);
        defer run.deinit();
        waitForRun(&run.sup, stream.events.len);
        try expectNoCrash(&run.sup);
        head.* = try expectTieredRun(&run.sup, &stream);
        for (0..3) |k| try std.testing.expectEqual(@as(u64, 8), c_abi.tkmodl.ctxProcessed(try tileScratch(&run.sup, "tkmodl", k)));
        case_id.* = c_abi.tkcase.scope(try tileScratch(&run.sup, "tkcase", 0)).case_id;
    }
    try std.testing.expect(heads[0] != 0);
    try std.testing.expectEqual(case_ids[0], case_ids[1]);
    try std.testing.expectEqual(heads[0], heads[1]);
}

/// The fixed tkcase case-id seed of the determinism tests.
const fixed_case_rng_seed: u64 = 0x7c45e_5eed;

test "tkagnt_tile: unseeded runs open their case under different generated ids" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // A case id is a generated identifier, not derived from the events: the
    // same requests open a different case on every unseeded run.
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const source = singleSource(.valid_replay, .low, .{});
    const event_count: u64 = 3;
    var case_ids: [2]u64 = undefined;
    for (&case_ids) |*case_id| {
        var run: AgentRun = undefined;
        try startAgentRun(&run, 1, &specs, event_count, source);
        defer run.deinit();
        waitForRun(&run.sup, event_count);
        try expectNoCrash(&run.sup);
        _ = try expectRun(&run.sup, source, &specs, event_count);
        case_id.* = c_abi.tkcase.scope(try tileScratch(&run.sup, "tkcase", 0)).case_id;
    }
    try std.testing.expect(case_ids[0] != case_ids[1]);
}

test "tkagnt_tile: an administrative HALT with nothing in flight stops every tile cleanly" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // event_count = 0 disables the event gates, so the agent waits for work
    // until the supervisor's CNC HALT; it must stop cleanly with nothing owed.
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, 0, singleSource(.valid_replay, .low, .{}));
    defer run.deinit();

    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        run.sup.refreshProcessHealth();
        if (run.sup.monitor()[idx_agent].state == .running) break;
        util.process.sleepNanos(poll_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.running, run.sup.monitor()[idx_agent].state);
    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.admitted(agent));

    run.harness.finish();
    run.sup.stopProcess() catch |err| @panic(@errorName(err));
    for (run.sup.monitor()) |h| try std.testing.expectEqual(rt.tile.TileState.stopped, h.state);
}

test "tkagnt_tile: a HALT mid-run drains every accepted request into one audited terminal result" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // Many large requests, halted while some are in flight. Whatever tkagnt had
    // accepted when it saw the HALT must end in a terminal result (completed, or
    // failed as shutdown) and an audit record; nothing accepted is lost.
    const shape = mrs.Shape{ .prompt_bytes = 100_000, .response_bytes = 2_000, .fixtures = 2 };
    const event_count: u64 = 400;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .medium }};
    const source = singleSource(.valid_replay, .medium, shape);
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    const disp = try tileScratch(&run.sup, "tkdisp", 0);

    // Let some complete, then halt the agent alone (its own CNC) so the other
    // tiles keep running and can still be read after the drain.
    var poll: u32 = 0;
    while (poll < max_polls and c_abi.tkdisp.resultCount(disp) < 5) : (poll += 1) util.process.sleepNanos(poll_ns);
    try std.testing.expect(c_abi.tkdisp.resultCount(disp) >= 5);
    const state = run.sup.process_state orelse return error.NoProcessState;
    c_abi.cnc.signal(state.cncs[idx_agent].?, c_abi.cnc.signal_halt);

    poll = 0;
    while (poll < max_polls) : (poll += 1) {
        run.sup.reapExitedChildrenNoHang();
        if (run.sup.monitor()[idx_agent].state == .stopped) break;
        util.process.sleepNanos(poll_ns);
    }
    try std.testing.expectEqual(rt.tile.TileState.stopped, run.sup.monitor()[idx_agent].state);

    // tkaudt and tkdisp are still up: read what the drain produced.
    const admitted = c_abi.tkagnt.admitted(agent);
    try std.testing.expect(admitted >= 5 and admitted < event_count);
    try std.testing.expectEqual(admitted, c_abi.tkagnt.terminalDone(agent));
    // tkdisp consumes the published results asynchronously: give it time to
    // catch up with what tkagnt published before it exited, then require all.
    poll = 0;
    while (poll < max_polls and c_abi.tkdisp.resultCount(disp) < admitted) : (poll += 1) util.process.sleepNanos(poll_ns);
    try std.testing.expectEqual(admitted, c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(admitted, c_abi.tkaudit.agentCommitted(audit));
    var i: usize = 0;
    while (i < admitted) : (i += 1) {
        const r = c_abi.tkdisp.result(disp, i);
        try std.testing.expectEqual(@as(u64, i + 1), r.agent_seq);
        const outcome = r.outcome;
        try std.testing.expect(outcome == @backingInt(Outcome.ok) or outcome == @backingInt(Outcome.shutdown));
    }
    // And a terminal result never preceded its audit commit.
    try std.testing.expectEqual(admitted, try watermark(&run.sup));
}

fn haltTile(sup: *Supervisor, tile_idx: usize) !void {
    const state = sup.process_state orelse return error.NoProcessState;
    c_abi.cnc.signal(state.cncs[tile_idx].?, c_abi.cnc.signal_halt);
    var poll: u32 = 0;
    while (poll < max_polls) : (poll += 1) {
        sup.reapExitedChildrenNoHang();
        if (sup.monitor()[tile_idx].state == .stopped) return;
        util.process.sleepNanos(poll_ns);
    }
    return error.TileDidNotStop;
}

test "tkagnt_tile: no terminal result is published ahead of its audit commit" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // Stop tkaudt, the only tile that advances the committed-order watermark.
    // The agent keeps admitting, dispatching and resolving runs, but it must not
    // publish a terminal result for any run whose audit record is not committed:
    // the terminal results delivered are exactly the committed ordinals.
    const event_count: u64 = 200;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const source = singleSource(.valid_replay, .low, .{});
    var run: AgentRun = undefined;
    try startAgentRun(&run, 1, &specs, event_count, source);
    defer run.deinit();

    try haltTile(&run.sup, idx_audit);

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    // Wait until the agent has admitted work beyond what it has terminated: how
    // long the spine takes to deliver it depends on host load, not on the barrier.
    var poll: u32 = 0;
    while (poll < max_polls and c_abi.tkagnt.admitted(agent) <= c_abi.tkagnt.terminalDone(agent)) : (poll += 1) util.process.sleepNanos(poll_ns);
    // Give the still-running agent time to run into the blocked audit path.
    util.process.sleepNanos(600 * std.time.ns_per_ms);

    const wm = try watermark(&run.sup);
    const committed: u64 = if (wm == std.math.maxInt(u64)) 0 else wm;
    const done = c_abi.tkagnt.terminalDone(agent);

    try std.testing.expectEqual(committed, done);
    try std.testing.expectEqual(done, c_abi.tkdisp.resultCount(disp));
    // The agent has more work stuck behind the barrier, so the equality above is
    // the barrier holding, not the run having finished.
    try std.testing.expect(c_abi.tkagnt.admitted(agent) > done);
    var i: usize = 0;
    while (i < done) : (i += 1) {
        try std.testing.expect(c_abi.tkdisp.result(disp, i).agent_seq <= committed);
    }
}

test "tkagnt_tile: a model that stops answering ends each run in an audited timeout" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // The only tkmodl is stopped before the first event is fed, so no request
    // can be answered: a tile booted from a handed-over tick rate loops within
    // milliseconds and would answer all of them before a later halt. Each
    // unanswered run must still end in one terminal result and one agent audit
    // record, with no model record to wait for.
    const event_count: u64 = 4;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const source = singleSource(.valid_replay, .low, .{ .timeout_ms = 300 });
    var run: AgentRun = undefined;
    try startAgentProcess(&run, 1, &specs, event_count, source, 0);
    defer run.deinit();
    try haltTile(&run.sup, first_model_idx);
    try run.harness.start(std.testing.allocator, &run.sup, .{ .agent_requests = source }, event_count);
    waitForRun(&run.sup, event_count);

    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    try std.testing.expectEqual(event_count, c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(event_count, c_abi.tkaudit.agentCommitted(audit));

    // Walk the committed chain against the terminal results: the case's
    // creation record, then for each event its policy decision and a single
    // agent denial for the timeout, and last the case's completion record.
    try std.testing.expectEqual(record_case_creation, c_abi.tkaudit.recordType(audit, 0));
    var rec: usize = 1;
    var i: usize = 0;
    while (i < event_count) : (i += 1) {
        const r = c_abi.tkdisp.result(disp, i);
        try std.testing.expectEqual(@as(u64, i + 1), r.agent_seq);
        try std.testing.expectEqual(record_policy_decision, c_abi.tkaudit.recordType(audit, rec));
        try std.testing.expectEqual(@backingInt(Outcome.model_timeout), r.outcome);
        try std.testing.expectEqual(record_denial, c_abi.tkaudit.recordType(audit, rec + 1));
        try std.testing.expectEqual(@as(u32, @backingInt(Outcome.model_timeout)), c_abi.tkaudit.recordDenialReasonCode(audit, rec + 1));
        try std.testing.expectEqual(c_abi.tkagnt.tier_none, r.source_tier);
        rec += 2;
    }
    try std.testing.expectEqual(record_case_completion, c_abi.tkaudit.recordType(audit, rec));
    rec += 1;
    try std.testing.expectEqual(rec, c_abi.tkaudit.recordCount(audit));
    try std.testing.expectEqual(event_count, c_abi.tkagnt.terminalDone(agent));
}

test "tkagnt_tile: embedding governance denies a model or vector width the instance does not serve" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // An embedding instance serves one model at one width. A request for another
    // width, or for a model outside the embedding allowlist, is denied before any
    // vector is produced: audited, never truncated or padded.
    const pattern = [_]mrs.RequestKind{ .valid_replay, .bad_embedding_dimension, .model_not_allowed };
    var source = mrs.ModelRequestSource{ .pattern_len = pattern.len, .shape = .{ .response_bytes = 4096 } };
    for (pattern, 0..) |kind, i| {
        source.pattern[i] = kind;
        source.tiers[i] = @backingInt(Tier.embedding);
    }
    const event_count: u64 = 9;
    // tkagnt needs a chat tier to start at; the `low` instance stays idle.
    const specs = [_]InstanceSpec{ .{ .kind_id = 0, .tier = .embedding }, .{ .kind_id = 1, .tier = .low } };
    var run: AgentRun = undefined;
    try startAgentRun(&run, 2, &specs, event_count, source);
    defer run.deinit();
    waitForRun(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    const ok = try expectRun(&run.sup, source, &specs, event_count);
    try std.testing.expectEqual(@as(u64, 3), ok);
    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    try std.testing.expectEqual(@as(u64, 6), c_abi.tkagnt.denied(agent));
    try std.testing.expectEqual(@as(u64, 3), c_abi.tkagnt.embeddings(agent));
    // The dimension denial carries its own reason in tkmodl's audit record.
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    // Committed order: the case's creation record, [policy, call, proposal] for
    // run 1, then [policy, denial(10), agent denial] for run 2 (bad width).
    try std.testing.expectEqual(@as(u32, 10), c_abi.tkaudit.recordDenialReasonCode(audit, 5));
}

test "tkagnt_tile: the full investment workflow turns each event into one audited agent run" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const event_count: u64 = 6;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const template = singleSource(.valid_replay, .low, .{});
    var run: AgentRun = undefined;
    try startWorkflowRun(&run, &specs, event_count, template);
    defer run.deinit();
    waitForWorkflow(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    const alloc = std.testing.allocator;
    const tool = try tileScratch(&run.sup, "tktool", 0);
    const adapter = try tileScratch(&run.sup, "tkadpt", 0);
    const disp = try tileScratch(&run.sup, "tkdisp", 0);
    const agent = try tileScratch(&run.sup, "tkagnt", 0);
    const audit = try tileScratch(&run.sup, "tkaudt", 0);

    // tkcase attached every event to the run's case and forwarded it to tkpoly;
    // the idle tool and adapter tiles saw nothing. tkrepl replayed
    // the case's capsule and found it intact.
    const case_id = try expectCase(&run.sup, event_count);
    try expectReplay(&run.sup, event_count);
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkpass.consumed(tool));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkpass.consumed(adapter));

    // Each event became exactly one request, one admission and one terminal result.
    try std.testing.expectEqual(event_count, c_abi.tkdisp.eventsSeen(disp));
    try std.testing.expectEqual(event_count, c_abi.tkdisp.scheduled(disp));
    try std.testing.expectEqual(event_count, c_abi.tkagnt.admitted(agent));
    try std.testing.expectEqual(event_count, c_abi.tkagnt.terminalDone(agent));
    try std.testing.expectEqual(event_count, c_abi.tkdisp.resultCount(disp));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.mismatched(agent));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkagnt.transportDropped(agent));

    // Each agent request carries its own fixture index and source offset.
    var offset: u64 = 0;
    while (offset < event_count) : (offset += 1) {
        const r = c_abi.tkdisp.result(disp, @intCast(offset));
        try std.testing.expectEqual(offset + 1, r.agent_seq);
        try std.testing.expectEqual(mrs.runIdAt(offset), r.run_id);
        try std.testing.expectEqual(@backingInt(Outcome.ok), r.outcome);
        const resp = try responseHashOf(alloc, mrs.classOf(@backingInt(Tier.low)), template.shape, mrs.fixtureIndexAt(offset, template.shape));
        try std.testing.expectEqual(resp.hash, r.proposal_hash);
        try std.testing.expectEqual(@as(u8, @backingInt(Tier.low)), r.source_tier);
    }

    // The audit chain holds the case's creation record, then per event its
    // policy decision (from the spine), the model record and the agent record of
    // its admission ordinal, then the case's completion record, and last
    // tkrepl's replay result.
    try std.testing.expectEqual(event_count, c_abi.tkaudit.agentCommitted(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.rejectedCount(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.heldModelCount(audit));
    try std.testing.expectEqual(@as(u64, 0), c_abi.tkaudit.heldAgentCount(audit));
    const count = c_abi.tkaudit.recordCount(audit);
    try std.testing.expectEqual(@as(usize, 3 * event_count + 3), count);
    try expectCaseRecord(audit, 0, record_case_creation, case_id, 0);
    try expectCaseRecord(audit, count - 2, record_case_completion, case_id, event_count - 1);
    try expectReplayRecord(&run.sup, audit, count - 1, case_id, event_count - 1);

    // One chain in event order: for event e, its policy decision (source offset
    // e, the run's case), then its model record and its agent record (admission
    // ordinal e + 1). Nothing interleaves differently from run to run.
    var e: usize = 0;
    while (e < event_count) : (e += 1) {
        const first = 1 + 3 * e;
        // The event's case on all three of its records: tkdisp stamps it on the
        // request, tkmodl and tkagnt carry it into their audit records.
        for (0..3) |k| try std.testing.expectEqual(case_id, c_abi.tkaudit.recordCaseId(audit, first + k));
        try std.testing.expectEqual(record_policy_decision, c_abi.tkaudit.recordType(audit, first));
        try std.testing.expectEqual(@as(u64, e), c_abi.tkaudit.recordSourceOffset(audit, first));
        // One trace per event, on all three of its records.
        for (0..3) |k| try std.testing.expectEqual(@as(u128, @intCast(ingest.traceIdAt(e))), c_abi.trace_id.toInt(c_abi.tkaudit.recordTraceId(audit, first + k)));
        try std.testing.expectEqual(record_model_call, c_abi.tkaudit.recordType(audit, first + 1));
        try expectRecordHeader(audit, first + 1, "tkmodl", e + 1);
        try std.testing.expectEqual(record_proposal, c_abi.tkaudit.recordType(audit, first + 2));
        try expectRecordHeader(audit, first + 2, "tkagnt", e + 1);
    }
    var i: usize = 0;
    while (i < count) : (i += 1) {
        // The chain is contiguous from the zero seed.
        try std.testing.expectEqual(@as(u64, i), c_abi.tkaudit.recordSeq(audit, i));
        try std.testing.expectEqual(
            if (i == 0) @as(u64, 0) else c_abi.tkaudit.recordHash(audit, i - 1),
            c_abi.tkaudit.recordPrevHash(audit, i),
        );
    }
    try std.testing.expectEqual(event_count, try watermark(&run.sup));

    // The Zig codec agrees with the C chain on every record.
    i = 0;
    while (i < count) : (i += 1) {
        var ev: c_abi.tkaudit.CAuditEvent = undefined;
        c_abi.tkaudit.recordCopy(audit, i, &ev);
        try std.testing.expectEqual(c_abi.tkaudit.recordHash(audit, i), try zigHashOfCommittedRecord(ev));
    }

    const m = run.sup.snapshotProcessMetrics();
    try std.testing.expectEqual(event_count, m.produced);
    try std.testing.expectEqual(event_count, m.agent_dispatched);
    // tkdisp's and the idle tool and adapter tiles' CNC counters reach the
    // snapshot and agree with their scratch.
    try std.testing.expectEqual(c_abi.tkdisp.scheduled(disp), m.dispatch_scheduled);
    try std.testing.expectEqual(c_abi.tkpass.consumed(tool), m.tool_consumed);
    try std.testing.expectEqual(c_abi.tkpass.consumed(adapter), m.adapter_consumed);
}

test "tkagnt_tile: the full workflow commits the same event-ordered chain on every run" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const event_count: u64 = 6;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const template = singleSource(.valid_replay, .low, .{});
    var heads: [3]u64 = undefined;
    for (&heads) |*head| {
        var run: AgentRun = undefined;
        // A fixed case-id seed: the same inputs open the same case.
        try startWorkflowRunStale(&run, &specs, event_count, template, 0, fixed_case_rng_seed);
        defer run.deinit();
        waitForWorkflow(&run.sup, event_count);
        try expectNoCrash(&run.sup);
        const audit = try tileScratch(&run.sup, "tkaudt", 0);
        const count = c_abi.tkaudit.recordCount(audit);
        try std.testing.expectEqual(@as(usize, 3 * event_count + 3), count);
        // The head is the replay result's: it covers the capsule hash too.
        try std.testing.expectEqual(record_replay_result, c_abi.tkaudit.recordType(audit, count - 1));
        head.* = c_abi.tkaudit.recordHash(audit, count - 1);
    }
    try std.testing.expect(heads[0] != 0);
    try std.testing.expectEqual(heads[0], heads[1]);
    try std.testing.expectEqual(heads[1], heads[2]);
}

// ---------------------------------------------------------------------------
// CNC liveness of every stem tile in the 14-tile workflow: tknorm, tkdedu,
// tkcase, tkpoly, tkaudt, tkdisp (scheduler), tkagnt, tkmodl, tktool, tkadpt
// and tkdiag, i.e. every tk_*_stem.c, plus the metric tile. event_count = 0 disables the event gates,
// so each tile idles in its stem loop; see stem_liveness.zig.
// ---------------------------------------------------------------------------

test "tkagnt_tile: every stem tile of the full workflow reaches CNC RUN and advances its heartbeat while idle" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    var run: AgentRun = undefined;
    try startWorkflowRunStale(&run, &specs, 0, singleSource(.valid_replay, .low, .{}), stem_liveness.stale_after_ns, 0);
    defer run.deinit();

    try stem_liveness.expectStemTilesAlive(&run.sup);
    try stem_liveness.expectNoStemTileStale(&run.sup);
    try expectNoCrash(&run.sup);
}

// ---------------------------------------------------------------------------
// The diagnostic fan-in of the full workflow (tk_diag_fragment.h): a producer
// sends a fragment per processed event, or, for tkdisp and tkagnt, whose
// counters also move in AFTER_CREDIT, per change of what it reports -- never
// one per stem loop iteration.
// ---------------------------------------------------------------------------

/// Several hundred idle loop iterations of every stem tile: fd_stem sleeps
/// about 100 us per idle iteration.
const diag_idle_window_ns: u64 = 500 * std.time.ns_per_ms;

test "tkagnt_tile: an idle full workflow sends tkdiag no diagnostic fragment" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    var run: AgentRun = undefined;
    // event_count 0: no events, so every tile idles in its stem loop.
    try startWorkflowRunStale(&run, &specs, 0, singleSource(.valid_replay, .low, .{}), stem_liveness.stale_after_ns, 0);
    defer run.deinit();
    // Every stem tile, tkdiag, tkdisp and tkagnt among them, is looping.
    try stem_liveness.expectStemTilesAlive(&run.sup);
    util.process.sleepNanos(diag_idle_window_ns);

    // Nothing was processed and no counter moved, so nothing was reported.
    const m = run.sup.snapshotProcessMetrics();
    try std.testing.expectEqual(@as(u64, 0), m.diag_fragments_accepted);
    try std.testing.expectEqual(@as(u64, 0), m.diag_fragments_rejected);
    try std.testing.expectEqual(@as(u64, 0), m.diag_tiles_reporting);
    try expectNoCrash(&run.sup);
}

/// Diagnostic producers of investmentWorkflow(), all of which process an
/// agent-request run: tkgate (the harness feeds its input), tkings, tknorm,
/// tkdedu, tkcase, tkpoly, tkaudt, tkdisp, tkagnt and tkmodl.
const workflow_diag_reporters: u64 = 11;

fn tkdiagSawEveryWorkflowProducer(body: []const u8) bool {
    return metrics_scrape.seriesValue(body, "tkdiag_tiles_reporting", "tkdiag") == workflow_diag_reporters;
}

test "tkagnt_tile: tkdiag_max_queue_depth of the full workflow stays within a link's depth" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    // More events than any pipeline link holds (64), so a backlog measured
    // against anything but the fragment just processed would exceed it.
    const event_count: u64 = 96;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    var run: AgentRun = undefined;
    try startWorkflowRun(&run, &specs, event_count, singleSource(.valid_replay, .low, .{}));
    defer run.deinit();
    waitForWorkflow(&run.sup, event_count);
    try expectNoCrash(&run.sup);

    const body = try metrics_scrape.fetchMetricsUntil(run.metric_port, tkdiagSawEveryWorkflowProducer);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqual(@as(?u64, 0), metrics_scrape.seriesValue(body, "tkdiag_fragments_rejected", "tkdiag"));
    // The deepest pipeline link of the workflow holds 64 fragments.
    try std.testing.expect(metrics_scrape.seriesValue(body, "tkdiag_max_queue_depth", "tkdiag").? <= 64);
}

test "tkagnt_tile: a frozen stem tile of the full workflow is classified stale and its siblings are not" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;

    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    var run: AgentRun = undefined;
    try startWorkflowRunStale(&run, &specs, 0, singleSource(.valid_replay, .low, .{}), stem_liveness.stale_after_ns, 0);
    defer run.deinit();
    try stem_liveness.expectStemTilesAlive(&run.sup);

    // tkagnt is the tile whose loop carries the most work; freeze it alone,
    // then freeze every remaining stem tile.
    try stem_liveness.expectFrozenTileGoesStaleAlone(&run.sup, stem_liveness.indexOf(&run.sup, rt.tile_ids.tkagnt));
    try stem_liveness.expectEveryFrozenStemTileGoesStale(&run.sup);
    try expectNoCrash(&run.sup);
}

test "tkagnt_tile: full workflow order policy envelope uses tkterm session attribution" {
    const shouldSkip = false;
    if (shouldSkip) return error.SkipZigTest;
    const specs = [_]InstanceSpec{.{ .kind_id = 0, .tier = .low }};
    const template = singleSource(.valid_replay, .low, .{});
    var run: AgentRun = undefined;
    // An open run lets this test inspect the first policy record directly.
    try startWorkflowRunStale(&run, &specs, 0, template, 0, 0);
    defer run.deinit();
    const cfg = tiles.OrderStreamConfig{ .event_count = 1 };
    const event = [_]ingest.TkEvent{ingest.orderEvent(cfg, 0)};
    try run.harness.start(std.testing.allocator, &run.sup, .{ .events = &event }, 0);
    const audit = try tileScratch(&run.sup, "tkaudt", 0);
    var poll: u32 = 0;
    while (poll < max_polls and c_abi.tkaudit.recordCount(audit) < 2) : (poll += 1)
        util.process.sleepNanos(poll_ns);
    try std.testing.expect(c_abi.tkaudit.recordCount(audit) >= 2);
    try std.testing.expectEqual(record_policy_decision, c_abi.tkaudit.recordType(audit, 1));
    const case_id = c_abi.tkaudit.recordCaseId(audit, 1);
    const order = &event[0].body.order_intent;
    var version_buf: [32]u8 = undefined;
    const expected = capenv.id(.{
        .capability = "trading_order.propose",
        .actor_id = 42,
        .actor_role = "trading_ops_reviewer",
        .workflow = "trading_control",
        .case_id = case_id,
        .run_id = 0,
        .environment = rt.manifest.testing.environment,
        .policy_version = capenv.orderPolicyVersion(&version_buf, 0),
        .scope = .{ .order = .{
            .account_id = order.account_id,
            .currency = order.currency,
            .side = order.side,
            .sector = order.sector,
            .industry = order.industry,
            .ticker = &order.ticker,
            .notional_cents = order.notional_cents,
        } },
    });
    try std.testing.expectEqual(expected, c_abi.tkaudit.recordCapabilityEnvelope(audit, 1));
    try std.testing.expect(ingest.terminal_actor_id != 42);
}
