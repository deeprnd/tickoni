//! The request capability envelope and its id: the Zig mirror of
//! c_abi/shim/tk_capability_envelope.h.
//!
//! The tiles compute `capability_envelope_id` in C. This mirror serves the
//! Zig fixtures that build audit chains without the tiles, and is kept equal to
//! the C implementation by the parity tests below. The definition, the field
//! order and the per-record rule are in doc/knowledge/architecture.md (Audit
//! Journal, Capability Envelope). The encoding constants are read from C.
const std = @import("std");
const c = @import("audit_mod");
const c_abi = @import("c_abi");

pub const Environment = c_abi.environment.Environment;
pub const ActorRole = c_abi.attribution.ActorRole;
pub const Workflow = c_abi.attribution.Workflow;

const tag: []const u8 = c.TK_CAPENV_TAG;
const encoding_version: u8 = c.TK_CAPENV_ENCODING_VERSION;
/// The most bytes a string field contributes: a u8 length says no more.
const str_max: usize = 255;
/// The longest encoding: the tag and version, six strings at 1+255 bytes,
/// three u64 ids, the environment, the scope kind and a u64 account id.
pub const encoding_max: usize = tag.len + 1 + 6 * (1 + str_max) + 3 * 8 + 1 + 1 + 8;

pub const ScopeKind = enum(u8) {
    model = c.TK_CAPENV_SCOPE_MODEL,
    policy = c.TK_CAPENV_SCOPE_POLICY,
    order = c.TK_CAPENV_SCOPE_ORDER,
    agent_tier = c.TK_CAPENV_SCOPE_AGENT_TIER,
};

/// The domain scope of the event's kind.
pub const Scope = union(ScopeKind) {
    model: struct { account_id: u64, model_id: []const u8 },
    policy: struct { op: u8, currency: u8, max_order_notional_cents: i64, max_ticker_bps: u16, max_sector_bps: u16 },
    order: struct { account_id: u32, currency: u8, side: u8, sector: u8, industry: u8, ticker: []const u8, notional_cents: i64 },
    agent_tier: struct { tier: u8 },
};

/// One request envelope. String fields are taken up to their first NUL and
/// at most 255 bytes, as C reads its fixed-width fields.
pub const Envelope = struct {
    capability: []const u8,
    actor_id: u64,
    actor_role: []const u8,
    workflow: []const u8,
    case_id: u64,
    run_id: u64,
    environment: Environment,
    policy_version: []const u8,
    budget_id: []const u8 = "",
    scope: Scope,
};

/// "trading_order.v<v>": tkpoly's trading order policy at version `v`
/// (tk_order_policy_version).
pub fn orderPolicyVersion(buf: *[32]u8, v: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{d}", .{ c.TK_ORDER_POLICY_VERSION_PREFIX, v }) catch unreachable;
}

fn field(s: []const u8) []const u8 {
    const bounded = s[0..@min(s.len, str_max)];
    return bounded[0 .. std.mem.indexOfScalar(u8, bounded, 0) orelse bounded.len];
}

const Writer = struct {
    buf: *[encoding_max]u8,
    len: usize = 0,

    fn bytes(self: *Writer, b: []const u8) void {
        @memcpy(self.buf[self.len..][0..b.len], b);
        self.len += b.len;
    }

    fn int(self: *Writer, comptime T: type, x: T) void {
        var le: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &le, x, .little);
        self.bytes(&le);
    }

    fn str(self: *Writer, s: []const u8) void {
        const f = field(s);
        self.int(u8, @intCast(f.len));
        self.bytes(f);
    }
};

