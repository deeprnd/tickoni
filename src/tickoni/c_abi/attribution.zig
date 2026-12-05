/// The actor roles and workflows an event names (TkEvent.actor_role and
/// TkEvent.workflow), and the capability names an event kind fixes.
///
/// The codes and capability names live in C (c_abi/shim/tk_event_wire.h):
/// tkgate and tkings check the codes, and tkpoly hashes each code's name into
/// the capability envelope (shim/tk_capability_envelope.h). These enums take
/// every value from those constants, and each tag is the name the envelope
/// hashes; the envelope parity test (schema/capability/envelope.zig) fails if
/// a tag and the C name drift apart.
const std = @import("std");
const c = @import("audit_mod");

pub const ActorRole = enum(u8) {
    policy_admin = c.TK_ACTOR_ROLE_POLICY_ADMIN,
    payment_exception_investigator = c.TK_ACTOR_ROLE_PAYMENT_EXCEPTION_INVESTIGATOR,
    reconciliation_investigator = c.TK_ACTOR_ROLE_RECONCILIATION_INVESTIGATOR,
    trading_ops_reviewer = c.TK_ACTOR_ROLE_TRADING_OPS_REVIEWER,

    /// The one-byte code an event carries.
    pub fn code(self: ActorRole) u8 {
        return @backingInt(self);
    }
};

pub const Workflow = enum(u8) {
    payment_exception = c.TK_WORKFLOW_PAYMENT_EXCEPTION,
    reconciliation_break = c.TK_WORKFLOW_RECONCILIATION_BREAK,
    trading_control = c.TK_WORKFLOW_TRADING_CONTROL,
    policy_administration = c.TK_WORKFLOW_POLICY_ADMINISTRATION,

    /// The one-byte code an event carries.
    pub fn code(self: Workflow) u8 {
        return @backingInt(self);
    }
};

/// The capability an order intent asks for.
pub const order_capability: []const u8 = c.TK_CAPABILITY_TRADING_ORDER_PROPOSE;
/// The capability a policy update asks for.
pub const policy_capability: []const u8 = c.TK_CAPABILITY_POLICY_MODIFY;

test "every role and workflow has a nonzero code below the C count, so a zeroed field is never one" {
    try std.testing.expectEqual(@as(u8, 0), @as(u8, c.TK_ACTOR_ROLE_NONE));
    try std.testing.expectEqual(@as(u8, 0), @as(u8, c.TK_WORKFLOW_NONE));
    for (std.enums.values(ActorRole)) |r| try std.testing.expect(r.code() != 0 and r.code() < c.TK_ACTOR_ROLE_CNT);
    for (std.enums.values(Workflow)) |w| try std.testing.expect(w.code() != 0 and w.code() < c.TK_WORKFLOW_CNT);
    // Every C code has a Zig tag.
    try std.testing.expectEqual(@as(usize, c.TK_ACTOR_ROLE_CNT - 1), std.enums.values(ActorRole).len);
    try std.testing.expectEqual(@as(usize, c.TK_WORKFLOW_CNT - 1), std.enums.values(Workflow).len);
}

test "the capability names an event kind fixes" {
    try std.testing.expectEqualStrings("trading_order.propose", order_capability);
    try std.testing.expectEqualStrings("policy.modify", policy_capability);
}
