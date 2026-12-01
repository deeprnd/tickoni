/// Shared capability-envelope identifier vocabulary for the investment
/// trading workflow (doc/knowledge/architecture.md's Example Flow: actor
/// role `trading_ops_reviewer`, workflow `trading_control`, capability
/// `trading_order.propose`). Single source of truth so agent/model tile code
/// and fixture/replay code cannot drift on these identifiers by retyping them.
pub const investment_actor_role = "trading_ops_reviewer";
pub const investment_workflow = "trading_control";
pub const investment_capability = "trading_order.propose";

/// The capabilities a payment and a policy update ask for (the event kind
/// fixes them; values from shim/tk_event_wire.h).
pub const payment_capability = @import("c_abi").attribution.payment_capability;
pub const policy_capability = @import("c_abi").attribution.policy_capability;

/// The request capability envelope and its id (Zig mirror of
/// shim/tk_capability_envelope.h).
pub const envelope = @import("envelope.zig");
