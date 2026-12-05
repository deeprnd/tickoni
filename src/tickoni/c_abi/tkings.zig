/// Narrow FFI for the tkings fd_stem ingestion tile. Its only source is its
/// input link (tk_ingest_stem.c); nothing here installs a generator.
/// The producer is tkgate (user requests) or tkrepl (replay).
const std = @import("std");
const audit_mod = @import("audit_mod");
const trace_id = @import("trace_id.zig");

pub const TkEvent = audit_mod.TkEvent;

extern fn tkings_framing_ok(ev: *const TkEvent) c_int;
extern fn tk_get_ingest_run_name() [*:0]const u8;
extern fn tk_get_ingest_run_tile() ?*anyopaque;
extern fn tkings_tile_scratch_align() usize;
extern fn tkings_tile_scratch_footprint(event_count: u64) usize;

/// Whether tkings would forward `ev` (its canonical framing).
pub fn framingOk(ev: *const TkEvent) bool {
    return tkings_framing_ok(ev) != 0;
}

fn validEvent() TkEvent {
    var ev = std.mem.zeroes(TkEvent);
    ev.version = audit_mod.TK_EVENT_WIRE_VERSION;
    ev.kind = audit_mod.TK_EVENT_KIND_ORDER_INTENT;
    ev.source = audit_mod.TK_EVENT_SOURCE_TKGATE;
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

test "tkings stem descriptor and event ABI" {
    try std.testing.expectEqualStrings("tkings", std.mem.sliceTo(tk_get_ingest_run_name(), 0));
    try std.testing.expect(tk_get_ingest_run_tile() != null);
    try std.testing.expect(tkings_tile_scratch_align() > 0);
    try std.testing.expect(tkings_tile_scratch_footprint(0) > 0);
    try std.testing.expectEqual(@as(usize, 432), @sizeOf(TkEvent));
    try std.testing.expect(@sizeOf(TkEvent) <= audit_mod.TK_EVENT_LINK_MTU);
}

test "tkings framing: a canonical event passes, from tkgate or tkrepl" {
    var ev = agentEvent();
    try std.testing.expect(framingOk(&ev));
    ev = validEvent();
    try std.testing.expect(framingOk(&ev));
    ev.source = audit_mod.TK_EVENT_SOURCE_TKREPL;
    ev.flags = audit_mod.TK_EVENT_FLAG_REPLAY;
    try std.testing.expect(framingOk(&ev));
}

test "tkings framing: any nonzero trace id byte is a trace; all zero is none" {
    var ev = validEvent();
    for (0..trace_id.len) |i| {
        ev.trace_id = std.mem.zeroes(trace_id.Bytes);
        ev.trace_id[i] = 0x80;
        try std.testing.expect(framingOk(&ev));
    }
    ev.trace_id = std.mem.zeroes(trace_id.Bytes);
    try std.testing.expect(!framingOk(&ev));
}

test "tkings framing: wire version 3 and the retired kind 1 are refused" {
    var old = validEvent();
    old.version = 3;
    try std.testing.expect(!framingOk(&old));
    var retired = validEvent();
    retired.kind = 1;
    try std.testing.expect(!framingOk(&retired));
    try std.testing.expect(framingOk(&validEvent()));
}

test "tkings framing: an order intent or policy update needs a known role and workflow; an agent request names none (D7, D8)" {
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
                try std.testing.expect(framingOk(&ev));
            }
        }
        // An absent or unknown role or workflow is refused.
        for ([_]u8{ audit_mod.TK_ACTOR_ROLE_NONE, audit_mod.TK_ACTOR_ROLE_CNT, 0xff }) |bad| {
            var ev = validEvent();
            ev.kind = kind;
            ev.actor_role = bad;
            try std.testing.expect(!framingOk(&ev));
        }
        for ([_]u8{ audit_mod.TK_WORKFLOW_NONE, audit_mod.TK_WORKFLOW_CNT, 0xff }) |bad| {
            var ev = validEvent();
            ev.kind = kind;
            ev.workflow = bad;
            try std.testing.expect(!framingOk(&ev));
        }
        // The actor id is the producer's: any value passes.
        var any_actor = validEvent();
        any_actor.kind = kind;
        any_actor.actor_id = 0;
        try std.testing.expect(framingOk(&any_actor));
    }
    // An agent request claims its actor in its scope only.
    var agent = agentEvent();
    try std.testing.expect(framingOk(&agent));
    agent.actor_id = 1;
    try std.testing.expect(!framingOk(&agent));
    agent = agentEvent();
    agent.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    try std.testing.expect(!framingOk(&agent));
    agent = agentEvent();
    agent.workflow = audit_mod.TK_WORKFLOW_TRADING_CONTROL;
    try std.testing.expect(!framingOk(&agent));
}

test "tkings framing: each malformed envelope field fails closed" {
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
        struct {
            fn f(e: *TkEvent) void {
                e.source = audit_mod.TK_EVENT_SOURCE_CNT;
            }
        }.f,
        struct {
            fn f(e: *TkEvent) void {
                e.trace_id = trace_id.fromInt(0);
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
        // Only tkrepl may mark an event as a replay.
        struct {
            fn f(e: *TkEvent) void {
                e.flags = audit_mod.TK_EVENT_FLAG_REPLAY;
            }
        }.f,
    };
    for (cases) |mutate| {
        var ev = validEvent();
        mutate(&ev);
        try std.testing.expect(!framingOk(&ev));
    }
}
