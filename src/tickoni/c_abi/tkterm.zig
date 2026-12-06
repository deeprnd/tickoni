/// Narrow FFI for the tkterm stub terminal tile.
const std = @import("std");
const audit_mod = @import("audit_mod");

pub const TkEvent = audit_mod.TkEvent;
pub const TkTermSession = extern struct {
    actor_id: u64,
    actor_role: u8,
    workflow: u8,
};

extern fn tkterm_set_session(session: *const TkTermSession) c_int;
extern fn tkterm_stamp(event: *TkEvent, session: *const TkTermSession) c_int;
extern fn tk_get_term_run_name() [*:0]const u8;
extern fn tk_get_term_run_tile() ?*anyopaque;
extern fn tk_get_term_run_privileged_init() ?*anyopaque;
extern fn tk_get_term_run_unprivileged_init() ?*anyopaque;
extern fn tkterm_tile_scratch_align() usize;
extern fn tkterm_tile_scratch_footprint(event_count: u64) usize;

pub fn setSession(session: *const TkTermSession) !void {
    if (tkterm_set_session(session) == 0) return error.InvalidTerminalSession;
}

pub fn stamp(event: *TkEvent, session: *const TkTermSession) bool {
    return tkterm_stamp(event, session) != 0;
}

test "tkterm descriptor and scratch" {
    try std.testing.expectEqualStrings("tkterm", std.mem.sliceTo(tk_get_term_run_name(), 0));
    try std.testing.expect(tk_get_term_run_tile() != null);
    try std.testing.expect(tk_get_term_run_privileged_init() != null);
    try std.testing.expect(tk_get_term_run_unprivileged_init() != null);
    try std.testing.expect(tkterm_tile_scratch_align() >= @alignOf(TkEvent));
    try std.testing.expect(tkterm_tile_scratch_footprint(0) >= @sizeOf(TkEvent));
    try std.testing.expectEqual(tkterm_tile_scratch_footprint(0), tkterm_tile_scratch_footprint(100));
}

test "tkterm stamp overwrites user attribution and leaves other kinds unchanged" {
    const session = TkTermSession{ .actor_id = 42, .actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER, .workflow = audit_mod.TK_WORKFLOW_TRADING_CONTROL };
    for ([_]u8{ audit_mod.TK_EVENT_KIND_ORDER_INTENT, audit_mod.TK_EVENT_KIND_POLICY_UPDATE, audit_mod.TK_EVENT_KIND_AGENT_TIER_UPDATE }) |kind| {
        var event = std.mem.zeroes(TkEvent);
        event.kind = kind;
        event.actor_id = 7;
        event.actor_role = audit_mod.TK_ACTOR_ROLE_POLICY_ADMIN;
        event.workflow = audit_mod.TK_WORKFLOW_POLICY_ADMINISTRATION;
        try std.testing.expect(stamp(&event, &session));
        try std.testing.expectEqual(session.actor_id, event.actor_id);
        try std.testing.expectEqual(session.actor_role, event.actor_role);
        try std.testing.expectEqual(session.workflow, event.workflow);
    }
    for ([_]u8{ audit_mod.TK_EVENT_KIND_AGENT_REQUEST, 0xff }) |kind| {
        var event = std.mem.zeroes(TkEvent);
        event.kind = kind;
        const before = event;
        try std.testing.expect(!stamp(&event, &session));
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&event));
    }
}

test "tkterm session rejects missing identity or unknown role and workflow" {
    var session = TkTermSession{ .actor_id = 1, .actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER, .workflow = audit_mod.TK_WORKFLOW_TRADING_CONTROL };
    try setSession(&session);
    session.actor_id = 0;
    try std.testing.expectError(error.InvalidTerminalSession, setSession(&session));
    session.actor_id = 1;
    session.actor_role = 0xff;
    try std.testing.expectError(error.InvalidTerminalSession, setSession(&session));
    session.actor_role = audit_mod.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER;
    session.workflow = 0xff;
    try std.testing.expectError(error.InvalidTerminalSession, setSession(&session));
}