/// The canonical encoding of `e` (tk_capability_envelope_encode).
pub fn encode(e: Envelope, buf: *[encoding_max]u8) []const u8 {
    var w: Writer = .{ .buf = buf };
    w.bytes(tag);
    w.int(u8, encoding_version);
    w.str(e.capability);
    w.int(u64, e.actor_id);
    w.str(e.actor_role);
    w.str(e.workflow);
    w.int(u64, e.case_id);
    w.int(u64, e.run_id);
    w.int(u8, e.environment.code());
    w.str(e.policy_version);
    w.str(e.budget_id);
    w.int(u8, @backingInt(@as(ScopeKind, e.scope)));
    switch (e.scope) {
        .model => |m| {
            w.int(u64, m.account_id);
            w.str(m.model_id);
        },
        .policy => |p| {
            w.int(u8, p.op);
            w.int(u8, p.currency);
            w.int(i64, p.max_order_notional_cents);
            w.int(u16, p.max_ticker_bps);
            w.int(u16, p.max_sector_bps);
        },
        .order => |o| {
            w.int(u32, o.account_id);
            w.int(u8, o.currency);
            w.int(u8, o.side);
            w.int(u8, o.sector);
            w.int(u8, o.industry);
            w.str(o.ticker);
            w.int(i64, o.notional_cents);
        },
        .agent_tier => |a| w.int(u8, a.tier),
    }
    return buf[0..w.len];
}

