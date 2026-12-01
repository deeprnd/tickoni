/// Narrow FFI for the tkgate fd_stem CaseOps gate tile (tk_gate_stem.c): the
/// boundary between the terminal tile and tkings. Its only source is its input
/// link.
const std = @import("std");
const audit_mod = @import("audit_mod");
const trace_id = @import("trace_id.zig");

pub const TkEvent = audit_mod.TkEvent;
/// TK_EVENT_WIRE_VERSION, for producers outside the C tiles (tests, harness).
pub const event_wire_version: u16 = audit_mod.TK_EVENT_WIRE_VERSION;

extern fn tkgate_wire_ok(ev: *const TkEvent) c_int;
extern fn tk_get_gate_run_name() [*:0]const u8;
extern fn tk_get_gate_run_tile() ?*anyopaque;
extern fn tk_get_gate_run_privileged_init() ?*anyopaque;
extern fn tk_get_gate_run_unprivileged_init() ?*anyopaque;
extern fn tkgate_tile_scratch_align() usize;
extern fn tkgate_tile_scratch_footprint(event_count: u64) usize;

/// Whether tkgate would forward `ev` to tkings (its wire shape).
pub fn wireOk(ev: *const TkEvent) bool {
    return tkgate_wire_ok(ev) != 0;
}

fn validEvent() TkEvent {
    var ev = std.mem.zeroes(TkEvent);
    ev.version = audit_mod.TK_EVENT_WIRE_VERSION;
    ev.kind = audit_mod.TK_EVENT_KIND_ORDER_INTENT;
    ev.source = audit_mod.TK_EVENT_SOURCE_TKGATE;
    ev.idempotency_key = 1;
    ev.trace_id = trace_id.fromInt(1);
    ev.actor_id = 7;
    ev.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    ev.workflow = audit_mod.TK_WORKFLOW_TRADING_CONTROL;
    return ev;
}

/// A valid agent request: its actor is in its scope, none on the event.
fn agentEvent() TkEvent {
    var ev = validEvent();
    ev.kind = audit_mod.TK_EVENT_KIND_AGENT_REQUEST;
    ev.actor_id = 0;
    ev.actor_role = 0;
    ev.workflow = 0;
    return ev;
}

test "tkgate stem descriptor and scratch" {
    try std.testing.expectEqualStrings("tkgate", std.mem.sliceTo(tk_get_gate_run_name(), 0));
    try std.testing.expect(tk_get_gate_run_tile() != null);
    try std.testing.expect(tk_get_gate_run_privileged_init() != null);
    try std.testing.expect(tk_get_gate_run_unprivileged_init() != null);
    // The context holds a TkEvent and an fd_rng_t, both 16-byte aligned.
    try std.testing.expectEqual(@as(usize, 16), tkgate_tile_scratch_align());
    try std.testing.expect(tkgate_tile_scratch_footprint(0) >= @sizeOf(TkEvent));
}

test "tkgate wire: a user request passes, of every kind" {
    var ev = validEvent();
    try std.testing.expect(wireOk(&ev));
    ev.kind = audit_mod.TK_EVENT_KIND_POLICY_UPDATE;
    ev.actor_role = audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN;
    ev.workflow = audit_mod.TK_WORKFLOW_POLICY_ADMINISTRATION;
    try std.testing.expect(wireOk(&ev));
    ev.kind = audit_mod.TK_EVENT_KIND_AGENT_TIER_UPDATE;
    ev.body = std.mem.zeroes(@TypeOf(ev.body));
    ev.body.agent_tier_update.tier = 7;
    try std.testing.expect(wireOk(&ev));
    const agent = agentEvent();
    try std.testing.expect(wireOk(&agent));
}

test "tkgate wire: an order intent or policy update needs a known role and workflow; an agent request names none (D7, D8)" {
    const roles = [_]u8{ audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN, audit_mod.TK_ACTOR_ROLE_PAYMENT_EXCEPTION_INVESTIGATOR, audit_mod.TK_ACTOR_ROLE_RECONCILIATION_INVESTIGATOR, audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER };
    const workflows = [_]u8{ audit_mod.TK_WORKFLOW_PAYMENT_EXCEPTION, audit_mod.TK_WORKFLOW_RECONCILIATION_BREAK, audit_mod.TK_WORKFLOW_TRADING_CONTROL, audit_mod.TK_WORKFLOW_POLICY_ADMINISTRATION };
    for ([_]u8{ audit_mod.TK_EVENT_KIND_ORDER_INTENT, audit_mod.TK_EVENT_KIND_POLICY_UPDATE, audit_mod.TK_EVENT_KIND_AGENT_TIER_UPDATE }) |kind| {
        // Any known role with any known workflow: the pairing is policy, not the gate's.
        for (roles) |role| {
            for (workflows) |wf| {
                var ev = validEvent();
                ev.kind = kind;
                ev.actor_role = role;
                ev.workflow = wf;
                try std.testing.expect(wireOk(&ev));
            }
        }
        // An absent or unknown role or workflow is refused.
        for ([_]u8{ audit_mod.TK_ACTOR_ROLE_NONE, audit_mod.TK_ACTOR_ROLE_CNT, 0xff }) |bad| {
            var ev = validEvent();
            ev.kind = kind;
            ev.actor_role = bad;
            try std.testing.expect(!wireOk(&ev));
        }
        for ([_]u8{ audit_mod.TK_WORKFLOW_NONE, audit_mod.TK_WORKFLOW_CNT, 0xff }) |bad| {
            var ev = validEvent();
            ev.kind = kind;
            ev.workflow = bad;
            try std.testing.expect(!wireOk(&ev));
        }
        // The actor id is the producer's: any value passes.
        var any_actor = validEvent();
        any_actor.kind = kind;
        any_actor.actor_id = 0;
        try std.testing.expect(wireOk(&any_actor));
    }
    // An agent request claims its actor in its scope only.
    var agent = agentEvent();
    try std.testing.expect(wireOk(&agent));
    agent.actor_id = 1;
    try std.testing.expect(!wireOk(&agent));
    agent = agentEvent();
    agent.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    try std.testing.expect(!wireOk(&agent));
    agent = agentEvent();
    agent.workflow = audit_mod.TK_WORKFLOW_TRADING_CONTROL;
    try std.testing.expect(!wireOk(&agent));
}

test "tkgate wire: an absent trace id passes, to be filled in" {
    var ev = validEvent();
    ev.trace_id = trace_id.fromInt(0);
    try std.testing.expect(wireOk(&ev));
}

test "tkgate wire: each malformed field fails closed" {
    const Mutate = *const fn (*TkEvent) void;
    const cases = [_]Mutate{
        struct {
            fn f(e: *TkEvent) void {
                e.version = audit_mod.TK_EVENT_WIRE_VERSION + 1;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.kind = 0;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.kind = audit_mod.TK_EVENT_KIND_RUN_END;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.source = 0;
            }
        }.f,
        // Replay enters through tkrepl, never through the gate.
        struct {
            fn f(e: *TkEvent) void {
                e.source = audit_mod.TK_EVENT_SOURCE_TKREPL;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.source = audit_mod.TK_EVENT_SOURCE_TKREPL;
                e.flags = audit_mod.TK_EVENT_FLAG_REPLAY;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.flags = audit_mod.TK_EVENT_FLAG_REPLAY;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.flags = 0x80;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.flags = audit_mod.TK_EVENT_FLAG_DISPATCHED;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.idempotency_key = 0;
            }
        }.f,
    };
    for (cases) |mutate| {
        var ev = validEvent();
        mutate(&ev);
        try std.testing.expect(!wireOk(&ev));
    }
}
