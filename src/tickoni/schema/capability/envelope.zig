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
    payment = c.TK_CAPENV_SCOPE_PAYMENT,
    model = c.TK_CAPENV_SCOPE_MODEL,
    policy = c.TK_CAPENV_SCOPE_POLICY,
};

/// The domain scope of the event's kind.
pub const Scope = union(ScopeKind) {
    payment: struct { account_id: u32, currency: u8, amount_cents: i64 },
    model: struct { account_id: u64, model_id: []const u8 },
    policy: struct { op: u8, currency: u8, limit_cents: i64 },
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

/// "payment.v<v>": tkpoly's payment policy at version `v`
/// (tk_payment_policy_version).
pub fn paymentPolicyVersion(buf: *[32]u8, v: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{d}", .{ c.TK_PAYMENT_POLICY_VERSION_PREFIX, v }) catch unreachable;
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
        .payment => |p| {
            w.int(u32, p.account_id);
            w.int(u8, p.currency);
            w.int(i64, p.amount_cents);
        },
        .model => |m| {
            w.int(u64, m.account_id);
            w.str(m.model_id);
        },
        .policy => |p| {
            w.int(u8, p.op);
            w.int(u8, p.currency);
            w.int(i64, p.limit_cents);
        },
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

fn paymentEnvelope() Envelope {
    return .{
        .capability = "payment_retry.propose",
        .actor_id = 7,
        .actor_role = "payment_exception_investigator",
        .workflow = "payment_exception",
        .case_id = 0x1122334455667788,
        .run_id = 0,
        .environment = .development,
        .policy_version = "payment.v3",
        .scope = .{ .payment = .{ .account_id = 42, .currency = usd, .amount_cents = 123_456 } },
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
        .policy_version = "payment.v0",
        .scope = .{ .policy = .{ .op = c.TK_POLICY_OP_CREATE, .currency = usd, .limit_cents = 100_000 } },
    };
}

test "known-answer vectors, one per scope kind" {
    // Computed by an independent SipHash-1-3 and encoder (checked against
    // Firedancer's SipHash-1-3 test vectors), not by this code: a change here
    // is a change to every committed envelope id, so it needs a new encoding
    // version, not a new constant.
    try t.expectEqual(@as(u64, 0x6a5c244817374792), id(paymentEnvelope()));
    try t.expectEqual(@as(u64, 0xf528796f4f469fae), id(modelEnvelope()));
    try t.expectEqual(@as(u64, 0xfa1b870975f0800a), id(policyEnvelope()));
    var buf: [encoding_max]u8 = undefined;
    try t.expectEqual(@as(usize, 132), encode(paymentEnvelope(), &buf).len);
    try t.expectEqual(@as(usize, 149), encode(modelEnvelope(), &buf).len);
    try t.expectEqual(@as(usize, 107), encode(policyEnvelope(), &buf).len);
}

test "the same scope gives the same id" {
    try t.expectEqual(id(paymentEnvelope()), id(paymentEnvelope()));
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

    const pay = id(paymentEnvelope());
    var p = paymentEnvelope();
    p.scope.payment.account_id += 1;
    try t.expect(id(p) != pay);
    p = paymentEnvelope();
    p.scope.payment.currency = c.TK_CURRENCY_EUR;
    try t.expect(id(p) != pay);
    p = paymentEnvelope();
    p.scope.payment.amount_cents += 1;
    try t.expect(id(p) != pay);

    const pol = id(policyEnvelope());
    var q = policyEnvelope();
    q.scope.policy.op = c.TK_POLICY_OP_UPDATE;
    try t.expect(id(q) != pol);
    q = policyEnvelope();
    q.scope.policy.currency = c.TK_CURRENCY_EUR;
    try t.expect(id(q) != pol);
    q = policyEnvelope();
    q.scope.policy.limit_cents += 1;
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

test "payment policy version string" {
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("payment.v0", paymentPolicyVersion(&buf, 0));
    try t.expectEqualStrings("payment.v4294967295", paymentPolicyVersion(&buf, std.math.maxInt(u32)));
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

test "parity: a payment's id is the C id, for every role and workflow" {
    for (std.enums.values(ActorRole)) |role| {
        for (std.enums.values(Workflow)) |wf| {
            var ev = eventBase(c.TK_EVENT_KIND_PAYMENT);
            ev.actor_id = 7;
            ev.actor_role = role.code();
            ev.workflow = wf.code();
            ev.body.payment.account_id = 42;
            ev.body.payment.currency = usd;
            ev.body.payment.amount_cents = 123_456;
            var pv: [32]u8 = undefined;
            var e = paymentEnvelope();
            e.actor_role = @tagName(role);
            e.workflow = @tagName(wf);
            e.policy_version = paymentPolicyVersion(&pv, 3);
            try t.expectEqual(id(e), tkpoly_envelope_id(&ev, Environment.development.code(), 3));
        }
    }
}

test "parity: the payment known-answer vector through C" {
    var ev = eventBase(c.TK_EVENT_KIND_PAYMENT);
    ev.actor_id = 7;
    ev.actor_role = ActorRole.payment_exception_investigator.code();
    ev.workflow = Workflow.payment_exception.code();
    ev.body.payment.account_id = 42;
    ev.body.payment.currency = usd;
    ev.body.payment.amount_cents = 123_456;
    try t.expectEqual(@as(u64, 0x6a5c244817374792), tkpoly_envelope_id(&ev, Environment.development.code(), 3));
}

test "parity: a policy update's id is the C id" {
    var ev = eventBase(c.TK_EVENT_KIND_POLICY_UPDATE);
    ev.case_id = 0;
    ev.actor_id = 1;
    ev.actor_role = ActorRole.policy_admin.code();
    ev.workflow = Workflow.policy_administration.code();
    ev.body.policy_update.op = c.TK_POLICY_OP_CREATE;
    ev.body.policy_update.currency = usd;
    ev.body.policy_update.limit_cents = 100_000;
    try t.expectEqual(@as(u64, 0xfa1b870975f0800a), tkpoly_envelope_id(&ev, Environment.production.code(), 0));
    for (std.enums.values(Environment)) |env| {
        var e = policyEnvelope();
        e.environment = env;
        try t.expectEqual(id(e), tkpoly_envelope_id(&ev, env.code(), 0));
    }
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
    var ev = eventBase(c.TK_EVENT_KIND_PAYMENT);
    ev.actor_role = ActorRole.policy_admin.code();
    ev.workflow = Workflow.payment_exception.code();
    const base = tkpoly_envelope_id(&ev, Environment.development.code(), 1);
    var other = ev;
    other.idempotency_key = 5;
    other.trace_id[3] = 9;
    other.source_offset = 77;
    other.event_hash = 88;
    other.global_ordinal = 4;
    other.decision = c.POLICY_DENY;
    other.duplicate = 1;
    other.body.payment.malformed = 1;
    other.body.payment.policy_version = 12; // tkpoly's stamp; the version is passed in
    try t.expectEqual(base, tkpoly_envelope_id(&other, Environment.development.code(), 1));
}