/// `capability_envelope_id`: SipHash-1-3 under the audit keys of the canonical
/// encoding (tk_capability_envelope_hash).
pub fn id(e: Envelope) u64 {
    var buf: [encoding_max]u8 = undefined;
    const bytes = encode(e, &buf);
    var sip: c_abi.ballet.Siphash13 = .{};
    c_abi.ballet.siphashInit(&sip, c.AUDIT_HASH_K0, c.AUDIT_HASH_K1);
    c_abi.ballet.siphashAppend(&sip, bytes);
    return c_abi.ballet.siphashFini(&sip);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const t = std.testing;

/// The one C implementation, as tkpoly calls it (tk_policy_stem.c).
extern fn tkpoly_envelope_id(ev: *const c.TkEvent, environment: u8, policy_version: u32) u64;

const usd: u8 = c.TK_CURRENCY_USD;

const side_buy: u8 = c.TK_ORDER_SIDE_BUY;
const sector_it: u8 = c.TK_GICS_SECTOR_INFORMATION_TECHNOLOGY;
const industry_semis: u8 = c.TK_GICS_INDUSTRY_SEMICONDUCTORS_AND_SEMICONDUCTOR_EQUIPMENT;

fn orderEnvelope() Envelope {
    return .{
        .capability = "trading_order.propose",
        .actor_id = 7,
        .actor_role = "trading_ops_reviewer",
        .workflow = "trading_control",
        .case_id = 0x1122334455667788,
        .run_id = 0,
        .environment = .development,
        .policy_version = "trading_order.v3",
        .scope = .{ .order = .{ .account_id = 42, .currency = usd, .side = side_buy, .sector = sector_it, .industry = industry_semis, .ticker = "NVDA", .notional_cents = 123_456 } },
    };
}

fn modelEnvelope() Envelope {
    return .{
        .capability = "trading_order.propose",
        .actor_id = 2001,
        .actor_role = "trading_ops_reviewer",
        .workflow = "trading_control",
        .case_id = 9,
        .run_id = 4,
        .environment = .staging,
        .policy_version = "v1",
        .budget_id = "budget.fixture_paper.live",
        .scope = .{ .model = .{ .account_id = 2001, .model_id = "fixture.ai_infra" } },
    };
}

fn policyEnvelope() Envelope {
    return .{
        .capability = "policy.modify",
        .actor_id = 1,
        .actor_role = "policy_admin",
        .workflow = "policy_administration",
        .case_id = 0,
        .run_id = 0,
        .environment = .production,
        .policy_version = "trading_order.v0",
        .scope = .{ .policy = .{ .op = c.TK_POLICY_OP_CREATE, .currency = usd, .max_order_notional_cents = 100_000, .max_ticker_bps = 500, .max_sector_bps = 2_000 } },
    };
}

fn agentTierEnvelope() Envelope {
    return .{
        .capability = "agent_tier.update",
        .actor_id = 1,
        .actor_role = "policy_admin",
        .workflow = "policy_administration",
        .case_id = 0,
        .run_id = 0,
        .environment = .production,
        .policy_version = "trading_order.v0",
        .scope = .{ .agent_tier = .{ .tier = 7 } },
    };
}

test "known-answer vectors, one per scope kind" {
    // Computed by an independent SipHash-1-3 and encoder (checked against
    // Firedancer's SipHash-1-3 test vectors), not by this code: a change here
    // is a change to every committed envelope id, so it needs a new encoding
    // version, not a new constant.
    // Encoding version 2 under audit key k1 = 4 (audit schema version 4).
    try t.expectEqual(@as(u64, 0x5ef54ca6dc2081fa), id(orderEnvelope()));
    try t.expectEqual(@as(u64, 0x0dfb1af0621365df), id(modelEnvelope()));
    try t.expectEqual(@as(u64, 0x11dd20c560ee9b07), id(policyEnvelope()));
    // Agent tier scope (kind 5), added under encoding version 2.
    try t.expectEqual(@as(u64, 0x91a8d6a4f510ff45), id(agentTierEnvelope()));
    var buf: [encoding_max]u8 = undefined;
    try t.expectEqual(@as(usize, 134), encode(orderEnvelope(), &buf).len);
    try t.expectEqual(@as(usize, 149), encode(modelEnvelope(), &buf).len);
    try t.expectEqual(@as(usize, 117), encode(policyEnvelope(), &buf).len);
    try t.expectEqual(@as(usize, 108), encode(agentTierEnvelope(), &buf).len);
}

test "the same scope gives the same id" {
    try t.expectEqual(id(orderEnvelope()), id(orderEnvelope()));
    // A string is read up to its first NUL, as C reads a fixed-width field.
    var padded = modelEnvelope();
    padded.actor_role = "trading_ops_reviewer\x00\x00junk";
    try t.expectEqual(id(modelEnvelope()), id(padded));
}

test "every field changes the id" {
    const base = id(modelEnvelope());
    var e = modelEnvelope();
    e.capability = "trading_order.place";
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.actor_id += 1;
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.actor_role = "policy_admin";
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.workflow = "payment_exception";
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.case_id += 1;
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.run_id += 1;
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.environment = .production;
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.policy_version = "v2";
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.budget_id = "budget.other";
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.scope.model.account_id += 1;
    try t.expect(id(e) != base);
    e = modelEnvelope();
    e.scope.model.model_id = "fixture.other";
    try t.expect(id(e) != base);

    const ord = id(orderEnvelope());
    var p = orderEnvelope();
    p.scope.order.account_id += 1;
    try t.expect(id(p) != ord);
    p = orderEnvelope();
    p.scope.order.currency = c.TK_CURRENCY_EUR;
    try t.expect(id(p) != ord);
    p = orderEnvelope();
    p.scope.order.side = c.TK_ORDER_SIDE_SELL;
    try t.expect(id(p) != ord);
    p = orderEnvelope();
    p.scope.order.sector = c.TK_GICS_SECTOR_MULTI_SECTOR;
    try t.expect(id(p) != ord);
    p = orderEnvelope();
    p.scope.order.industry = c.TK_GICS_INDUSTRY_SOFTWARE;
    try t.expect(id(p) != ord);
    p = orderEnvelope();
    p.scope.order.ticker = "AMD";
    try t.expect(id(p) != ord);
    p = orderEnvelope();
    p.scope.order.notional_cents += 1;
    try t.expect(id(p) != ord);

    const pol = id(policyEnvelope());
    var q = policyEnvelope();
    q.scope.policy.op = c.TK_POLICY_OP_UPDATE;
    try t.expect(id(q) != pol);
    q = policyEnvelope();
    q.scope.policy.currency = c.TK_CURRENCY_EUR;
    try t.expect(id(q) != pol);
    q = policyEnvelope();
    q.scope.policy.max_order_notional_cents += 1;
    try t.expect(id(q) != pol);
    q = policyEnvelope();
    q.scope.policy.max_ticker_bps += 1;
    try t.expect(id(q) != pol);
    q = policyEnvelope();
    q.scope.policy.max_sector_bps += 1;
    try t.expect(id(q) != pol);
}

test "a string boundary cannot be moved between fields" {
    // Length prefixes keep ("ab", "c") and ("a", "bc") apart.
    var a = modelEnvelope();
    a.actor_role = "ab";
    a.workflow = "c";
    var b = modelEnvelope();
    b.actor_role = "a";
    b.workflow = "bc";
    try t.expect(id(a) != id(b));
}

test "trading order policy version string" {
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("trading_order.v0", orderPolicyVersion(&buf, 0));
    try t.expectEqualStrings("trading_order.v4294967295", orderPolicyVersion(&buf, std.math.maxInt(u32)));
}

// ─── Parity with the C implementation (tk_capability_envelope.h) ───

fn eventBase(kind: u8) c.TkEvent {
    var ev = std.mem.zeroes(c.TkEvent);
    ev.version = c.TK_EVENT_WIRE_VERSION;
    ev.kind = kind;
    ev.source = c.TK_EVENT_SOURCE_TKGATE;
    ev.case_id = 0x1122334455667788;
    ev.source_offset = 3;
    return ev;
}

fn setText(dst: []u8, s: []const u8) void {
    @memset(dst, 0);
    @memcpy(dst[0..s.len], s);
}

fn orderEvent() c.TkEvent {
    var ev = eventBase(c.TK_EVENT_KIND_ORDER_INTENT);
    ev.actor_id = 7;
    ev.actor_role = ActorRole.trading_ops_reviewer.code();
    ev.workflow = Workflow.trading_control.code();
    const o = &ev.body.order_intent;
    o.account_id = 42;
    o.currency = usd;
    o.side = side_buy;
    o.sector = sector_it;
    o.industry = industry_semis;
    o.notional_cents = 123_456;
    @memcpy(o.ticker[0..4], "NVDA");
    return ev;
}

test "parity: an order intent's id is the C id, for every role and workflow" {
    for (std.enums.values(ActorRole)) |role| {
        for (std.enums.values(Workflow)) |wf| {
            var ev = orderEvent();
            ev.actor_role = role.code();
            ev.workflow = wf.code();
            var pv: [32]u8 = undefined;
            var e = orderEnvelope();
            e.actor_role = @tagName(role);
            e.workflow = @tagName(wf);
            e.policy_version = orderPolicyVersion(&pv, 3);
            try t.expectEqual(id(e), tkpoly_envelope_id(&ev, Environment.development.code(), 3));
        }
    }
}

test "parity: the order known-answer vector through C" {
    const ev = orderEvent();
    try t.expectEqual(@as(u64, 0x5ef54ca6dc2081fa), tkpoly_envelope_id(&ev, Environment.development.code(), 3));
}

test "parity: a policy update's id is the C id" {
    var ev = eventBase(c.TK_EVENT_KIND_POLICY_UPDATE);
    ev.case_id = 0;
    ev.actor_id = 1;
    ev.actor_role = ActorRole.policy_admin.code();
    ev.workflow = Workflow.policy_administration.code();
    ev.body.policy_update.op = c.TK_POLICY_OP_CREATE;
    ev.body.policy_update.currency = usd;
    ev.body.policy_update.max_order_notional_cents = 100_000;
    ev.body.policy_update.max_ticker_bps = 500;
    ev.body.policy_update.max_sector_bps = 2_000;
    try t.expectEqual(@as(u64, 0x11dd20c560ee9b07), tkpoly_envelope_id(&ev, Environment.production.code(), 0));
    for (std.enums.values(Environment)) |env| {
        var e = policyEnvelope();
        e.environment = env;
        try t.expectEqual(id(e), tkpoly_envelope_id(&ev, env.code(), 0));
    }
}

test "parity: an agent tier update's id is the C id, and the tier moves it" {
    var ev = eventBase(c.TK_EVENT_KIND_AGENT_TIER_UPDATE);
    ev.case_id = 0;
    ev.actor_id = 1;
    ev.actor_role = ActorRole.policy_admin.code();
    ev.workflow = Workflow.policy_administration.code();
    ev.body.agent_tier_update.tier = 7;
    try t.expectEqual(@as(u64, 0x91a8d6a4f510ff45), tkpoly_envelope_id(&ev, Environment.production.code(), 0));
    var other = ev;
    other.body.agent_tier_update.tier = 8;
    var e = agentTierEnvelope();
    e.scope.agent_tier.tier = 8;
    try t.expectEqual(id(e), tkpoly_envelope_id(&other, Environment.production.code(), 0));
    try t.expect(id(e) != id(agentTierEnvelope()));
}

test "parity: an agent request's id is the C id, with the event's case and the run tkdisp gives it" {
    var ev = eventBase(c.TK_EVENT_KIND_AGENT_REQUEST);
    ev.case_id = 9;
    ev.source_offset = 3; // tkdisp's run id: source_offset + 1
    const s = &ev.body.agent_request.scope;
    s.actor_id = 2001;
    s.account_id = 2001;
    setText(&s.capability, "trading_order.propose");
    setText(&s.actor_role, "trading_ops_reviewer"[0..15]);
    setText(&s.workflow, "trading_control");
    setText(&s.policy_version, "v1");
    setText(&s.budget_id, "budget.fixture_paper.live");
    setText(&s.model_id, "fixture.ai_infra");
    // What the envelope leaves out does not move the C id.
    s.request_id = 99;
    s.prompt_hash = 0xdead;
    s.max_context_tokens = 4096;
    s.timeout_ms = 1000;
    ev.idempotency_key = 12345;
    ev.event_hash = 777;
    var e = modelEnvelope();
    e.actor_role = "trading_ops_reviewer"[0..15]; // the scope's role field holds 15 bytes
    try t.expectEqual(id(e), tkpoly_envelope_id(&ev, Environment.staging.code(), 0));
    var other = ev;
    other.trace_id[0] = 1;
    other.body.agent_request.scope.request_id = 1;
    other.body.agent_request.scope.max_output_tokens = 9;
    setText(&other.body.agent_request.scope.capability_envelope_id, "capenv.label");
    try t.expectEqual(tkpoly_envelope_id(&ev, Environment.staging.code(), 0), tkpoly_envelope_id(&other, Environment.staging.code(), 0));
}

test "parity: a kind tkpoly does not decide has no envelope" {
    const ev = eventBase(c.TK_EVENT_KIND_RUN_END);
    try t.expectEqual(@as(u64, 0), tkpoly_envelope_id(&ev, Environment.development.code(), 0));
}

test "parity: the excluded event fields do not move the C id" {
    const ev = orderEvent();
    const base = tkpoly_envelope_id(&ev, Environment.development.code(), 1);
    var other = ev;
    other.idempotency_key = 5;
    other.trace_id[3] = 9;
    other.source_offset = 77;
    other.event_hash = 88;
    other.global_ordinal = 4;
    other.decision = c.POLICY_DENY;
    other.duplicate = 1;
    other.body.order_intent.malformed = 1;
    other.body.order_intent.policy_version = 12; // tkpoly's stamp; the version is passed in
    other.body.order_intent.failed_scope = c.TK_ORDER_SCOPE_TICKER_CONCENTRATION;
    other.body.order_intent.account_value_cents = 5;
    other.body.order_intent.ticker_exposure_cents = 6;
    other.body.order_intent.sector_exposure_cents = 7;
    try t.expectEqual(base, tkpoly_envelope_id(&other, Environment.development.code(), 1));
}
