/// Test harness that feeds events into a running topology through its one
/// link that no tile produces (`rt.link.external_src`, Firedancer's
/// permit_no_producers).
///
/// In the product topologies that link is tkgate's input, and the harness stands
/// in for the terminal tile (the Qt CaseOps app) that will publish user
/// requests on it. In the isolation fixtures without tkgate it is tkings's
/// input, and the harness stands in for tkgate. It joins the link from the test
/// process through the supervisor's workspace join, the way tkrepl replay
/// will, and publishes one `TkEvent` fragment per event
/// (shim/tk_event_wire.h), stamping what a producer owns: version, kind,
/// source (tkgate), trace_id, idempotency_key and the actor attribution (an
/// order intent's, a policy update's and an agent tier update's actor, role and
/// workflow; none on an agent request, whose scope names its actor). tkgate and tkings check and frame
/// the rest.
///
/// Feeds:
///   * `orders`: the synthetic order-intent stream (`tiles.syntheticOrderIntent`), with
///     its test-only duplicate and malformed injection;
///   * `agent_requests`: one agent request per offset from a
///     `ModelRequestSource`, carrying its scope and prompt reference;
///   * `events`: an explicit list, for framing tests that need malformed
///     envelopes.
///
/// tkpoly holds no trading order policy until an allowed policy update event
/// creates one, and denies every order before that. `startOrderRun` therefore
/// publishes a `policy_admin` create event ahead of the orders (the harness
/// stands in for the terminal), unless a test opts out. That event is one more
/// event on the spine: it is the first source offset and audit record, and
/// the run's event count includes it.
///
/// Publishing runs on its own thread with credit-based backpressure, as a tile
/// producer would; `finish` stops and joins it. It must be called before the
/// supervisor unmaps the workspace (stopProcess).
const std = @import("std");
const rt = @import("runtime");
const c_abi = @import("c_abi");
const supervisor_mod = @import("supervisor");
const tiles = @import("tiles");
const capenv = @import("capability").envelope;

const Supervisor = supervisor_mod.Supervisor;
const mrs = tiles.model_request_source;
pub const TkEvent = c_abi.tkings.TkEvent;

const event_sig: u64 = 0; // TK_LINK_SIG_EVENT
const source_tkgate: u8 = 1; // TK_EVENT_SOURCE_TKGATE
const kind_order_intent: u8 = c_abi.tkpoly.kind_order_intent;
pub const kind_agent_request: u8 = 2; // TK_EVENT_KIND_AGENT_REQUEST
const event_wire_version = c_abi.tkgate.event_wire_version;
const tkpoly = c_abi.tkpoly;
pub const Currency = c_abi.currency.Currency;
pub const ActorRole = c_abi.attribution.ActorRole;
pub const Workflow = c_abi.attribution.Workflow;

comptime {
    // The local names above are the C header's (shim/tk_event_wire.h).
    std.debug.assert(@sizeOf(TkEvent) == 432);
}

/// The actor the harness names on the orders and policy updates it sends,
/// standing in for the terminal's authenticated session.
pub const terminal_actor_id: u64 = 1;
/// The role and workflow of the synthetic orders.
pub const order_role: ActorRole = .trading_ops_reviewer;
pub const order_workflow: Workflow = .trading_control;

/// Trace id of the event at stream `offset`: nonzero, one per request.
pub fn traceIdAt(offset: u64) u64 {
    return offset + 1;
}

fn envelope(kind: u8, offset: u64, idempotency_key: u64) TkEvent {
    var ev = std.mem.zeroes(TkEvent);
    ev.version = event_wire_version;
    ev.kind = kind;
    ev.source = source_tkgate;
    ev.trace_id = c_abi.trace_id.fromInt(traceIdAt(offset));
    ev.idempotency_key = idempotency_key;
    return ev;
}

/// The order intent event at stream `offset` of the synthetic stream `cfg`.
pub fn orderEvent(cfg: tiles.OrderStreamConfig, offset: u64) TkEvent {
    const raw = tiles.syntheticOrderIntent(cfg, offset);
    var ev = envelope(kind_order_intent, offset, raw.idempotency_key);
    ev.actor_id = terminal_actor_id;
    ev.actor_role = order_role.code();
    ev.workflow = order_workflow.code();
    const o = &ev.body.order_intent;
    o.notional_cents = raw.notional_cents;
    o.account_id = raw.account_id;
    o.currency = raw.currency.wire();
    o.side = @backingInt(raw.side);
    o.sector = raw.sector.wire();
    o.industry = raw.industry.wire();
    o.ticker = raw.ticker;
    o.malformed = @intFromBool(raw.malformed);
    return ev;
}

/// The agent-request event at stream `offset` of `source`. Each request has its
/// own idempotency key, so tkdedu never drops a distinct request. `scratch`
/// must hold `source.shape.prompt_bytes`.
pub fn agentRequestEvent(source: mrs.ModelRequestSource, offset: u64, scratch: []u8) TkEvent {
    var ev = envelope(kind_agent_request, offset, 1_000_000 + offset);
    ev.body.agent_request = mrs.buildAgentRequest(source, offset, scratch);
    return ev;
}

/// The capability envelope id of the agent request at `offset` of `source`
/// (Zig mirror, schema/capability/envelope.zig): its scope, the run's case, and
/// the run tkdisp gives it. tkpoly's decision, the model record and the agent
/// record of the run all carry it. Runs use `rt.manifest.testing`.
pub fn agentEnvelopeId(source: mrs.ModelRequestSource, offset: u64, case_id: u64) !u64 {
    const scratch = try std.testing.allocator.alloc(u8, source.shape.prompt_bytes);
    defer std.testing.allocator.free(scratch);
    const s = mrs.buildAgentRequest(source, offset, scratch).scope;
    return capenv.id(.{
        .capability = &s.capability,
        .actor_id = s.actor_id,
        .actor_role = &s.actor_role,
        .workflow = &s.workflow,
        .case_id = case_id,
        .run_id = mrs.runIdAt(offset),
        .environment = rt.manifest.testing.environment,
        .policy_version = &s.policy_version,
        .budget_id = &s.budget_id,
        .scope = .{ .model = .{ .account_id = s.account_id, .model_id = &s.model_id } },
    });
}

/// A policy update request, as the terminal would send it. The actor role and
/// workflow are the event's (TkEvent.actor_role, TkEvent.workflow): raw codes,
/// so a test can send one tkgate refuses.
pub const PolicyRequest = struct {
    op: u8,
    actor_role: u8 = tkpoly.role_admin,
    workflow: u8 = Workflow.policy_administration.code(),
    /// create/update: the new per-order notional limit (> 0); delete: 0.
    max_order_notional_cents: i64 = 0,
    /// create/update: the concentration caps, in basis points of the account's
    /// total value (1..10000); delete: 0.
    max_ticker_bps: u16 = 0,
    max_sector_bps: u16 = 0,
    /// The currency whose policy this changes.
    currency: Currency = .usd,
    /// Distinct per request: tkdedu drops a repeated (key, hash) pair.
    idempotency_key: u64 = policy_key_base,
};

/// Idempotency keys of policy updates start here, clear of orders (10_000 +)
/// and agent requests (1_000_000 +).
pub const policy_key_base: u64 = 2_000_000;

/// The policy `startOrderRun` creates by default: the per-order notional
/// limit, and the concentration caps of the plan's rule, 5% per ticker and
/// 20% per sector (plans/payment-rehall-plan.md, D4).
pub const default_policy_limit_cents: i64 = 100_000;
pub const default_max_ticker_bps: u16 = 500;
pub const default_max_sector_bps: u16 = 2_000;

/// The policy update event at stream position `offset`.
pub fn policyUpdateEvent(req: PolicyRequest, offset: u64) TkEvent {
    var ev = envelope(tkpoly.kind_policy_update, offset, req.idempotency_key);
    ev.actor_id = terminal_actor_id;
    ev.actor_role = req.actor_role;
    ev.workflow = req.workflow;
    ev.body.policy_update.op = req.op;
    ev.body.policy_update.currency = req.currency.wire();
    ev.body.policy_update.max_order_notional_cents = req.max_order_notional_cents;
    ev.body.policy_update.max_ticker_bps = req.max_ticker_bps;
    ev.body.policy_update.max_sector_bps = req.max_sector_bps;
    return ev;
}

/// Idempotency keys of agent tier updates start here, clear of orders
/// (10_000 +), agent requests (1_000_000 +) and policy updates (2_000_000 +).
pub const tier_update_key_base: u64 = 3_000_000;

/// An agent tier update as the terminal would send it: the tier tkagnt serves
/// chat requests at from this event on. The actor role and workflow are raw
/// codes, so a test can send one tkpoly denies.
pub const TierUpdateRequest = struct {
    tier: u8,
    actor_role: u8 = tkpoly.role_admin,
    workflow: u8 = Workflow.policy_administration.code(),
    /// Distinct per request: tkdedu drops a repeated (key, hash) pair.
    idempotency_key: u64 = tier_update_key_base,
};

/// The agent tier update event at stream position `offset`.
pub fn agentTierUpdateEvent(req: TierUpdateRequest, offset: u64) TkEvent {
    var ev = envelope(tkpoly.kind_agent_tier_update, offset, req.idempotency_key);
    ev.actor_id = terminal_actor_id;
    ev.actor_role = req.actor_role;
    ev.workflow = req.workflow;
    ev.body.agent_tier_update.tier = req.tier;
    return ev;
}

pub const Feed = union(enum) {
    orders: tiles.OrderStreamConfig,
    agent_requests: mrs.ModelRequestSource,
    events: []const TkEvent,
};

pub const Harness = struct {
    producer: rt.link.Producer = undefined,
    feed: Feed = .{ .events = &.{} },
    /// Events published before the feed's own, in order. The feed's offsets
    /// start after them.
    preamble: []const TkEvent = &.{},
    event_count: u64 = 0,
    scratch: []u8 = &.{},
    allocator: std.mem.Allocator = undefined,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    backpressure_waits: std.atomic.Value(u64) = .init(0),
    /// Events published so far.
    published: std.atomic.Value(u64) = .init(0),

    /// Joins the externally fed link of `sup`'s running topology and starts
    /// publishing `event_count` events from `feed` (for `events`, the list's
    /// length). `self` must not move until `finish`.
    pub fn start(self: *Harness, allocator: std.mem.Allocator, sup: *Supervisor, feed: Feed, event_count: u64) !void {
        return self.startWithPreamble(allocator, sup, &.{}, feed, event_count);
    }

    /// As `start`, publishing `preamble` first (copied); `event_count` counts
    /// the feed's events only.
    pub fn startWithPreamble(self: *Harness, allocator: std.mem.Allocator, sup: *Supervisor, preamble: []const TkEvent, feed: Feed, event_count: u64) !void {
        std.debug.assert(self.thread == null);
        const wksp = sup.mainWorkspace() orelse return error.NoProcessState;
        const handles = sup.linkHandles(try ingestInputChannel(sup.topo)) orelse return error.NoProcessState;
        const scratch_len: usize = switch (feed) {
            .agent_requests => |s| s.shape.prompt_bytes,
            else => 0,
        };
        const owned_preamble = try allocator.dupe(TkEvent, preamble);
        errdefer allocator.free(owned_preamble);
        self.* = .{
            .feed = feed,
            .preamble = owned_preamble,
            .event_count = preamble.len + switch (feed) {
                .events => |list| list.len,
                else => event_count,
            },
            .allocator = allocator,
            .scratch = try allocator.alloc(u8, scratch_len),
        };
        errdefer allocator.free(self.scratch);
        self.producer = try rt.link.Producer.join(wksp, handles);
        errdefer self.producer.leave();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Stops publishing (a producer blocked on credit gives up), joins the
    /// thread and leaves the link. Safe to call when never started, and twice.
    pub fn finish(self: *Harness) void {
        const thread = self.thread orelse return;
        self.stop.store(true, .release);
        thread.join();
        self.thread = null;
        self.producer.leave();
        self.allocator.free(self.scratch);
        self.scratch = &.{};
        self.allocator.free(self.preamble);
        self.preamble = &.{};
    }

    fn eventAt(self: *Harness, position: u64) TkEvent {
        if (position < self.preamble.len) return self.preamble[@intCast(position)];
        const offset = position - self.preamble.len;
        return switch (self.feed) {
            .orders => |cfg| orderEvent(cfg, offset),
            .agent_requests => |source| agentRequestEvent(source, offset, self.scratch),
            .events => |list| list[@intCast(offset)],
        };
    }

    fn run(self: *Harness) void {
        const whole = c_abi.multipart.ctlBits(true, true);
        var offset: u64 = 0;
        while (offset < self.event_count) : (offset += 1) {
            const ev = self.eventAt(offset);
            self.producer.publishFragment(
                std.mem.asBytes(&ev),
                event_sig,
                whole,
                &self.backpressure_waits,
                &self.stop,
                null,
            ) catch return;
            self.published.store(offset + 1, .release);
        }
    }
};

/// The one channel that no tile produces: tkgate's input where the topology has
/// tkgate, otherwise tkings's.
pub fn ingestInputChannel(topo: rt.topology.Topology) !usize {
    const ingress = supervisor_mod.tile_registry.ingressTile(topo);
    for (topo.channels, 0..) |ch, i| {
        if (!ch.hasProducerTile() and topo.tiles[ch.dst_idx].name.eql(ingress)) return i;
    }
    return error.NoIngestInput;
}

/// Test-only order injection options, the producer's side of the old
/// `ProcessConfig.duplicate` / `.inject_malformed`.
pub const OrderOptions = struct {
    duplicate: ?tiles.DuplicateConfig = null,
    inject_malformed: bool = false,
    /// The notional limit of the policy created ahead of the orders when the
    /// topology has tkpoly, and the synthetic stream's over-limit basis. Null:
    /// create no policy, so tkpoly denies every order.
    policy_limit_cents: ?i64 = default_policy_limit_cents,
};

/// Whether `topo` has a tkpoly, the only tile that holds a policy.
pub fn hasPolicyTile(topo: rt.topology.Topology) bool {
    for (topo.tiles) |tile| if (tile.name.eql(rt.tile_ids.tkpoly)) return true;
    return false;
}

/// Starts `sup` with `config`, then feeds it `config.event_count` synthetic
/// orders (none for an idle run with event_count 0), after the policy create
/// event where the topology has tkpoly and `opts` asks for one (which adds one
/// to the run's event count: the supervisor gates on `config.event_count + 1`).
/// Call `feed.finish()` before `sup.stopProcess`.
pub fn startOrderRun(sup: *Supervisor, feed: *Harness, config: supervisor_mod.ProcessConfig, opts: OrderOptions) !void {
    const create = opts.policy_limit_cents != null and hasPolicyTile(sup.topo);
    var run = config;
    if (create and config.event_count != 0) run.event_count += 1;
    try sup.startProcess(std.testing.io, run);
    if (config.event_count == 0) return;
    const limit = opts.policy_limit_cents orelse default_policy_limit_cents;
    const policy = [_]TkEvent{policyUpdateEvent(.{
        .op = tkpoly.op_create,
        .max_order_notional_cents = limit,
        .max_ticker_bps = default_max_ticker_bps,
        .max_sector_bps = default_max_sector_bps,
    }, 0)};
    try feed.startWithPreamble(std.testing.allocator, sup, if (create) &policy else &.{}, .{ .orders = .{
        .event_count = config.event_count,
        .policy_limit_cents = limit,
        .duplicate = opts.duplicate,
        .inject_malformed = opts.inject_malformed,
    } }, config.event_count);
}

test "an order event carries the synthetic order under a canonical envelope" {
    const cfg = tiles.OrderStreamConfig{ .event_count = 8, .policy_limit_cents = 1_000 };
    const ev = orderEvent(cfg, 7);
    const raw = tiles.syntheticOrderIntent(cfg, 7);
    try std.testing.expect(c_abi.tkings.framingOk(&ev));
    try std.testing.expect(c_abi.tknorm.eventValid(&ev));
    try std.testing.expectEqual(raw.idempotency_key, ev.idempotency_key);
    try std.testing.expectEqual(raw.notional_cents, ev.body.order_intent.notional_cents);
    try std.testing.expectEqual(tiles.stableEventHash(raw), c_abi.tknorm.eventHash(&ev));
    try std.testing.expectEqual(@as(u128, 8), c_abi.trace_id.toInt(ev.trace_id));
    try std.testing.expectEqual(@as(u64, 0), ev.source_offset);
}

test "an agent-request event names its prompt by reference and passes tkings and tknorm" {
    var scratch: [96]u8 = undefined;
    const ev = agentRequestEvent(.{}, 3, &scratch);
    try std.testing.expect(c_abi.tkings.framingOk(&ev));
    try std.testing.expect(c_abi.tknorm.eventValid(&ev));
    try std.testing.expectEqual(@as(u32, 96), ev.body.agent_request.prompt_ref.prompt_len);
    try std.testing.expect(agentRequestEvent(.{}, 4, &scratch).idempotency_key != ev.idempotency_key);
}
